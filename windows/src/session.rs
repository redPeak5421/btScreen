#![deny(unused_must_use)]

//! Encrypted TCP session lifecycle (`run_client_session`) and local `MockMacHub`
//! server (`start_mock_mac_hub`) for zero-hardware loopback E2E testing and
//! `--self-test`.

use std::collections::HashMap;
use std::io;
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use anyhow::{anyhow, bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};
use socket2::{SockRef, TcpKeepalive};
use tracing::{debug, info, warn};
use uuid::Uuid;

use crate::clipboard::{ClipboardContent, ClipboardManager};
use crate::crypto::{
    client_handshake, server_handshake, sha256_hex, ClientAuthCredential, EncryptedSender,
    PairingRateLimiter, ServerHandshakeConfig,
};
pub use crate::crypto::{PairedHostRecord, PairedHostStore};
use crate::discovery::{start_mdns_responder, MdnsResponderHandle};
use crate::display_edid::{enumerate_displays, resolve_edge_cursor_pos};
use crate::drag_drop::FileReceiver;
use crate::input_capture::{CapturedWinEvent, Win32CaptureHandle};
use crate::input_inject::InputInjector;
use crate::protocol::{
    ClipboardPullRequestPayload, ClipboardTicketPayload, ConsumerReport, DeviceInfoPayload,
    DisplayDescriptor, FileOfferPayload, HandshakeMode, KeyboardReport, PointerHighResReport,
    PointerReport, ScreenEdge, WireFrame, DEFAULT_LAN_PORT, HID_BTN_LEFT, HID_MOD_LEFT_SHIFT,
    PROTOCOL_VERSION,
};

const CLIPBOARD_CHUNK_SIZE: usize = 64 * 1024;

/// Configuration for running an encrypted Windows companion client session.
#[derive(Debug, Clone)]
pub struct AgentConfig {
    pub host: String,
    pub port: u16,
    pub pairing_code: Option<String>,
    pub peer_device_id: Option<[u8; 16]>,
    pub local_device_name: String,
    pub mac_edge: ScreenEdge,
    pub download_dir: PathBuf,
    pub dry_run_input: bool,
    pub enable_capture: bool,
    pub connect_timeout: Duration,
    pub read_timeout: Duration,
    pub max_frames: Option<usize>,
}

impl Default for AgentConfig {
    fn default() -> Self {
        let local_name = std::env::var("COMPUTERNAME")
            .or_else(|_| std::env::var("HOSTNAME"))
            .unwrap_or_else(|_| "Windows-PC".to_string());
        Self {
            host: "127.0.0.1".to_string(),
            port: DEFAULT_LAN_PORT,
            pairing_code: None,
            peer_device_id: None,
            local_device_name: local_name,
            mac_edge: ScreenEdge::Left,
            download_dir: FileReceiver::default_download_dir(),
            dry_run_input: false,
            enable_capture: false,
            connect_timeout: Duration::from_secs(5),
            read_timeout: Duration::from_millis(200),
            max_frames: None,
        }
    }
}

/// Summary metrics produced by a completed `run_client_session` run.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct SessionStats {
    pub handshake_mode: String,
    pub peer_device_id: String,
    pub peer_name: Option<String>,
    pub peer_os: Option<String>,
    pub local_displays_sent: usize,
    pub heartbeats_replied: u64,
    pub enter_edge_events: u64,
    pub keyboard_reports: u64,
    pub pointer_reports: u64,
    pub pointer_high_res_reports: u64,
    pub consumer_reports: u64,
    pub release_all_events: u64,
    pub clipboard_tickets_received: u64,
    pub clipboard_chunks_sent: u64,
    pub clipboard_chunks_received: u64,
    pub files_received: Vec<PathBuf>,
    pub file_acks_sent: u64,
    pub ltk_persisted: bool,
}

struct InboundClipboardTransfer {
    preferred_mime: String,
    buffer: Vec<u8>,
}

fn configure_tcp_stream(stream: &TcpStream) -> Result<()> {
    stream
        .set_nodelay(true)
        .context("enable TCP_NODELAY on btScreen session")?;
    let sock_ref = SockRef::from(stream);
    let keepalive = TcpKeepalive::new()
        .with_time(Duration::from_secs(10))
        .with_interval(Duration::from_secs(3));
    if let Err(err) = sock_ref.set_tcp_keepalive(&keepalive) {
        debug!("non-fatal TCP keepalive setup warning: {err}");
    }
    Ok(())
}

fn connect_with_timeout(host: &str, port: u16, timeout: Duration) -> Result<TcpStream> {
    let addrs: Vec<SocketAddr> = (host, port)
        .to_socket_addrs()
        .with_context(|| format!("resolve endpoint {host}:{port}"))?
        .collect();
    ensure!(!addrs.is_empty(), "no socket addresses resolved for {host}:{port}");

    let mut last_err: Option<io::Error> = None;
    for addr in addrs {
        match TcpStream::connect_timeout(&addr, timeout) {
            Ok(stream) => return Ok(stream),
            Err(err) => last_err = Some(err),
        }
    }
    Err(anyhow!(
        "failed to connect to {host}:{port}: {}",
        last_err
            .map(|e| e.to_string())
            .unwrap_or_else(|| "unknown error".to_string())
    ))
}

