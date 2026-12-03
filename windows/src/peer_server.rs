#![deny(unused_must_use)]

//! Real peer-to-peer Wire Protocol v1 TCP server for Windows `btScreen`.
//!
//! Lets this Windows PC act as a host/hub that accepts encrypted connections from
//! another Windows `btScreen` peer OR a macOS `btScreen` peer (with 6-digit pairing
//! code, rate limiting, LTK persistence, mDNS `_btscreen._tcp` announcement, live
//! display topology exchange, and real-time HID / edge / clipboard / file handling).

use std::io;
use std::net::{IpAddr, Ipv4Addr, TcpListener, TcpStream, UdpSocket};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use socket2::{SockRef, TcpKeepalive};
use tracing::{debug, info, warn};
use uuid::Uuid;

use crate::clipboard::{ClipboardContent, ClipboardManager};
use crate::crypto::{
    random_bytes, server_handshake, PairingRateLimiter, ServerHandshakeConfig,
};
use crate::discovery::{start_mdns_responder, MdnsResponderHandle};
use crate::display_edid::{enumerate_displays, resolve_edge_cursor_pos};
use crate::drag_drop::FileReceiver;
use crate::input_inject::{InputInjector, Win32InputInjector};
use crate::protocol::{
    DeviceInfoPayload, DisplayDescriptor, HandshakeMode, ScreenEdge, WireFrame, DEFAULT_LAN_PORT,
    PROTOCOL_VERSION,
};
use crate::session::PairedHostStore;

/// Events emitted by `PeerServerHandle` to update the desktop GUI & tray.
#[derive(Debug, Clone)]
pub enum PeerServerEvent {
    Listening {
        local_ip: String,
        port: u16,
        pairing_code: String,
    },
    PeerConnected {
        peer_id: String,
        peer_name: String,
        peer_os: String,
        displays: Vec<DisplayDescriptor>,
        handshake_mode: String,
    },
    PeerDisconnected {
        peer_name: String,
        reason: String,
    },
    StatusLog(String),
}

/// Generates a cryptographically random 6-digit numeric pairing code (e.g. `"482913"`).
pub fn generate_pairing_code() -> String {
    let bytes = random_bytes::<4>().unwrap_or([0x12, 0x34, 0x56, 0x78]);
    let n = u32::from_be_bytes(bytes) % 1_000_000;
    format!("{n:06}")
}

/// Detects the preferred non-loopback local LAN IPv4 address using a non-sending UDP route probe.
pub fn detect_local_ipv4() -> String {
    if let Ok(sock) = UdpSocket::bind("0.0.0.0:0") {
        // Connect on UDP does not transmit any packet; the OS picks the outbound LAN interface.
        for probe in ["192.168.1.1:80", "10.0.0.1:80", "8.8.8.8:80"] {
            if sock.connect(probe).is_ok() {
                if let Ok(addr) = sock.local_addr() {
                    if let IpAddr::V4(v4) = addr.ip() {
                        if !v4.is_loopback() && !v4.is_unspecified() {
                            return v4.to_string();
                        }
                    }
                }
            }
        }
    }
    Ipv4Addr::LOCALHOST.to_string()
}

/// Live handle to the background Windows peer server & mDNS advertiser.
pub struct PeerServerHandle {
    local_ip: String,
    port: u16,
    pairing_code: Arc<Mutex<String>>,
    rate_limiter: Arc<Mutex<PairingRateLimiter>>,
    stop_flag: Arc<AtomicBool>,
    disconnect_peer_flag: Arc<AtomicBool>,
    mdns: Option<MdnsResponderHandle>,
    thread: Option<JoinHandle<()>>,
}

impl PeerServerHandle {
    pub fn local_ip(&self) -> &str {
        &self.local_ip
    }

    pub fn port(&self) -> u16 {
        self.port
    }

    pub fn pairing_code(&self) -> String {
        self.pairing_code
            .lock()
            .map(|g| g.clone())
            .unwrap_or_default()
    }

    /// Rotates the active 6-digit pairing code and resets the brute-force rate limiter.
    pub fn regenerate_pairing_code(&self) -> String {
        let next = generate_pairing_code();
        if let Ok(mut guard) = self.pairing_code.lock() {
            *guard = next.clone();
        }
        if let Ok(mut rl) = self.rate_limiter.lock() {
            rl.reset();
        }
        next
    }

    /// Disconnects any currently connected inbound peer while keeping the server listening.
    pub fn disconnect_current_peer(&self) {
        self.disconnect_peer_flag.store(true, Ordering::SeqCst);
    }

    pub fn stop(&mut self) {
        self.stop_flag.store(true, Ordering::SeqCst);
        self.disconnect_peer_flag.store(true, Ordering::SeqCst);
        if let Some(mut mdns) = self.mdns.take() {
            mdns.stop();
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for PeerServerHandle {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Starts the Wire v1 TCP peer server on `preferred_port` (falling back to any OS port if busy)
/// and announces `_btscreen._tcp.local.` over mDNS so other Windows / Mac `btScreen` instances
/// discover this PC automatically.
pub fn start_peer_server(
    preferred_port: u16,
    download_dir: PathBuf,
    on_event: Arc<dyn Fn(PeerServerEvent) + Send + Sync + 'static>,
) -> Result<PeerServerHandle> {
    let listener = TcpListener::bind(("0.0.0.0", preferred_port))
        .or_else(|_| TcpListener::bind(("0.0.0.0", 0)))
        .context("failed to bind Windows btScreen peer TCP listener")?;
    let port = listener.local_addr()?.port();
    listener
        .set_nonblocking(true)
        .context("set peer listener nonblocking")?;

    let local_ip = detect_local_ipv4();
    let local_name = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "Windows-PC".to_string());
    let initial_code = generate_pairing_code();
    let pairing_code = Arc::new(Mutex::new(initial_code.clone()));
    let rate_limiter = Arc::new(Mutex::new(PairingRateLimiter::default()));
    let stop_flag = Arc::new(AtomicBool::new(false));
    let disconnect_peer_flag = Arc::new(AtomicBool::new(false));

    // Advertise over mDNS (best-effort; never fail server startup if firewall blocks UDP 5353)
    let mdns = match start_mdns_responder(
        local_name.clone(),
        port,
        vec![
            ("os".to_string(), "windows".to_string()),
            ("v".to_string(), "1".to_string()),
        ],
    ) {
        Ok(handle) => Some(handle),
        Err(err) => {
            warn!("mDNS announcement unavailable (manual IP:port still works): {err:#}");
            None
        }
    };

    on_event(PeerServerEvent::Listening {
        local_ip: local_ip.clone(),
        port,
        pairing_code: initial_code,
    });

    let code_bg = pairing_code.clone();
    let rl_bg = rate_limiter.clone();
    let stop_bg = stop_flag.clone();
    let disconnect_bg = disconnect_peer_flag.clone();
    let event_bg = on_event.clone();

    let thread = thread::spawn(move || {
        while !stop_bg.load(Ordering::SeqCst) {
            match listener.accept() {
                Ok((stream, remote_addr)) => {
                    disconnect_bg.store(false, Ordering::SeqCst);
                    let _ = stream.set_nonblocking(false);
                    event_bg(PeerServerEvent::StatusLog(format!(
                        "收到来自 {} 的加密连接请求…",
                        remote_addr.ip()
                    )));
                    handle_inbound_peer(
                        stream,
                        remote_addr.ip().to_string(),
                        &local_name,
                        &code_bg,
                        &rl_bg,
                        &stop_bg,
                        &disconnect_bg,
                        &download_dir,
                        &event_bg,
                    );
                }
                Err(ref err) if err.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(80));
                }
                Err(err) => {
                    if !stop_bg.load(Ordering::SeqCst) {
                        warn!("peer listener accept error: {err}");
                        thread::sleep(Duration::from_millis(200));
                    }
                }
            }
        }
    });

    Ok(PeerServerHandle {
        local_ip,
        port,
        pairing_code,
        rate_limiter,
        stop_flag,
        disconnect_peer_flag,
        mdns,
        thread: Some(thread),
    })
}

fn configure_stream(stream: &TcpStream) {
    let _ = stream.set_nodelay(true);
    let sock_ref = SockRef::from(stream);
    let keepalive = TcpKeepalive::new()
        .with_time(Duration::from_secs(10))
        .with_interval(Duration::from_secs(3));
    if let Err(err) = sock_ref.set_tcp_keepalive(&keepalive) {
        debug!("keepalive setup note: {err}");
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_inbound_peer(
    mut stream: TcpStream,
    remote_ip: String,
    local_name: &str,
    pairing_code: &Arc<Mutex<String>>,
    rate_limiter: &Arc<Mutex<PairingRateLimiter>>,
    stop_flag: &Arc<AtomicBool>,
    disconnect_peer_flag: &Arc<AtomicBool>,
    download_dir: &PathBuf,
    on_event: &Arc<dyn Fn(PeerServerEvent) + Send + Sync + 'static>,
) {
    configure_stream(&stream);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let mut store =
        PairedHostStore::load_default().unwrap_or_else(|_| PairedHostStore::in_memory());
    let server_device_id = store.local_device_id();
    let active_code = pairing_code
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| generate_pairing_code());

    let mut known_ltks = std::collections::HashMap::new();
    for host in store.hosts() {
        if let (Ok(uid), Ok(ltk)) = (Uuid::parse_str(&host.device_id), host.ltk_bytes()) {
            known_ltks.insert(*uid.as_bytes(), ltk);
        }
    }

    let outcome = {
        let mut rl = rate_limiter
            .lock()
            .unwrap_or_else(|e| e.into_inner());
        let cfg = ServerHandshakeConfig {
            server_device_id,
            active_pairing_code: Some(active_code.as_str()),
            known_ltks: &known_ltks,
            rate_limiter: Some(&mut rl),
        };
        server_handshake(&mut stream, cfg)
    };

    let mut outcome = match outcome {
        Ok(ok) => ok,
        Err(err) => {
            on_event(PeerServerEvent::StatusLog(format!(
                "对端 {remote_ip} 握手未通过：{err:#}"
            )));
            return;
        }
    };

    let peer_uuid_str = Uuid::from_bytes(outcome.peer_device_id).to_string();
    if outcome.mode == HandshakeMode::PairWithCode {
        store.upsert(
            outcome.peer_device_id,
            String::new(),
            remote_ip.clone(),
            DEFAULT_LAN_PORT,
            outcome.keys.ltk,
        );
        let _ = store.save();
    }

    let displays = enumerate_displays();
    let local_info = DeviceInfoPayload {
        device_id: Uuid::from_bytes(server_device_id).to_string(),
        name: local_name.to_string(),
        os: "windows".to_string(),
        protocol_version: PROTOCOL_VERSION,
        displays: displays.clone(),
    };
    if let Err(err) = outcome
        .channel
        .send_frame(&mut stream, &WireFrame::DeviceInfo(local_info))
    {
        on_event(PeerServerEvent::StatusLog(format!(
            "发送本机显示器信息失败：{err:#}"
        )));
        return;
    }

    let _ = stream.set_read_timeout(Some(Duration::from_millis(200)));
    let mut injector = Win32InputInjector::new();
    let clipboard = ClipboardManager::new();
    let mut file_receiver = FileReceiver::new(download_dir.clone());
    let mut peer_name = remote_ip.clone();
    let mut announced_peer = false;
    let mut last_ping = SystemTime::now();

    while !stop_flag.load(Ordering::SeqCst) && !disconnect_peer_flag.load(Ordering::SeqCst) {
        if last_ping.elapsed().unwrap_or_default() >= Duration::from_secs(10) {
            let ts = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_millis() as u64;
            if outcome
                .channel
                .send_frame(&mut stream, &WireFrame::HeartbeatPing { timestamp_ms: ts })
                .is_err()
            {
                break;
            }
            last_ping = SystemTime::now();
        }

        match outcome.channel.recv_frame(&mut stream) {
            Ok(WireFrame::DeviceInfo(info)) => {
                peer_name = info.name.clone();
                if outcome.mode == HandshakeMode::PairWithCode {
                    store.upsert(
                        outcome.peer_device_id,
                        info.name.clone(),
                        remote_ip.clone(),
                        DEFAULT_LAN_PORT,
                        outcome.keys.ltk,
                    );
                    let _ = store.save();
                }
                announced_peer = true;
                info!(peer = %info.name, os = %info.os, displays = info.displays.len(), "inbound peer connected");
                on_event(PeerServerEvent::PeerConnected {
                    peer_id: peer_uuid_str.clone(),
                    peer_name: info.name,
                    peer_os: info.os,
                    displays: info.displays,
                    handshake_mode: outcome.mode.to_string(),
                });
            }
            Ok(WireFrame::HeartbeatPing { timestamp_ms }) => {
                let _ = outcome
                    .channel
                    .send_frame(&mut stream, &WireFrame::HeartbeatPong { timestamp_ms });
            }
            Ok(WireFrame::HeartbeatPong { .. }) => {}
            Ok(WireFrame::EnterEdge {
                edge,
                normalized_ratio,
                display_index,
            }) => {
                let (x, y) = resolve_edge_cursor_pos(&displays, display_index, edge, normalized_ratio);
                injector.warp_cursor(x, y);
            }
            Ok(WireFrame::ReturnEdge { .. }) => {}
            Ok(WireFrame::ReleaseAll) => injector.release_all(),
            Ok(WireFrame::Keyboard(rep)) => injector.apply_keyboard(&rep),
            Ok(WireFrame::Pointer(rep)) => injector.apply_pointer(&rep),
            Ok(WireFrame::PointerHighRes(rep)) => injector.apply_pointer_high_res(&rep),
            Ok(WireFrame::Consumer(rep)) => injector.apply_consumer(&rep),
            Ok(WireFrame::ClipboardTicket(ticket)) => {
                if let Some(text) = ticket.inline_utf8 {
                    let status = if clipboard.write_content(&ClipboardContent::Text(text)).is_ok() {
                        0
                    } else {
                        1
                    };
                    if let Ok(uid) = Uuid::parse_str(&ticket.ticket_id) {
                        let _ = outcome.channel.send_frame(
                            &mut stream,
                            &WireFrame::ClipboardAck {
                                ticket_id: *uid.as_bytes(),
                                status,
                            },
                        );
                    }
                }
            }
            Ok(WireFrame::FileOffer(offer)) => {
                let filename = offer.filename.clone();
                if let Err(err) = file_receiver.begin_offer(offer) {
                    on_event(PeerServerEvent::StatusLog(format!(
                        "拒绝接收文件 {filename}：{err:#}"
                    )));
                }
            }
            Ok(WireFrame::FileChunk {
                transfer_id,
                seq,
                is_final,
                data,
            }) => match file_receiver.push_chunk(transfer_id, seq, is_final, &data) {
                Ok(Some(saved)) => {
                    let _ = outcome.channel.send_frame(
                        &mut stream,
                        &WireFrame::FileAck {
                            transfer_id,
                            status: 0,
                        },
                    );
                    on_event(PeerServerEvent::StatusLog(format!(
                        "已接收并校验文件：{}",
                        saved.display()
                    )));
                }
                Ok(None) => {}
                Err(err) => {
                    let status = if err.to_string().contains("SHA-256") { 2 } else { 1 };
                    let _ = outcome.channel.send_frame(
                        &mut stream,
                        &WireFrame::FileAck { transfer_id, status },
                    );
                    on_event(PeerServerEvent::StatusLog(format!("文件校验失败：{err:#}")));
                }
            },
            Ok(_) => {}
            Err(err) => {
                let is_timeout = err.chain().any(|cause| {
                    cause.downcast_ref::<io::Error>().is_some_and(|io_err| {
                        matches!(
                            io_err.kind(),
                            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                        )
                    })
                });
                if is_timeout {
                    continue;
                }
                break;
            }
        }
    }

    injector.release_all();
    if announced_peer {
        on_event(PeerServerEvent::PeerDisconnected {
            peer_name,
            reason: "连接已关闭".to_string(),
        });
    }
}

/// Computes a concise screen edge label in Chinese.
pub fn edge_label_zh(edge: ScreenEdge) -> &'static str {
    match edge {
        ScreenEdge::Left => "左侧",
        ScreenEdge::Right => "右侧",
        ScreenEdge::Top => "上方",
        ScreenEdge::Bottom => "下方",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pairing_code_is_always_six_ascii_digits() {
        for _ in 0..16 {
            let code = generate_pairing_code();
            assert_eq!(code.len(), 6);
            assert!(code.bytes().all(|b| b.is_ascii_digit()));
        }
    }

    #[test]
    fn detect_local_ipv4_returns_valid_ip() {
        let ip = detect_local_ipv4();
        assert!(ip.parse::<Ipv4Addr>().is_ok(), "unexpected IP: {ip}");
    }
}