fn find_io_error_kind(err: &anyhow::Error) -> Option<io::ErrorKind> {
    err.chain()
        .find_map(|cause| cause.downcast_ref::<io::Error>())
        .map(io::Error::kind)
}

fn send_locked_frame(
    shared_tx: &Arc<Mutex<(EncryptedSender, TcpStream)>>,
    frame: &WireFrame,
) -> Result<()> {
    let mut guard = shared_tx
        .lock()
        .map_err(|_| anyhow!("session sender lock poisoned"))?;
    let (sender, stream) = &mut *guard;
    sender.send_frame(stream, frame)
}

/// Connects to a btScreen Mac hub (or `MockMacHub`), completes the 3-flight encrypted
/// handshake, exchanges `DeviceInfo` with live EDID display geometry, and processes
/// encrypted HID, edge-warp, heartbeat, clipboard, and file transfer frames.
pub fn run_client_session(
    config: &AgentConfig,
    store: &mut PairedHostStore,
    injector: &mut dyn InputInjector,
    stop_flag: Option<Arc<AtomicBool>>,
    on_status: Option<&dyn Fn(String)>,
) -> Result<SessionStats> {
    let notify = |msg: String| {
        if let Some(cb) = on_status {
            cb(msg);
        }
    };

    notify(format!("Connecting to {}:{}...", config.host, config.port));
    let mut stream = connect_with_timeout(&config.host, config.port, config.connect_timeout)?;
    configure_tcp_stream(&stream)?;
    stream
        .set_read_timeout(Some(Duration::from_secs(5)))
        .context("set handshake read timeout")?;
    stream
        .set_write_timeout(Some(Duration::from_secs(5)))
        .context("set handshake write timeout")?;

    let saved_ltk = if let Some(peer_id) = config.peer_device_id {
        store.get_ltk(&peer_id)
    } else if let Some(record) = store.find_by_endpoint(&config.host, config.port) {
        record.ltk_bytes().ok()
    } else if store.hosts().len() == 1 {
        store.hosts()[0].ltk_bytes().ok()
    } else {
        None
    };

    let credential = match (&config.pairing_code, saved_ltk) {
        (Some(code), _) => ClientAuthCredential::PairingCode(code.as_str()),
        (None, Some(ltk)) => ClientAuthCredential::LongTermKey(ltk),
        (None, None) => {
            bail!(
                "未找到 {}:{} 的历史配对密钥，请先输入对端显示的 6 位配对码完成首次绑定",
                config.host,
                config.port
            );
        }
    };

    let local_device_id = store.local_device_id();
    let outcome = client_handshake(&mut stream, local_device_id, credential)
        .context("btScreen client handshake failed")?;

    let mut stats = SessionStats {
        handshake_mode: outcome.mode.to_string(),
        peer_device_id: Uuid::from_bytes(outcome.peer_device_id).to_string(),
        ..SessionStats::default()
    };

    if outcome.mode == HandshakeMode::PairWithCode {
        store.upsert(
            outcome.peer_device_id,
            String::new(),
            config.host.clone(),
            config.port,
            outcome.keys.ltk,
        );
        store.save().context("persist newly derived LTK")?;
        stats.ltk_persisted = true;
    }

    stream
        .set_read_timeout(Some(config.read_timeout))
        .context("set session read timeout")?;

    let (sender, mut receiver) = outcome.channel.into_split();
    let write_stream = stream
        .try_clone()
        .context("clone TCP stream for full-duplex encrypted writer")?;
    let shared_tx = Arc::new(Mutex::new((sender, write_stream)));

    let displays = enumerate_displays();
    stats.local_displays_sent = displays.len();

    let local_info = DeviceInfoPayload {
        device_id: Uuid::from_bytes(local_device_id).to_string(),
        name: config.local_device_name.clone(),
        os: "windows".to_string(),
        protocol_version: PROTOCOL_VERSION,
        displays: displays.clone(),
    };
    send_locked_frame(&shared_tx, &WireFrame::DeviceInfo(local_info))
        .context("send Windows DeviceInfo")?;

    notify(format!(
        "Connected ({}) to {}:{}",
        stats.handshake_mode, config.host, config.port
    ));

    // Optional bidirectional Windows -> Mac capture handle (disabled during dry-run / headless tests).
    let mut capture_handle: Option<Win32CaptureHandle> = if config.enable_capture && !config.dry_run_input
    {
        let tx_clone = Arc::clone(&shared_tx);
        let buttons_state = Arc::new(Mutex::new(0u8));
        match Win32CaptureHandle::start(
            displays.clone(),
            config.mac_edge,
            Box::new(move |event| {
                let frame = match event {
                    CapturedWinEvent::EdgeTriggered {
                        edge,
                        normalized_ratio,
                        display_index,
                    } => WireFrame::ReturnEdge {
                        edge,
                        normalized_ratio,
                        display_index,
                    },
                    CapturedWinEvent::RelativeMove { dx, dy } => {
                        let buttons = buttons_state.lock().map(|b| *b).unwrap_or(0);
                        WireFrame::PointerHighRes(PointerHighResReport {
                            buttons,
                            dx,
                            dy,
                            wheel_v: 0,
                            wheel_h: 0,
                            flags: 0,
                        })
                    }
                    CapturedWinEvent::MouseButton { buttons } => {
                        if let Ok(mut guard) = buttons_state.lock() {
                            *guard = buttons;
                        }
                        WireFrame::PointerHighRes(PointerHighResReport {
                            buttons,
                            dx: 0,
                            dy: 0,
                            wheel_v: 0,
                            wheel_h: 0,
                            flags: 0,
                        })
                    }
                    CapturedWinEvent::Wheel { v, h } => {
                        let buttons = buttons_state.lock().map(|b| *b).unwrap_or(0);
                        WireFrame::PointerHighRes(PointerHighResReport {
                            buttons,
                            dx: 0,
                            dy: 0,
                            wheel_v: v,
                            wheel_h: h,
                            flags: 0,
                        })
                    }
                    CapturedWinEvent::Keyboard(report) => WireFrame::Keyboard(report),
                    CapturedWinEvent::ToggleHotkey { .. } | CapturedWinEvent::EmergencyExit => {
                        WireFrame::ReleaseAll
                    }
                };
                if let Err(err) = send_locked_frame(&tx_clone, &frame) {
                    debug!("failed to send captured Windows input frame: {err}");
                }
            }),
        ) {
            Ok(handle) => Some(handle),
            Err(err) => {
                warn!("Win32 input capture unavailable (continuing receive-only): {err}");
                None
            }
        }
    } else {
        None
    };

    let mut file_receiver = FileReceiver::new(config.download_dir.clone());
    let clipboard = ClipboardManager::new();
    let mut outbound_clipboard: HashMap<String, Vec<u8>> = HashMap::new();
    let mut inbound_clipboard: HashMap<[u8; 16], InboundClipboardTransfer> = HashMap::new();
    let mut frames_processed: usize = 0;

    let loop_result: Result<()> = (|| {
        loop {
            if stop_flag
                .as_deref()
                .is_some_and(|flag| flag.load(Ordering::SeqCst))
            {
                break;
            }
            if let Some(limit) = config.max_frames {
                if frames_processed >= limit {
                    break;
                }
            }

            let frame = match receiver.recv_frame(&mut stream) {
                Ok(frame) => frame,
                Err(err) => match find_io_error_kind(&err) {
                    Some(io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => continue,
                    Some(
                        io::ErrorKind::UnexpectedEof
                        | io::ErrorKind::ConnectionReset
                        | io::ErrorKind::ConnectionAborted
                        | io::ErrorKind::BrokenPipe,
                    ) => {
                        debug!("peer closed btScreen session cleanly");
                        break;
                    }
                    _ => return Err(err),
                },
            };

            frames_processed += 1;

            match frame {
                WireFrame::DeviceInfo(info) => {
                    info!(
                        peer_name = %info.name,
                        peer_os = %info.os,
                        displays = info.displays.len(),
                        "received peer DeviceInfo"
                    );
                    stats.peer_name = Some(info.name.clone());
                    stats.peer_os = Some(info.os);
                    if outcome.mode == HandshakeMode::PairWithCode {
                        store.upsert(
                            outcome.peer_device_id,
                            info.name.clone(),
                            config.host.clone(),
                            config.port,
                            outcome.keys.ltk,
                        );
                        let _ = store.save();
                    }
                    notify(format!("Connected to {}", info.name));
                }
                WireFrame::HeartbeatPing { timestamp_ms } => {
                    send_locked_frame(&shared_tx, &WireFrame::HeartbeatPong { timestamp_ms })
                        .context("send HeartbeatPong")?;
                    stats.heartbeats_replied += 1;
                }
                WireFrame::HeartbeatPong { timestamp_ms } => {
                    debug!(timestamp_ms, "received HeartbeatPong");
                }
                WireFrame::EnterEdge {
                    edge,
                    normalized_ratio,
                    display_index,
                } => {
                    let (x, y) =
                        resolve_edge_cursor_pos(&displays, display_index, edge, normalized_ratio);
                    injector.warp_cursor(x, y);
                    stats.enter_edge_events += 1;
                }
                WireFrame::ReturnEdge {
                    edge,
                    normalized_ratio,
                    display_index,
                } => {
                    debug!(?edge, normalized_ratio, display_index, "received ReturnEdge");
                }
                WireFrame::ReleaseAll => {
                    injector.release_all();
                    stats.release_all_events += 1;
                }
                WireFrame::Keyboard(report) => {
                    injector.apply_keyboard(&report);
                    stats.keyboard_reports += 1;
                }
                WireFrame::Pointer(report) => {
                    injector.apply_pointer(&report);
                    stats.pointer_reports += 1;
                }
                WireFrame::PointerHighRes(report) => {
                    injector.apply_pointer_high_res(&report);
                    stats.pointer_high_res_reports += 1;
                }
                WireFrame::Consumer(report) => {
                    injector.apply_consumer(&report);
                    stats.consumer_reports += 1;
                }
                WireFrame::ClipboardTicket(ticket) => {
                    stats.clipboard_tickets_received += 1;
                    handle_clipboard_ticket(
                        &ticket,
                        config.dry_run_input,
                        &clipboard,
                        &mut inbound_clipboard,
                        &shared_tx,
                    )?;
                }
                WireFrame::ClipboardPullRequest(req) => {
                    let sent = handle_clipboard_pull_request(
                        &req,
                        config.dry_run_input,
                        &clipboard,
                        &mut outbound_clipboard,
                        &shared_tx,
                    )?;
                    stats.clipboard_chunks_sent += sent;
                }
                WireFrame::ClipboardChunk {
                    ticket_id,
                    seq: _,
                    is_final,
                    data,
                } => {
                    stats.clipboard_chunks_received += 1;
                    handle_clipboard_chunk(
                        ticket_id,
                        is_final,
                        &data,
                        config.dry_run_input,
                        &clipboard,
                        &mut inbound_clipboard,
                        &shared_tx,
                    )?;
                }
                WireFrame::ClipboardAck { ticket_id, status } => {
                    debug!(
                        ticket = %Uuid::from_bytes(ticket_id),
                        status,
                        "received ClipboardAck"
                    );
                }
                WireFrame::FileOffer(offer) => {
                    let transfer_uuid = Uuid::parse_str(&offer.transfer_id)
                        .map(|u| *u.as_bytes())
                        .unwrap_or([0u8; 16]);
                    if let Err(err) = file_receiver.begin_offer(offer) {
                        warn!("rejected FileOffer: {err}");
                        send_locked_frame(
                            &shared_tx,
                            &WireFrame::FileAck {
                                transfer_id: transfer_uuid,
                                status: 1,
                            },
                        )?;
                        stats.file_acks_sent += 1;
                    }
                }
                WireFrame::FileChunk {
                    transfer_id,
                    seq,
                    is_final,
                    data,
                } => match file_receiver.push_chunk(transfer_id, seq, is_final, &data) {
                    Ok(Some(saved_path)) => {
                        info!(path = %saved_path.display(), "received and verified file transfer");
                        stats.files_received.push(saved_path);
                        send_locked_frame(
                            &shared_tx,
                            &WireFrame::FileAck {
                                transfer_id,
                                status: 0,
                            },
                        )?;
                        stats.file_acks_sent += 1;
                    }
                    Ok(None) => {}
                    Err(err) => {
                        warn!("file transfer failed: {err}");
                        let lower = err.to_string().to_ascii_lowercase();
                        let status = if lower.contains("checksum")
                            || lower.contains("sha")
                            || lower.contains("hash")
                            || lower.contains("mismatch")
                        {
                            2
                        } else {
                            1
                        };
                        send_locked_frame(
                            &shared_tx,
                            &WireFrame::FileAck {
                                transfer_id,
                                status,
                            },
                        )?;
                        stats.file_acks_sent += 1;
                    }
                },
                WireFrame::FileAck {
                    transfer_id,
                    status,
                } => {
                    debug!(
                        transfer = %Uuid::from_bytes(transfer_id),
                        status,
                        "received FileAck"
                    );
                }
                WireFrame::ClientHello(_) | WireFrame::ServerHello(_) | WireFrame::ClientAuth(_) => {
                    bail!("unexpected handshake frame after encrypted channel establishment");
                }
            }
        }
        Ok(())
    })();

    // Always release held inputs & stop capture hooks before exiting.
    injector.release_all();
    if let Some(mut handle) = capture_handle.take() {
        handle.stop();
    }
    let _ = stream.shutdown(Shutdown::Both);

    loop_result?;
    Ok(stats)
}

fn handle_clipboard_ticket(
    ticket: &ClipboardTicketPayload,
    dry_run: bool,
    clipboard: &ClipboardManager,
    inbound: &mut HashMap<[u8; 16], InboundClipboardTransfer>,
    shared_tx: &Arc<Mutex<(EncryptedSender, TcpStream)>>,
) -> Result<()> {
    let ticket_uuid = Uuid::parse_str(&ticket.ticket_id).ok().map(|u| *u.as_bytes());

    if let Some(inline_text) = &ticket.inline_utf8 {
        let mut status = 0u8;
        if !dry_run {
            if let Err(err) = clipboard.write_content(&ClipboardContent::Text(inline_text.clone()))
            {
                warn!("failed to write inline clipboard text: {err}");
                status = 1;
            }
        }
        if let Some(ticket_id) = ticket_uuid {
            send_locked_frame(shared_tx, &WireFrame::ClipboardAck { ticket_id, status })?;
        }
        return Ok(());
    }

    let preferred_mime = if ticket.mime_types.iter().any(|m| m == "image/png") {
        "image/png".to_string()
    } else if ticket.mime_types.iter().any(|m| m == "text/plain") {
        "text/plain".to_string()
    } else if let Some(first) = ticket.mime_types.first() {
        first.clone()
    } else {
        return Ok(());
    };

    if let Some(ticket_id) = ticket_uuid {
        inbound.insert(
            ticket_id,
            InboundClipboardTransfer {
                preferred_mime: preferred_mime.clone(),
                buffer: Vec::new(),
            },
        );
    }

    send_locked_frame(
        shared_tx,
        &WireFrame::ClipboardPullRequest(ClipboardPullRequestPayload {
            ticket_id: ticket.ticket_id.clone(),
            preferred_mime,
        }),
    )?;
    Ok(())
}

fn handle_clipboard_pull_request(
    req: &ClipboardPullRequestPayload,
    dry_run: bool,
    clipboard: &ClipboardManager,
    outbound: &mut HashMap<String, Vec<u8>>,
    shared_tx: &Arc<Mutex<(EncryptedSender, TcpStream)>>,
) -> Result<u64> {
    let ticket_id = Uuid::parse_str(&req.ticket_id)
        .map(|u| *u.as_bytes())
        .unwrap_or([0u8; 16]);

    let payload = if let Some(cached) = outbound.get(&req.ticket_id) {
        cached.clone()
    } else if !dry_run {
        match clipboard.read_current() {
            Ok(Some(content)) => {
                let (_ticket, raw) = clipboard.make_ticket(&content);
                outbound.insert(req.ticket_id.clone(), raw.clone());
                raw
            }
            _ => Vec::new(),
        }
    } else {
        Vec::new()
    };

    if payload.is_empty() {
        send_locked_frame(
            shared_tx,
            &WireFrame::ClipboardChunk {
                ticket_id,
                seq: 0,
                is_final: true,
                data: Vec::new(),
            },
        )?;
        return Ok(1);
    }

    let total_chunks = payload.len().div_ceil(CLIPBOARD_CHUNK_SIZE);
    let mut sent = 0u64;
    for (idx, slice) in payload.chunks(CLIPBOARD_CHUNK_SIZE).enumerate() {
        let is_final = idx + 1 == total_chunks;
        send_locked_frame(
            shared_tx,
            &WireFrame::ClipboardChunk {
                ticket_id,
                seq: idx as u32,
                is_final,
                data: slice.to_vec(),
            },
        )?;
        sent += 1;
    }
    Ok(sent)
}

fn handle_clipboard_chunk(
    ticket_id: [u8; 16],
    is_final: bool,
    data: &[u8],
    dry_run: bool,
    clipboard: &ClipboardManager,
    inbound: &mut HashMap<[u8; 16], InboundClipboardTransfer>,
    shared_tx: &Arc<Mutex<(EncryptedSender, TcpStream)>>,
) -> Result<()> {
    let entry = inbound
        .entry(ticket_id)
        .or_insert_with(|| InboundClipboardTransfer {
            preferred_mime: "text/plain".to_string(),
            buffer: Vec::new(),
        });
    entry.buffer.extend_from_slice(data);

    if is_final {
        let transfer = inbound.remove(&ticket_id).expect("entry just inserted");
        let mut status = 0u8;
        if !dry_run {
            let content = if transfer.preferred_mime == "image/png" {
                ClipboardContent::Png(transfer.buffer)
            } else {
                ClipboardContent::Text(String::from_utf8_lossy(&transfer.buffer).into_owned())
            };
            if let Err(err) = clipboard.write_content(&content) {
                warn!("failed to write pulled clipboard content: {err}");
                status = 1;
            }
        }
        send_locked_frame(shared_tx, &WireFrame::ClipboardAck { ticket_id, status })?;
    }
    Ok(())
}

// ============================================================================
// Local Mock Mac Hub (for real encrypted loopback E2E testing & --self-test)
// ============================================================================

/// Configuration for `start_mock_mac_hub`.
#[derive(Debug, Clone)]
pub struct MockMacHubConfig {
    pub bind_addr: String,
    pub pairing_code: String,
    pub max_connections: Option<usize>,
    pub run_scripted_probe: bool,
    pub sample_file_name: String,
    pub sample_file_bytes: Vec<u8>,
    pub corrupt_file_checksum: bool,
    pub announce_mdns: bool,
}

impl Default for MockMacHubConfig {
    fn default() -> Self {
        Self {
            bind_addr: "127.0.0.1:0".to_string(),
            pairing_code: "482913".to_string(),
            max_connections: Some(1),
            run_scripted_probe: true,
            sample_file_name: "btscreen_selftest_payload.txt".to_string(),
            sample_file_bytes: b"btScreen encrypted loopback E2E file transfer verification payload\nLine 2: SHA-256 integrity verified!\n".to_vec(),
            corrupt_file_checksum: false,
            announce_mdns: false,
        }
    }
}

/// Per-connection verification report emitted by `MockMacHub`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct MockHubSessionReport {
    pub handshake_mode: String,
    pub client_device_id: String,
    pub client_name: String,
    pub client_os: String,
    pub client_displays: usize,
    pub heartbeat_rtt_ok: bool,
    pub clipboard_ack_ok: bool,
    pub file_ack_status: Option<u8>,
}

/// Running handle to a local `MockMacHub` server thread.
pub struct MockMacHubHandle {
    addr: SocketAddr,
    server_device_id: [u8; 16],
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<Result<Vec<MockHubSessionReport>>>>,
    mdns: Option<MdnsResponderHandle>,
}

impl MockMacHubHandle {
    pub const fn addr(&self) -> SocketAddr {
        self.addr
    }

    pub const fn port(&self) -> u16 {
        self.addr.port()
    }

    pub const fn server_device_id(&self) -> [u8; 16] {
        self.server_device_id
    }

    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }

    /// Waits for the mock hub thread to finish and returns all completed session reports.
    pub fn join(mut self) -> Result<Vec<MockHubSessionReport>> {
        if let Some(mut mdns) = self.mdns.take() {
            mdns.stop();
        }
        let Some(handle) = self.join.take() else {
            return Ok(Vec::new());
        };
        match handle.join() {
            Ok(res) => res,
            Err(_) => bail!("MockMacHub thread panicked"),
        }
    }
}

impl Drop for MockMacHubHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        if let Some(mut mdns) = self.mdns.take() {
            mdns.stop();
        }
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

/// Starts a real encrypted `MockMacHub` TCP listener (default `127.0.0.1:0`)
/// capable of authenticating real `btScreen-WinAgent` clients using both 6-digit
/// pairing codes and persisted LTK reconnects.
pub fn start_mock_mac_hub(config: MockMacHubConfig) -> Result<MockMacHubHandle> {
    let listener = TcpListener::bind(&config.bind_addr)
        .with_context(|| format!("bind MockMacHub on {}", config.bind_addr))?;
    let addr = listener.local_addr().context("query MockMacHub local_addr")?;
    listener
        .set_nonblocking(true)
        .context("set MockMacHub listener nonblocking")?;

    let server_device_id = *Uuid::new_v4().as_bytes();
    let stop = Arc::new(AtomicBool::new(false));
    let stop_worker = Arc::clone(&stop);

    let mdns = if config.announce_mdns {
        match start_mdns_responder(
            "Mock-MacBook-Pro".to_string(),
            addr.port(),
            vec![
                ("v".to_string(), PROTOCOL_VERSION.to_string()),
                ("os".to_string(), "macos".to_string()),
            ],
        ) {
            Ok(h) => Some(h),
            Err(err) => {
                warn!("MockMacHub mDNS advertisement skipped: {err}");
                None
            }
        }
    } else {
        None
    };

    let join = thread::Builder::new()
        .name("btscreen-mock-mac-hub".to_string())
        .spawn(move || run_mock_hub_loop(listener, server_device_id, config, stop_worker))
        .context("spawn MockMacHub thread")?;

    Ok(MockMacHubHandle {
        addr,
        server_device_id,
        stop,
        join: Some(join),
        mdns,
    })
}

fn run_mock_hub_loop(
    listener: TcpListener,
    server_device_id: [u8; 16],
    config: MockMacHubConfig,
    stop: Arc<AtomicBool>,
) -> Result<Vec<MockHubSessionReport>> {
    let mut known_ltks: HashMap<[u8; 16], [u8; 32]> = HashMap::new();
    let mut rate_limiter = PairingRateLimiter::default();
    let mut reports: Vec<MockHubSessionReport> = Vec::new();
    let mut completed_sessions: usize = 0;

    while !stop.load(Ordering::SeqCst) {
        if let Some(max) = config.max_connections {
            if completed_sessions >= max {
                break;
            }
        }

        let (mut stream, peer_addr) = match listener.accept() {
            Ok(pair) => pair,
            Err(err) if err.kind() == io::ErrorKind::WouldBlock => {
                thread::sleep(Duration::from_millis(15));
                continue;
            }
            Err(err) => return Err(err).context("MockMacHub accept failed"),
        };

        debug!(%peer_addr, "MockMacHub accepted connection");
        stream.set_nonblocking(false)?;
        configure_tcp_stream(&stream)?;
        stream.set_read_timeout(Some(Duration::from_secs(5)))?;
        stream.set_write_timeout(Some(Duration::from_secs(5)))?;

        let outcome = match server_handshake(
            &mut stream,
            ServerHandshakeConfig {
                server_device_id,
                active_pairing_code: Some(config.pairing_code.as_str()),
                known_ltks: &known_ltks,
                rate_limiter: Some(&mut rate_limiter),
            },
        ) {
            Ok(outcome) => outcome,
            Err(err) => {
                warn!("MockMacHub rejected handshake from {peer_addr}: {err}");
                let _ = stream.shutdown(Shutdown::Both);
                continue;
            }
        };

        if outcome.mode == HandshakeMode::PairWithCode {
            known_ltks.insert(outcome.peer_device_id, outcome.keys.ltk);
        }

        let report = if config.run_scripted_probe {
            run_mock_hub_scripted_session(
                &mut stream,
                outcome.channel,
                outcome.mode,
                outcome.peer_device_id,
                server_device_id,
                &config,
            )?
        } else {
            run_mock_hub_interactive_session(
                &mut stream,
                outcome.channel,
                outcome.mode,
                outcome.peer_device_id,
                server_device_id,
                &stop,
            )?
        };

        let _ = stream.shutdown(Shutdown::Both);
        reports.push(report);
        completed_sessions += 1;
    }

    Ok(reports)
}

fn mock_mac_device_info(server_device_id: [u8; 16]) -> DeviceInfoPayload {
    DeviceInfoPayload {
        device_id: Uuid::from_bytes(server_device_id).to_string(),
        name: "Mock-MacBook-Pro".to_string(),
        os: "macos".to_string(),
        protocol_version: PROTOCOL_VERSION,
        displays: vec![DisplayDescriptor {
            id: "MAC-BUILT-IN-1".to_string(),
            name: "Built-in Liquid Retina XDR".to_string(),
            x: 0,
            y: 0,
            width: 3024,
            height: 1964,
            width_mm: 302.0,
            height_mm: 196.0,
            dpi_scale: 2.0,
            is_primary: true,
        }],
    }
}

fn now_epoch_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

fn run_mock_hub_scripted_session(
    stream: &mut TcpStream,
    mut channel: crate::crypto::EncryptedChannel,
    mode: HandshakeMode,
    client_device_id: [u8; 16],
    server_device_id: [u8; 16],
    config: &MockMacHubConfig,
) -> Result<MockHubSessionReport> {
    let mut report = MockHubSessionReport {
        handshake_mode: mode.to_string(),
        client_device_id: Uuid::from_bytes(client_device_id).to_string(),
        ..MockHubSessionReport::default()
    };

    // 1. Exchange DeviceInfo
    channel.send_frame(stream, &WireFrame::DeviceInfo(mock_mac_device_info(server_device_id)))?;
    match channel.recv_frame(stream)? {
        WireFrame::DeviceInfo(info) => {
            ensure!(info.os == "windows", "expected windows client, got {}", info.os);
            ensure!(
                info.protocol_version == PROTOCOL_VERSION,
                "client protocol version mismatch"
            );
            report.client_name = info.name;
            report.client_os = info.os;
            report.client_displays = info.displays.len();
        }
        other => bail!(
            "MockMacHub expected client DeviceInfo (0x10), got 0x{:02x}",
            other.frame_type()
        ),
    }

    // 2. HeartbeatPing -> verify exact HeartbeatPong echo
    let ping_ts = now_epoch_ms();
    channel.send_frame(stream, &WireFrame::HeartbeatPing { timestamp_ms: ping_ts })?;
    match channel.recv_frame(stream)? {
        WireFrame::HeartbeatPong { timestamp_ms } => {
            ensure!(
                timestamp_ms == ping_ts,
                "HeartbeatPong mismatch: expected {ping_ts}, got {timestamp_ms}"
            );
            report.heartbeat_rtt_ok = true;
        }
        other => bail!(
            "MockMacHub expected HeartbeatPong (0x12), got 0x{:02x}",
            other.frame_type()
        ),
    }

    // 3. EnterEdge + full HID data plane burst + ReleaseAll
    channel.send_frame(
        stream,
        &WireFrame::EnterEdge {
            edge: ScreenEdge::Left,
            normalized_ratio: 0.5,
            display_index: 0,
        },
    )?;
    channel.send_frame(
        stream,
        &WireFrame::Keyboard(KeyboardReport {
            modifiers: HID_MOD_LEFT_SHIFT,
            reserved: 0,
            keys: [0x04, 0, 0, 0, 0, 0], // Shift + A
        }),
    )?;
    channel.send_frame(stream, &WireFrame::Keyboard(KeyboardReport::EMPTY))?;
    channel.send_frame(
        stream,
        &WireFrame::Pointer(PointerReport {
            buttons: HID_BTN_LEFT,
            dx: 12,
            dy: -8,
            wheel_v: 1,
            wheel_h: 0,
        }),
    )?;
    channel.send_frame(stream, &WireFrame::Pointer(PointerReport::EMPTY))?;
    channel.send_frame(
        stream,
        &WireFrame::PointerHighRes(PointerHighResReport {
            buttons: 0,
            dx: 320,
            dy: -160,
            wheel_v: 120,
            wheel_h: -60,
            flags: 0,
        }),
    )?;
    channel.send_frame(
        stream,
        &WireFrame::Consumer(ConsumerReport {
            bitmask: ConsumerReport::VOLUME_UP,
        }),
    )?;
    channel.send_frame(stream, &WireFrame::Consumer(ConsumerReport::EMPTY))?;
    channel.send_frame(stream, &WireFrame::ReleaseAll)?;

    // 4. ClipboardTicket -> verify ClipboardAck
    let ticket_uuid = Uuid::new_v4();
    let inline_text = "btScreen E2E clipboard payload".to_string();
    channel.send_frame(
        stream,
        &WireFrame::ClipboardTicket(ClipboardTicketPayload {
            ticket_id: ticket_uuid.to_string(),
            mime_types: vec!["text/plain".to_string()],
            byte_length: inline_text.len() as u64,
            inline_utf8: Some(inline_text),
        }),
    )?;
    match channel.recv_frame(stream)? {
        WireFrame::ClipboardAck { ticket_id, status } => {
            ensure!(ticket_id == *ticket_uuid.as_bytes(), "ClipboardAck ticket_id mismatch");
            ensure!(status == 0, "ClipboardAck returned error status {status}");
            report.clipboard_ack_ok = true;
        }
        other => bail!(
            "MockMacHub expected ClipboardAck (0x33), got 0x{:02x}",
            other.frame_type()
        ),
    }

    // 5. FileOffer + 2-chunk FileChunk -> verify FileAck
    let transfer_uuid = Uuid::new_v4();
    let mut expected_sha = sha256_hex(&config.sample_file_bytes);
    if config.corrupt_file_checksum {
        expected_sha = "0".repeat(64);
    }
    channel.send_frame(
        stream,
        &WireFrame::FileOffer(FileOfferPayload {
            transfer_id: transfer_uuid.to_string(),
            filename: config.sample_file_name.clone(),
            total_bytes: config.sample_file_bytes.len() as u64,
            sha256_hex: expected_sha,
        }),
    )?;

    let split_idx = config.sample_file_bytes.len() / 2;
    let first_half = config.sample_file_bytes[..split_idx].to_vec();
    let second_half = config.sample_file_bytes[split_idx..].to_vec();

    channel.send_frame(
        stream,
        &WireFrame::FileChunk {
            transfer_id: *transfer_uuid.as_bytes(),
            seq: 0,
            is_final: false,
            data: first_half,
        },
    )?;
    channel.send_frame(
        stream,
        &WireFrame::FileChunk {
            transfer_id: *transfer_uuid.as_bytes(),
            seq: 1,
            is_final: true,
            data: second_half,
        },
    )?;

    match channel.recv_frame(stream)? {
        WireFrame::FileAck {
            transfer_id,
            status,
        } => {
            ensure!(
                transfer_id == *transfer_uuid.as_bytes(),
                "FileAck transfer_id mismatch"
            );
            report.file_ack_status = Some(status);
        }
        other => bail!(
            "MockMacHub expected FileAck (0x36), got 0x{:02x}",
            other.frame_type()
        ),
    }

    Ok(report)
}

fn run_mock_hub_interactive_session(
    stream: &mut TcpStream,
    mut channel: crate::crypto::EncryptedChannel,
    mode: HandshakeMode,
    client_device_id: [u8; 16],
    server_device_id: [u8; 16],
    stop: &Arc<AtomicBool>,
) -> Result<MockHubSessionReport> {
    let mut report = MockHubSessionReport {
        handshake_mode: mode.to_string(),
        client_device_id: Uuid::from_bytes(client_device_id).to_string(),
        ..MockHubSessionReport::default()
    };

    channel.send_frame(stream, &WireFrame::DeviceInfo(mock_mac_device_info(server_device_id)))?;
    stream.set_read_timeout(Some(Duration::from_millis(250)))?;
    let mut last_ping = Instant::now();

    while !stop.load(Ordering::SeqCst) {
        if last_ping.elapsed() >= Duration::from_secs(5) {
            let _ = channel.send_frame(
                stream,
                &WireFrame::HeartbeatPing {
                    timestamp_ms: now_epoch_ms(),
                },
            );
            last_ping = Instant::now();
        }
        match channel.recv_frame(stream) {
            Ok(WireFrame::DeviceInfo(info)) => {
                info!(
                    client = %info.name,
                    os = %info.os,
                    displays = info.displays.len(),
                    "MockMacHub interactive client registered"
                );
                report.client_name = info.name;
                report.client_os = info.os;
                report.client_displays = info.displays.len();
            }
            Ok(WireFrame::HeartbeatPong { timestamp_ms }) => {
                debug!(timestamp_ms, "MockMacHub received HeartbeatPong");
                report.heartbeat_rtt_ok = true;
            }
            Ok(other) => {
                debug!(frame_type = other.frame_type(), "MockMacHub received frame");
            }
            Err(err) => match find_io_error_kind(&err) {
                Some(io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => continue,
                Some(
                    io::ErrorKind::UnexpectedEof
                    | io::ErrorKind::ConnectionReset
                    | io::ErrorKind::ConnectionAborted,
                ) => break,
                _ => return Err(err),
            },
        }
    }

    Ok(report)
}
