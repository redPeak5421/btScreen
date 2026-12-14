#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]
#![deny(unused_must_use)]

//! btScreen Windows 10/11 Peer-to-Peer & BLE HID Desktop GUI (`btScreen-WinAgent.exe`).
//!
//! Styled 1:1 after the macOS `btScreen` desktop app:
//! - Native WinRT BLE HID-over-GATT (`0x1812`) composite keyboard + mouse + consumer peripheral
//!   allowing direct Bluetooth control of iPhone / iPad / Android phones (with live Win32 capture
//!   & `Esc × 3` emergency return).
//! - Built-in Wire Protocol v1 encrypted LAN peer server (`58221`) & client supporting symmetric
//!   Win ↔ Win and Win ↔ Mac 1–2ms bidirectional control, clipboard sync, and SHA-256 file transfer.
//! - Dark midnight blueprint interactive true-scale multi-screen canvas & Win32 system tray.

use std::collections::{HashSet, VecDeque};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU8, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::Duration;

use anyhow::{Context, Result};
use chrono::Local;
use slint::{CloseRequestResponse, ComponentHandle, ModelRc, SharedString, VecModel, Weak};
use uuid::Uuid;

use btscreen_win_agent::ble_hid_peripheral::{
    translate_keyboard_for_ios, BleHidEvent, BleHidPeripheralHandle, BleHidSender,
};
use btscreen_win_agent::bluetooth_enum::{
    enumerate_bluetooth_devices, BluetoothDeviceCategory, WindowsBluetoothDevice,
};
use btscreen_win_agent::clipboard::{ClipboardContent, ClipboardManager};
use btscreen_win_agent::crypto::{compute_golden_crypto_vector, sha256_hex};
use btscreen_win_agent::discovery::{discover_hosts, parse_host_port, DiscoveredHost};
use btscreen_win_agent::display_edid::{
    ensure_per_monitor_dpi_awareness, enumerate_displays, resolve_edge_cursor_pos,
};
use btscreen_win_agent::drag_drop::FileReceiver;
use btscreen_win_agent::input_capture::{CapturedWinEvent, Win32CaptureHandle};
use btscreen_win_agent::input_inject::{InputInjector, Win32InputInjector};
use btscreen_win_agent::peer_server::{
    edge_label_zh, start_peer_server, PeerServerEvent, PeerServerHandle,
};
use btscreen_win_agent::preferences::{map_phone_wheel_v, PhoneScrollDirection, UserPreferences};
use btscreen_win_agent::protocol::{DisplayDescriptor, ScreenEdge, DEFAULT_LAN_PORT};
use btscreen_win_agent::session::{
    run_client_session, start_mock_mac_hub, AgentConfig, MockMacHubConfig, PairedHostStore,
};
use btscreen_win_agent::startup::{
    acquire_single_instance, is_launch_at_login_enabled, set_launch_at_login,
    should_start_minimized, SingleInstanceOutcome,
};
use btscreen_win_agent::tray::{open_folder_in_explorer, TrayCommand, TrayState, Win32TrayRunner};

slint::include_modules!();

const MAX_LOG_LINES: usize = 120;

struct SharedLogBuffer {
    lines: Mutex<VecDeque<String>>,
}

impl SharedLogBuffer {
    fn new() -> Self {
        Self {
            lines: Mutex::new(VecDeque::with_capacity(MAX_LOG_LINES)),
        }
    }

    fn push(&self, message: impl AsRef<str>) -> (String, i32) {
        let now = Local::now().format("%H:%M:%S");
        let line = format!("[{now}] {}", message.as_ref());

        let mut guard = self.lines.lock().expect("log lock poisoned");
        if guard.len() >= MAX_LOG_LINES {
            guard.pop_front();
        }
        guard.push_back(line);
        let count = guard.len() as i32;
        let text = guard.iter().cloned().collect::<Vec<_>>().join("\n");
        (text, count)
    }

    fn snapshot(&self) -> (String, i32) {
        let guard = self.lines.lock().expect("log lock poisoned");
        let count = guard.len() as i32;
        let text = guard.iter().cloned().collect::<Vec<_>>().join("\n");
        (text, count)
    }

    fn clear(&self) {
        if let Ok(mut guard) = self.lines.lock() {
            guard.clear();
        }
    }
}

#[derive(Clone, Debug)]
struct ConnectedPeerSummary {
    name: String,
    os: String,
    endpoint: String,
    direction: String,
}

#[derive(Clone, Debug)]
struct DeviceRowData {
    name: String,
    subtitle: String,
    badge: String,
    transport_badge: String,
    kind: i32,
    os_kind: i32,
    endpoint: String,
    is_online: bool,
    has_ltk: bool,
}

impl DeviceRowData {
    fn into_slint(self) -> DeviceRowItem {
        DeviceRowItem {
            name: SharedString::from(self.name),
            subtitle: SharedString::from(self.subtitle),
            badge: SharedString::from(self.badge),
            transport_badge: SharedString::from(self.transport_badge),
            kind: self.kind,
            os_kind: self.os_kind,
            endpoint: SharedString::from(self.endpoint),
            is_online: self.is_online,
            has_ltk: self.has_ltk,
        }
    }
}

#[derive(Clone, Debug)]
struct CanvasGeometryState {
    local_w_mm: f64,
    local_h_mm: f64,
    local_rect_px: (i32, i32, u32, u32),
    remote_w_mm: f64,
    remote_h_mm: f64,
    remote_uses_live_edid: bool,
    remote_os_kind: i32,      // 0=Win, 1=Mac, 2=iOS/Phone
    remote_preset_index: i32, // 0=14", 1=16", 2=24", 3=27", 4=iPhone, 5=iPad
    peer_edge_index: i32,
    peer_offset_ratio: f32,
}

impl Default for CanvasGeometryState {
    fn default() -> Self {
        Self {
            local_w_mm: 597.0,
            local_h_mm: 336.0,
            local_rect_px: (0, 0, 1920, 1080),
            remote_w_mm: 345.0,
            remote_h_mm: 216.0,
            remote_uses_live_edid: false,
            remote_os_kind: 0,
            remote_preset_index: 1, // 16"
            peer_edge_index: 1,     // Right
            peer_offset_ratio: 0.5,
        }
    }
}

#[derive(Default)]
struct SharedDeviceState {
    local_ip: String,
    local_port: u16,
    local_hostname: String,
    filter_index: i32,
    connected_peer: Option<ConnectedPeerSummary>,
    lan_discovered: Vec<DiscoveredHost>,
    bt_devices: Vec<WindowsBluetoothDevice>,
}

fn format_pairing_code(raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.len() == 6 {
        format!("{} {}", &trimmed[..3], &trimmed[3..])
    } else if trimmed.is_empty() {
        "--- ---".to_string()
    } else {
        trimmed.to_string()
    }
}

fn edge_from_index(idx: i32) -> ScreenEdge {
    match idx {
        0 => ScreenEdge::Left,
        2 => ScreenEdge::Top,
        3 => ScreenEdge::Bottom,
        _ => ScreenEdge::Right,
    }
}

fn preset_dims_mm(preset_index: i32) -> (f64, f64, &'static str) {
    match preset_index {
        0 => (309.0, 193.0, "14\""),
        2 => (531.0, 299.0, "24\""),
        3 => (597.0, 336.0, "27\""),
        4 => (76.0, 159.0, "手机"),
        5 => (178.0, 248.0, "iPad"),
        _ => (345.0, 216.0, "16\""),
    }
}

fn os_kind_from_str(os: &str) -> i32 {
    let lower = os.trim().to_ascii_lowercase();
    if lower.contains("mac") || lower.contains("darwin") {
        1
    } else if lower.contains("ios") || lower.contains("ipad") || lower.contains("android") {
        2
    } else {
        0
    }
}

fn os_display_label(os: &str) -> &'static str {
    let lower = os.trim().to_ascii_lowercase();
    if lower.contains("mac") || lower.contains("darwin") {
        "Mac"
    } else if lower.contains("win") {
        "Win"
    } else if lower.contains("ios") || lower.contains("ipad") {
        "iOS"
    } else if lower.contains("android") {
        "Android"
    } else {
        "对端"
    }
}

fn primary_display(displays: &[DisplayDescriptor]) -> Option<&DisplayDescriptor> {
    displays
        .iter()
        .find(|d| d.is_primary)
        .or_else(|| displays.first())
}

fn displays_to_model(displays: &[DisplayDescriptor]) -> ModelRc<DisplayRowItem> {
    let items: Vec<DisplayRowItem> = displays
        .iter()
        .map(|d| DisplayRowItem {
            name: SharedString::from(d.name.as_str()),
            id: SharedString::from(d.id.as_str()),
            resolution: SharedString::from(format!("{} × {}", d.width, d.height)),
            physical_mm: SharedString::from(format!("{:.0} × {:.0} mm", d.width_mm, d.height_mm)),
            dpi: SharedString::from(format!("{:.0}%", d.dpi_scale * 100.0)),
            is_primary: d.is_primary,
        })
        .collect();
    ModelRc::from(Rc::new(VecModel::from(items)))
}

fn format_displays_summary(displays: &[DisplayDescriptor]) -> String {
    displays
        .iter()
        .map(|d| {
            format!(
                "{} ({}×{}, {:.0}×{:.0}mm)",
                d.name, d.width, d.height, d.width_mm, d.height_mm
            )
        })
        .collect::<Vec<_>>()
        .join(" / ")
}

/// Computes shared true-scale tile sizes (logical px) & entry zone text from physical mm.
fn compute_canvas_layout(geo: &CanvasGeometryState) -> ((f32, f32), (f32, f32), String) {
    let lw_mm = geo.local_w_mm.max(200.0);
    let lh_mm = geo.local_h_mm.max(120.0);
    let rw_mm = geo.remote_w_mm.max(60.0);
    let rh_mm = geo.remote_h_mm.max(80.0);

    let max_h_mm = lh_mm.max(rh_mm);
    let sum_w_mm = lw_mm + rw_mm;
    let scale_by_h = 104.0 / max_h_mm;
    let scale_by_w = 340.0 / sum_w_mm;
    let scale = scale_by_h.min(scale_by_w).clamp(0.14, 0.48);

    let lw = ((lw_mm * scale) as f32).clamp(96.0, 194.0);
    let lh = ((lh_mm * scale) as f32).clamp(62.0, 108.0);
    let min_rw = if geo.remote_os_kind == 2 { 34.0 } else { 72.0 };
    let rw = ((rw_mm * scale) as f32).clamp(min_rw, 186.0);
    let rh = ((rh_mm * scale) as f32).clamp(48.0, 106.0);

    let edge = edge_from_index(geo.peer_edge_index);
    let ratio = geo.peer_offset_ratio.clamp(0.0, 1.0);

    let (start_pct, end_pct) = match edge {
        ScreenEdge::Left | ScreenEdge::Right => {
            let remote_top = -rh * 0.25 + (lh - rh * 0.5) * ratio;
            let remote_bot = remote_top + rh;
            let s = ((remote_top / lh).clamp(0.0, 1.0) * 100.0).round() as i32;
            let e = ((remote_bot / lh).clamp(0.0, 1.0) * 100.0).round() as i32;
            (s.min(e), s.max(e))
        }
        ScreenEdge::Top | ScreenEdge::Bottom => {
            let remote_left = -rw * 0.25 + (lw - rw * 0.5) * ratio;
            let remote_right = remote_left + rw;
            let s = ((remote_left / lw).clamp(0.0, 1.0) * 100.0).round() as i32;
            let e = ((remote_right / lw).clamp(0.0, 1.0) * 100.0).round() as i32;
            (s.min(e), s.max(e))
        }
    };

    let range_text = format!(
        "真实比例 · {} {}%–{}% 区域滑入",
        edge_label_zh(edge),
        start_pct,
        end_pct
    );
    ((lw, lh), (rw, rh), range_text)
}

fn apply_canvas_geometry_to_ui(ui: &MainWindow, geo: &CanvasGeometryState) {
    let ((lw, lh), (rw, rh), range_text) = compute_canvas_layout(geo);
    ui.set_local_tile_w(lw);
    ui.set_local_tile_h(lh);
    ui.set_remote_tile_w(rw);
    ui.set_remote_tile_h(rh);
    ui.set_remote_os_kind(geo.remote_os_kind);
    ui.set_peer_edge_index(geo.peer_edge_index);
    ui.set_peer_offset_ratio(geo.peer_offset_ratio);
    ui.set_remote_preset_index(geo.remote_preset_index);
    ui.set_entry_range_text(SharedString::from(range_text));
}

fn apply_local_displays_to_ui(
    ui: &MainWindow,
    displays: &[DisplayDescriptor],
    geo: &mut CanvasGeometryState,
) {
    ui.set_local_displays(displays_to_model(displays));
    ui.set_local_display_count(displays.len() as i32);

    if let Some(d) = primary_display(displays) {
        geo.local_w_mm = if d.width_mm > 80.0 {
            d.width_mm
        } else {
            (d.width.max(800) as f64) * 0.23
        };
        geo.local_h_mm = if d.height_mm > 60.0 {
            d.height_mm
        } else {
            (d.height.max(600) as f64) * 0.23
        };
        geo.local_rect_px = (d.x, d.y, d.width.max(1), d.height.max(1));

        ui.set_local_display_name(SharedString::from(d.name.as_str()));
        ui.set_local_display_spec(SharedString::from(format!(
            "{} × {} · {:.0}%",
            d.width,
            d.height,
            d.dpi_scale * 100.0
        )));
        ui.set_local_display_edid(SharedString::from(format!(
            "{:.0} × {:.0} mm",
            d.width_mm, d.height_mm
        )));
    } else {
        ui.set_local_display_name(SharedString::from("Windows 主屏"));
        ui.set_local_display_spec(SharedString::from("未读取到显示器信息"));
        ui.set_local_display_edid(SharedString::from(""));
    }

    apply_canvas_geometry_to_ui(ui, geo);
}

fn build_device_rows(state: &SharedDeviceState, saved: &PairedHostStore) -> Vec<DeviceRowData> {
    let mut rows = Vec::new();
    let mut seen_endpoints = HashSet::new();
    let include_lan = state.filter_index == 0 || state.filter_index == 1;
    let include_bt = state.filter_index == 0 || state.filter_index == 2;

    if include_lan {
        if let Some(peer) = &state.connected_peer {
            if !peer.endpoint.is_empty() {
                seen_endpoints.insert(peer.endpoint.clone());
            }
            let os_label = os_display_label(&peer.os);
            rows.push(DeviceRowData {
                name: peer.name.clone(),
                subtitle: format!("{} · {}", peer.endpoint, peer.direction),
                badge: "当前使用".to_string(),
                transport_badge: format!("{os_label} · 局域网"),
                kind: 0,
                os_kind: os_kind_from_str(&peer.os),
                endpoint: peer.endpoint.clone(),
                is_online: true,
                has_ltk: true,
            });
        }

        for d in &state.lan_discovered {
            let target_ip = d
                .ip
                .map(|ip| ip.to_string())
                .unwrap_or_else(|| d.host.clone());
            let ep = format!("{}:{}", target_ip, d.port);

            let is_self = (target_ip == state.local_ip || target_ip == "127.0.0.1")
                && d.port == state.local_port
                || (d.instance_name.eq_ignore_ascii_case(&state.local_hostname)
                    && d.port == state.local_port);
            if is_self || !seen_endpoints.insert(ep.clone()) {
                continue;
            }

            let os_txt = d.txt.get("os").map(|s| s.as_str()).unwrap_or("");
            let os_label = os_display_label(os_txt);
            let has_ltk = saved.find_by_endpoint(&target_ip, d.port).is_some();

            rows.push(DeviceRowData {
                name: d.instance_name.clone(),
                subtitle: ep.clone(),
                badge: if has_ltk {
                    "在线 · 免码".to_string()
                } else {
                    "局域网在线".to_string()
                },
                transport_badge: format!("{os_label} · 局域网"),
                kind: 1,
                os_kind: os_kind_from_str(os_txt),
                endpoint: ep,
                is_online: true,
                has_ltk,
            });
        }

        for host in saved.hosts() {
            let ep = format!("{}:{}", host.host, host.port);
            if !seen_endpoints.insert(ep.clone()) {
                continue;
            }
            let name = if host.name.trim().is_empty() {
                format!("已配对设备 ({})", host.host)
            } else {
                host.name.clone()
            };
            rows.push(DeviceRowData {
                name,
                subtitle: ep.clone(),
                badge: "已配对 · 免码".to_string(),
                transport_badge: "局域网 LTK".to_string(),
                kind: 2,
                os_kind: 0,
                endpoint: ep,
                is_online: false,
                has_ltk: true,
            });
        }
    }

    if include_bt {
        for bt in &state.bt_devices {
            let os_kind = match bt.category {
                BluetoothDeviceCategory::Phone => 2,
                BluetoothDeviceCategory::Computer => 0,
                _ => 3,
            };
            rows.push(DeviceRowData {
                name: bt.name.clone(),
                subtitle: bt.address.clone(),
                badge: if bt.connected {
                    "蓝牙已连".to_string()
                } else {
                    "蓝牙已配对".to_string()
                },
                transport_badge: bt.category.label_zh().to_string(),
                kind: 3,
                os_kind,
                endpoint: bt.address.clone(),
                is_online: bt.connected,
                has_ltk: false,
            });
        }
    }

    rows
}

fn sync_devices_to_ui(
    ui_weak: &Weak<MainWindow>,
    device_state: &Arc<Mutex<SharedDeviceState>>,
) {
    let saved = PairedHostStore::load_default().unwrap_or_else(|_| PairedHostStore::in_memory());
    let rows = {
        let guard = device_state.lock().expect("device state lock poisoned");
        build_device_rows(&guard, &saved)
    };
    let count = rows.len();
    let _ = ui_weak.upgrade_in_event_loop(move |ui| {
        let items: Vec<DeviceRowItem> = rows.into_iter().map(DeviceRowData::into_slint).collect();
        ui.set_device_count_label(SharedString::from(format!("共 {count} 台")));
        ui.set_visible_devices(ModelRc::from(Rc::new(VecModel::from(items))));
    });
}

fn push_log(ui_weak: &Weak<MainWindow>, logs: &Arc<SharedLogBuffer>, msg: impl AsRef<str>) {
    let (text, count) = logs.push(msg);
    let _ = ui_weak.upgrade_in_event_loop(move |ui| {
        ui.set_log_text(SharedString::from(text));
        ui.set_log_count(count);
    });
}

fn send_tray_state(tx: &Mutex<mpsc::Sender<TrayState>>, state: TrayState) {
    if let Ok(guard) = tx.lock() {
        let _ = guard.send(state);
    }
}

#[cfg(windows)]
fn query_live_cursor_pos() -> Option<(i32, i32)> {
    use windows_sys::Win32::Foundation::POINT;
    use windows_sys::Win32::UI::WindowsAndMessaging::{GetCursorPos, GetPhysicalCursorPos};
    let mut pt = POINT { x: 0, y: 0 };
    if unsafe { GetPhysicalCursorPos(&mut pt) } != 0 {
        return Some((pt.x, pt.y));
    }
    if unsafe { GetCursorPos(&mut pt) } != 0 {
        Some((pt.x, pt.y))
    } else {
        None
    }
}

#[cfg(not(windows))]
fn query_live_cursor_pos() -> Option<(i32, i32)> {
    None
}

fn run_embedded_self_test() -> Result<String> {
    let displays = enumerate_displays();
    anyhow::ensure!(!displays.is_empty(), "未检测到可用显示器");

    let golden = compute_golden_crypto_vector();
    anyhow::ensure!(
        golden["c2s_seq0_ciphertext_hex"].is_string()
            && golden["s2c_seq0_ciphertext_hex"].is_string(),
        "加密黄金向量校验失败"
    );

    let temp_dir = std::env::temp_dir().join(format!("btscreen_gui_selftest_{}", Uuid::new_v4()));
    let store_path = temp_dir.join("paired_hosts.json");
    let download_dir = temp_dir.join("downloads");
    std::fs::create_dir_all(&download_dir).context("创建自检临时目录失败")?;

    let payload =
        b"btScreen GUI live self-test payload: X25519 + HKDF + ChaCha20-Poly1305!".to_vec();
    let expected_sha = sha256_hex(&payload);

    let hub = start_mock_mac_hub(MockMacHubConfig {
        bind_addr: "127.0.0.1:0".to_string(),
        pairing_code: "482913".to_string(),
        max_connections: Some(2),
        run_scripted_probe: true,
        sample_file_bytes: payload,
        corrupt_file_checksum: false,
        ..MockMacHubConfig::default()
    })?;
    let hub_port = hub.port();

    let mut store = PairedHostStore::load_from(store_path.clone())?;
    let mut inj1 = Win32InputInjector::new_dry_run();
    let cfg1 = AgentConfig {
        host: "127.0.0.1".to_string(),
        port: hub_port,
        pairing_code: Some("482913".to_string()),
        download_dir: download_dir.clone(),
        dry_run_input: true,
        enable_capture: false,
        ..AgentConfig::default()
    };
    let s1 = run_client_session(&cfg1, &mut store, &mut inj1, None, None)
        .context("自检会话 1（配对码握手）失败")?;
    anyhow::ensure!(s1.ltk_persisted, "自检会话 1 未持久化 LTK");
    anyhow::ensure!(s1.files_received.len() == 1, "自检会话 1 文件接收失败");

    let mut reloaded = PairedHostStore::load_from(store_path)?;
    let mut inj2 = Win32InputInjector::new_dry_run();
    let cfg2 = AgentConfig {
        host: "127.0.0.1".to_string(),
        port: hub_port,
        pairing_code: None,
        download_dir: download_dir.clone(),
        dry_run_input: true,
        enable_capture: false,
        ..AgentConfig::default()
    };
    let s2 = run_client_session(&cfg2, &mut reloaded, &mut inj2, None, None)
        .context("自检会话 2（LTK 免码重连）失败")?;
    anyhow::ensure!(
        s2.handshake_mode == "ReconnectWithLTK",
        "预期 ReconnectWithLTK，实际 {}",
        s2.handshake_mode
    );
    anyhow::ensure!(s2.files_received.len() == 1, "自检会话 2 文件接收失败");

    let reports = hub.join()?;
    let _ = std::fs::remove_dir_all(&temp_dir);

    anyhow::ensure!(
        reports.len() == 2
            && reports
                .iter()
                .all(|r| r.heartbeat_rtt_ok && r.clipboard_ack_ok && r.file_ack_status == Some(0)),
        "本地回环服务端端到端校验未全通过"
    );

    Ok(format!(
        "PASS · 6位配对 + LTK重连 + HID + 剪贴板 + SHA256({}…)",
        &expected_sha[..10]
    ))
}

#[allow(clippy::too_many_arguments)]
fn ensure_ble_capture_handle(
    slot: &Arc<Mutex<Option<Win32CaptureHandle>>>,
    displays: Vec<DisplayDescriptor>,
    active_edge: ScreenEdge,
    ble_sender: BleHidSender,
    ble_connected_flag: Arc<AtomicBool>,
    edge_enabled_flag: Arc<AtomicBool>,
    phone_scroll_direction: Arc<AtomicU8>,
    geo_arc: Arc<Mutex<CanvasGeometryState>>,
    ui_weak: Weak<MainWindow>,
    logs: Arc<SharedLogBuffer>,
) -> Result<()> {
    let mut guard = slot.lock().unwrap();
    if let Some(existing) = guard.as_ref() {
        existing.update_displays(displays, vec![active_edge]);
        return Ok(());
    }

    // Lock-free channel: WH_MOUSE_LL / WH_KEYBOARD_LL hook proc ONLY does a ~50ns mpsc::send(),
    // guaranteeing zero mutex contention and preventing Windows LowLevelHooksTimeout!
    let (ev_tx, ev_rx) = mpsc::channel::<CapturedWinEvent>();
    let slot_weak = Arc::downgrade(slot);

    thread::Builder::new()
        .name("btscreen-ble-dispatch".to_string())
        .spawn(move || {
            ensure_per_monitor_dpi_awareness();
            let mut held_buttons: u8 = 0;
            let mut shadow_x: f32 = 0.5;
            let mut shadow_y: f32 = 0.5;
            let mut return_push_px: f32 = 0.0;
            let mut injector = Win32InputInjector::new();

            while let Ok(ev) = ev_rx.recv() {
                match ev {
                    CapturedWinEvent::EdgeTriggered {
                        edge,
                        normalized_ratio,
                        ..
                    } => {
                        if !ble_connected_flag.load(Ordering::SeqCst)
                            || !edge_enabled_flag.load(Ordering::SeqCst)
                        {
                            continue;
                        }
                        match edge {
                            ScreenEdge::Right => {
                                shadow_x = 0.08;
                                shadow_y = normalized_ratio;
                            }
                            ScreenEdge::Left => {
                                shadow_x = 0.92;
                                shadow_y = normalized_ratio;
                            }
                            ScreenEdge::Bottom => {
                                shadow_x = normalized_ratio;
                                shadow_y = 0.08;
                            }
                            ScreenEdge::Top => {
                                shadow_x = normalized_ratio;
                                shadow_y = 0.92;
                            }
                        }
                        return_push_px = 0.0;

                        if let Some(strong) = slot_weak.upgrade() {
                            if let Ok(g) = strong.lock() {
                                if let Some(h) = g.as_ref() {
                                    h.set_capturing(true);
                                }
                            }
                        }
                        let (log_text, log_count) = logs.push(
                            "鼠标已滑过绿线进入蓝牙手机控制（回滑边缘、按 Ctrl+Alt+Tab 或连按三次 Esc 返回电脑）",
                        );
                        let _ = ui_weak.upgrade_in_event_loop(move |ui| {
                            ui.set_is_capturing(true);
                            ui.set_status_badge(SharedString::from("正在控制手机"));
                            ui.set_sidebar_status_title(SharedString::from("正在控制手机"));
                            ui.set_log_text(SharedString::from(log_text));
                            ui.set_log_count(log_count);
                        });
                    }
                    CapturedWinEvent::RelativeMove { dx, dy } => {
                        ble_sender.send_mouse(held_buttons, dx, dy, 0, 0);

                        // Shadow-cursor seamless return across the opposite edge back to Windows
                        if held_buttons == 0 && edge_enabled_flag.load(Ordering::SeqCst) {
                            let peer_edge =
                                edge_from_index(geo_arc.lock().unwrap().peer_edge_index);
                            shadow_x = (shadow_x + (dx as f32) / 620.0).clamp(0.0, 1.0);
                            shadow_y = (shadow_y + (dy as f32) / 1120.0).clamp(0.0, 1.0);

                            let (at_return_edge, outward) = match peer_edge {
                                ScreenEdge::Right => (shadow_x <= 0.001, -(dx as f32)),
                                ScreenEdge::Left => (shadow_x >= 0.999, dx as f32),
                                ScreenEdge::Bottom => (shadow_y <= 0.001, -(dy as f32)),
                                ScreenEdge::Top => (shadow_y >= 0.999, dy as f32),
                            };
                            if at_return_edge && outward > 0.0 {
                                return_push_px += outward;
                            } else if outward < 0.0 {
                                return_push_px = (return_push_px + outward).max(0.0);
                            }

                            if return_push_px >= 24.0 {
                                return_push_px = 0.0;
                                held_buttons = 0;
                                if let Some(strong) = slot_weak.upgrade() {
                                    if let Ok(g) = strong.lock() {
                                        if let Some(h) = g.as_ref() {
                                            h.set_capturing(false);
                                        }
                                    }
                                }
                                ble_sender.release_all();
                                // Place Windows cursor gently 16px inside the docked edge
                                let current_displays = enumerate_displays();
                                let ratio = match peer_edge {
                                    ScreenEdge::Left | ScreenEdge::Right => shadow_y,
                                    ScreenEdge::Top | ScreenEdge::Bottom => shadow_x,
                                };
                                let (mut wx, mut wy) =
                                    resolve_edge_cursor_pos(&current_displays, 0, peer_edge, ratio);
                                match peer_edge {
                                    ScreenEdge::Right => wx -= 14,
                                    ScreenEdge::Left => wx += 14,
                                    ScreenEdge::Bottom => wy -= 14,
                                    ScreenEdge::Top => wy += 14,
                                }
                                injector.warp_cursor(wx, wy);

                                let (log_text, log_count) =
                                    logs.push("鼠标已从手机边缘回滑返回 Windows 电脑");
                                let _ = ui_weak.upgrade_in_event_loop(move |ui| {
                                    ui.set_is_capturing(false);
                                    ui.set_status_badge(SharedString::from("蓝牙手机已连"));
                                    ui.set_sidebar_status_title(SharedString::from("手机已连接"));
                                    ui.set_log_text(SharedString::from(log_text));
                                    ui.set_log_count(log_count);
                                });
                            }
                        }
                    }
                    CapturedWinEvent::MouseButton { buttons } => {
                        held_buttons = buttons;
                        ble_sender.send_mouse(buttons, 0, 0, 0, 0);
                    }
                    CapturedWinEvent::Wheel { v, h } => {
                        let direction = PhoneScrollDirection::from_u8(
                            phone_scroll_direction.load(Ordering::Relaxed),
                        );
                        let mapped_v = map_phone_wheel_v(v, direction);
                        ble_sender.send_mouse(held_buttons, 0, 0, mapped_v, h);
                    }
                    CapturedWinEvent::Keyboard(rep) => {
                        // Automatically map Windows Ctrl+A/C/V/X/Z/Y/F/S/H/Space -> iOS Cmd (⌘)!
                        let mapped = translate_keyboard_for_ios(rep);
                        ble_sender.send_keyboard(mapped);
                    }
                    CapturedWinEvent::ToggleHotkey { was_capturing } => {
                        if !ble_connected_flag.load(Ordering::SeqCst) {
                            continue;
                        }
                        if was_capturing {
                            // Hook thread already flipped capturing -> false immediately!
                            held_buttons = 0;
                            return_push_px = 0.0;
                            ble_sender.release_all();
                            let (log_text, log_count) =
                                logs.push("快捷键 Ctrl+Alt+Tab：已释放手机键鼠并返回 Windows 电脑");
                            let _ = ui_weak.upgrade_in_event_loop(move |ui| {
                                ui.set_is_capturing(false);
                                ui.set_status_badge(SharedString::from("蓝牙手机已连"));
                                ui.set_sidebar_status_title(SharedString::from("手机已连接"));
                                ui.set_log_text(SharedString::from(log_text));
                                ui.set_log_count(log_count);
                            });
                        } else {
                            shadow_x = 0.5;
                            shadow_y = 0.5;
                            return_push_px = 0.0;
                            if let Some(strong) = slot_weak.upgrade() {
                                if let Ok(g) = strong.lock() {
                                    if let Some(h) = g.as_ref() {
                                        h.set_capturing(true);
                                    }
                                }
                            }
                            let (log_text, log_count) = logs.push(
                                "快捷键 Ctrl+Alt+Tab：已开始控制手机（再按一次或连按三次 Esc 返回）",
                            );
                            let _ = ui_weak.upgrade_in_event_loop(move |ui| {
                                ui.set_is_capturing(true);
                                ui.set_status_badge(SharedString::from("正在控制手机"));
                                ui.set_sidebar_status_title(SharedString::from("正在控制手机"));
                                ui.set_log_text(SharedString::from(log_text));
                                ui.set_log_count(log_count);
                            });
                        }
                    }
                    CapturedWinEvent::EmergencyExit => {
                        held_buttons = 0;
                        return_push_px = 0.0;
                        ble_sender.release_all();
                        let (log_text, log_count) =
                            logs.push("连按三次 Esc：已释放手机键鼠并返回 Windows 电脑");
                        let _ = ui_weak.upgrade_in_event_loop(move |ui| {
                            ui.set_is_capturing(false);
                            ui.set_status_badge(SharedString::from("蓝牙手机已连"));
                            ui.set_sidebar_status_title(SharedString::from("手机已连接"));
                            ui.set_log_text(SharedString::from(log_text));
                            ui.set_log_count(log_count);
                        });
                    }
                }
            }
        })
        .context("spawn btscreen-ble-dispatch thread")?;

    let handle = Win32CaptureHandle::start(
        displays,
        active_edge,
        Box::new(move |ev| {
            let _ = ev_tx.send(ev);
        }),
    )?;

    *guard = Some(handle);
    Ok(())
}

fn main() -> Result<()> {
    // Must be called BEFORE creating any Win32/Slint window so all display & cursor coordinates
    // stay in consistent physical pixels on 125%/150%/175%/200% DPI scaled laptops.
    ensure_per_monitor_dpi_awareness();

    let smoke_ms: Option<u64> = std::env::var("BTSCREEN_GUI_SMOKE_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok());
    let start_minimized = smoke_ms.is_none() && should_start_minimized(std::env::args());

    // Prevent duplicate tray instances (and expose AppMutex to Inno Setup during upgrades).
    let _single_instance_guard = if smoke_ms.is_none() {
        match acquire_single_instance() {
            SingleInstanceOutcome::Primary(guard) => Some(guard),
            SingleInstanceOutcome::AlreadyRunning => {
                return Ok(());
            }
        }
    } else {
        None
    };

    let env_filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    let _ = tracing_subscriber::fmt()
        .with_env_filter(env_filter)
        .with_target(false)
        .try_init();

    let ui = MainWindow::new().context("failed to initialize Slint MainWindow")?;
    let initial_prefs = UserPreferences::load_default();
    ui.set_launch_at_login(is_launch_at_login_enabled());
    ui.set_phone_scroll_follow_host(initial_prefs.phone_scroll_direction.is_follow_host());
    let logs = Arc::new(SharedLogBuffer::new());
    let active_outbound_stop: Arc<Mutex<Option<Arc<AtomicBool>>>> = Arc::new(Mutex::new(None));
    let app_exiting = Arc::new(AtomicBool::new(false));
    let ble_connected_flag = Arc::new(AtomicBool::new(false));
    let edge_enabled_flag = Arc::new(AtomicBool::new(true));
    let phone_scroll_direction = Arc::new(AtomicU8::new(
        initial_prefs.phone_scroll_direction.to_u8(),
    ));
    let user_prefs = Arc::new(Mutex::new(initial_prefs));
    let ble_capture_slot: Arc<Mutex<Option<Win32CaptureHandle>>> = Arc::new(Mutex::new(None));

    let local_hostname = std::env::var("COMPUTERNAME")
        .or_else(|_| std::env::var("HOSTNAME"))
        .unwrap_or_else(|_| "Windows-PC".to_string());

    // Initial displays & true-scale EDID canvas geometry
    let initial_displays = enumerate_displays();
    let canvas_geo = Arc::new(Mutex::new(CanvasGeometryState::default()));
    {
        let mut geo = canvas_geo.lock().unwrap();
        apply_local_displays_to_ui(&ui, &initial_displays, &mut geo);
    }
    let displays_summary = Arc::new(Mutex::new(format_displays_summary(&initial_displays)));
    let download_dir = FileReceiver::default_download_dir();
    ui.set_download_dir_display(SharedString::from(download_dir.display().to_string()));

    // Instant startup device population: real Windows Bluetooth + saved LTK hosts
    let initial_bt = enumerate_bluetooth_devices();
    let initial_bt_count = initial_bt.len();
    let device_state = Arc::new(Mutex::new(SharedDeviceState {
        local_ip: "127.0.0.1".to_string(),
        local_port: DEFAULT_LAN_PORT,
        local_hostname: local_hostname.clone(),
        filter_index: 0,
        connected_peer: None,
        lan_discovered: Vec::new(),
        bt_devices: initial_bt,
    }));

    let initial_store =
        PairedHostStore::load_default().unwrap_or_else(|_| PairedHostStore::in_memory());
    if let Some(first_saved) = initial_store.hosts().first() {
        ui.set_host_input(SharedString::from(format!(
            "{}:{}",
            first_saved.host, first_saved.port
        )));
    }
    {
        let rows = {
            let guard = device_state.lock().unwrap();
            build_device_rows(&guard, &initial_store)
        };
        ui.set_device_count_label(SharedString::from(format!("共 {} 台", rows.len())));
        let slint_rows: Vec<DeviceRowItem> =
            rows.into_iter().map(DeviceRowData::into_slint).collect();
        ui.set_visible_devices(ModelRc::from(Rc::new(VecModel::from(slint_rows))));
    }

    let (init_log, init_count) = logs.push(format!(
        "btScreen Windows 对等端已启动 · 屏幕：{} · 系统蓝牙 {} 台",
        displays_summary.lock().unwrap(),
        initial_bt_count
    ));
    ui.set_log_text(SharedString::from(init_log));
    ui.set_log_count(init_count);

    // Start background Win32 system tray icon
    let (tray_state_tx, tray_state_rx) = mpsc::channel::<TrayState>();
    let (tray_cmd_tx, tray_cmd_rx) = mpsc::channel::<TrayCommand>();
    let tray_state_tx = Arc::new(Mutex::new(tray_state_tx));

    let initial_tray_state = TrayState {
        status_text: "服务就绪".to_string(),
        peer_name: None,
        is_connected: false,
        displays_summary: displays_summary.lock().unwrap().clone(),
    };
    let _tray_thread = thread::spawn(move || {
        if let Err(err) =
            Win32TrayRunner::run(initial_tray_state, tray_state_rx, tray_cmd_tx, None)
        {
            tracing::warn!("system tray runner exited: {err:#}");
        }
    });

    // Live cursor dot updater inside the blueprint canvas (Per-Monitor V2 physical pixels)
    {
        let ui_weak_cur = ui.as_weak();
        let geo_cur = canvas_geo.clone();
        let exit_cur = app_exiting.clone();
        thread::spawn(move || {
            ensure_per_monitor_dpi_awareness();
            let mut last_uv = (0.72f32, 0.48f32);
            while !exit_cur.load(Ordering::Relaxed) {
                thread::sleep(Duration::from_millis(55));
                if let Some((cx, cy)) = query_live_cursor_pos() {
                    let (rx, ry, rw, rh) = geo_cur.lock().unwrap().local_rect_px;
                    let max_x = rw.saturating_sub(1).max(1) as f32;
                    let max_y = rh.saturating_sub(1).max(1) as f32;
                    let u = ((cx - rx) as f32 / max_x).clamp(0.0, 1.0);
                    let v = ((cy - ry) as f32 / max_y).clamp(0.0, 1.0);
                    if (u - last_uv.0).abs() > 0.004 || (v - last_uv.1).abs() > 0.004 {
                        last_uv = (u, v);
                        let _ = ui_weak_cur.upgrade_in_event_loop(move |ui| {
                            ui.set_local_cursor_u(u);
                            ui.set_local_cursor_v(v);
                        });
                    }
                }
            }
        });
    }

    // Spawn native WinRT BLE HID-over-GATT (0x1812) Peripheral worker
    let ble_hid: Arc<Mutex<BleHidPeripheralHandle>> = {
        let ui_weak_ble = ui.as_weak();
        let logs_ble = logs.clone();
        let tray_tx_ble = tray_state_tx.clone();
        let displays_sum_ble = displays_summary.clone();
        let geo_ble = canvas_geo.clone();
        let host_name_ble = local_hostname.clone();
        let ble_conn_ble = ble_connected_flag.clone();
        let edge_en_ble = edge_enabled_flag.clone();
        let phone_scroll_ble = phone_scroll_direction.clone();
        let cap_slot_ble = ble_capture_slot.clone();
        let dev_state_ble = device_state.clone();

        // We need a late-bound Weak/Arc to `ble_hid` for capture callbacks
        let ble_self_holder: Arc<Mutex<Option<Arc<Mutex<BleHidPeripheralHandle>>>>> =
            Arc::new(Mutex::new(None));
        let ble_self_for_cb = ble_self_holder.clone();

        let on_ble_event = Arc::new(move |ev: BleHidEvent| match ev {
            BleHidEvent::AdapterStatus { .. } => {}
            BleHidEvent::AdvertisingChanged(adv) => {
                let host_label = host_name_ble.clone();
                let ep_local = {
                    let st = dev_state_ble.lock().unwrap();
                    format!("{}:{}", st.local_ip, st.local_port)
                };
                if !adv {
                    ble_conn_ble.store(false, Ordering::SeqCst);
                    if let Ok(mut g) = cap_slot_ble.lock() {
                        if let Some(mut h) = g.take() {
                            h.stop();
                        }
                    }
                }
                let _ = ui_weak_ble.upgrade_in_event_loop(move |ui| {
                    ui.set_is_ble_advertising(adv);
                    if !ui.get_is_connected() && !ui.get_is_ble_connected() {
                        if adv {
                            ui.set_status_kind(1);
                            ui.set_status_badge(SharedString::from("等待手机连接"));
                            ui.set_sidebar_status_title(SharedString::from("等待手机连接"));
                            ui.set_hero_headline(SharedString::from(format!(
                                "在手机蓝牙点击「{host_label}」"
                            )));
                            ui.set_hero_subtitle(SharedString::from(
                                "若手机此前已在系统蓝牙配对过本机，请先在手机点 ⓘ 忽略此设备再重新点击本机名称连接",
                            ));
                        } else {
                            ui.set_status_kind(0);
                            ui.set_status_badge(SharedString::from("服务就绪"));
                            ui.set_sidebar_status_title(SharedString::from("本机服务就绪"));
                            ui.set_hero_headline(SharedString::from(format!(
                                "本机已就绪 · {ep_local}"
                            )));
                            ui.set_hero_subtitle(SharedString::from(
                                "可点右侧「开启手机蓝牙连接」控制手机，或通过下方 6 位配对码进行局域网跨屏互控",
                            ));
                        }
                    }
                });
            }
            BleHidEvent::ClientStatus {
                connected_count,
                has_mouse,
                has_keyboard,
                has_consumer,
            } => {
                let is_live = connected_count > 0;
                ble_conn_ble.store(is_live, Ordering::SeqCst);

                if is_live {
                    let mut chs = Vec::new();
                    if has_mouse {
                        chs.push("鼠标");
                    }
                    if has_keyboard {
                        chs.push("键盘");
                    }
                    if has_consumer {
                        chs.push("媒体键");
                    }
                    let ch_text = if chs.is_empty() {
                        "HID".to_string()
                    } else {
                        chs.join(" + ")
                    };

                    let (updated_geo, active_edge) = {
                        let mut geo = geo_ble.lock().unwrap();
                        geo.remote_os_kind = 2; // iOS/Phone silhouette
                        geo.remote_preset_index = 4; // iPhone
                        let (pw, ph, _) = preset_dims_mm(4);
                        geo.remote_w_mm = pw;
                        geo.remote_h_mm = ph;
                        (geo.clone(), edge_from_index(geo.peer_edge_index))
                    };

                    // Start passive edge-monitoring Win32 capture hook for seamless green-seam entry
                    if let Some(ble_arc) = ble_self_for_cb.lock().unwrap().clone() {
                        let sender = ble_arc.lock().unwrap().sender();
                        let _ = ensure_ble_capture_handle(
                            &cap_slot_ble,
                            enumerate_displays(),
                            active_edge,
                            sender,
                            ble_conn_ble.clone(),
                            edge_en_ble.clone(),
                            phone_scroll_ble.clone(),
                            geo_ble.clone(),
                            ui_weak_ble.clone(),
                            logs_ble.clone(),
                        );
                    }

                    let (log_text, log_count) = logs_ble.push(format!(
                        "蓝牙手机已订阅 BLE HID 键鼠服务（已连 {connected_count} 台 · 通道：{ch_text}）！点「开始控制手机」或滑过绿线即可操控"
                    ));
                    send_tray_state(
                        &tray_tx_ble,
                        TrayState {
                            status_text: format!("蓝牙手机已连 ({ch_text})"),
                            peer_name: Some("蓝牙手机".to_string()),
                            is_connected: true,
                            displays_summary: displays_sum_ble.lock().unwrap().clone(),
                        },
                    );
                    let _ = ui_weak_ble.upgrade_in_event_loop(move |ui| {
                        ui.set_is_ble_connected(true);
                        ui.set_status_kind(2);
                        ui.set_status_badge(SharedString::from("蓝牙手机已连"));
                        ui.set_sidebar_status_title(SharedString::from("手机已连接"));
                        ui.set_hero_headline(SharedString::from(format!(
                            "蓝牙手机已就绪（{ch_text}）"
                        )));
                        ui.set_hero_subtitle(SharedString::from(
                            "点击「开始控制手机」或鼠标滑过绿线即可操控手机，连按三次 Esc 立即返回电脑",
                        ));
                        ui.set_remote_peer_name(SharedString::from("蓝牙手机"));
                        ui.set_remote_size_label(SharedString::from("手机"));
                        ui.set_target_device_name(SharedString::from("蓝牙手机"));
                        apply_canvas_geometry_to_ui(&ui, &updated_geo);
                        ui.set_log_text(SharedString::from(log_text));
                        ui.set_log_count(log_count);
                    });
                } else {
                    if let Ok(g) = cap_slot_ble.lock() {
                        if let Some(h) = g.as_ref() {
                            h.set_capturing(false);
                        }
                    }
                    let (log_text, log_count) = logs_ble.push("蓝牙手机已断开 BLE HID 订阅通道");
                    send_tray_state(
                        &tray_tx_ble,
                        TrayState {
                            status_text: "等待手机连接".to_string(),
                            peer_name: None,
                            is_connected: false,
                            displays_summary: displays_sum_ble.lock().unwrap().clone(),
                        },
                    );
                    let host_label = host_name_ble.clone();
                    let _ = ui_weak_ble.upgrade_in_event_loop(move |ui| {
                        ui.set_is_ble_connected(false);
                        ui.set_is_capturing(false);
                        if !ui.get_is_connected() {
                            if ui.get_is_ble_advertising() {
                                ui.set_status_kind(1);
                                ui.set_status_badge(SharedString::from("等待手机连接"));
                                ui.set_sidebar_status_title(SharedString::from("等待手机连接"));
                                ui.set_hero_headline(SharedString::from(format!(
                                    "在手机蓝牙点击「{host_label}」"
                                )));
                            } else {
                                ui.set_status_kind(0);
                                ui.set_status_badge(SharedString::from("服务就绪"));
                                ui.set_sidebar_status_title(SharedString::from("本机服务就绪"));
                            }
                            ui.set_remote_peer_name(SharedString::from("待连接对端"));
                            ui.set_target_device_name(SharedString::from("未连接设备"));
                        }
                        ui.set_log_text(SharedString::from(log_text));
                        ui.set_log_count(log_count);
                    });
                }
            }
            BleHidEvent::Error(err) => {
                let (log_text, log_count) = logs_ble.push(format!("蓝牙外设提示：{err}"));
                let err_ui = err.clone();
                let _ = ui_weak_ble.upgrade_in_event_loop(move |ui| {
                    ui.set_is_ble_advertising(false);
                    ui.set_is_ble_connected(false);
                    ui.set_is_capturing(false);
                    if !ui.get_is_connected() {
                        ui.set_status_kind(3);
                        ui.set_status_badge(SharedString::from("蓝牙受限"));
                        ui.set_hero_subtitle(SharedString::from(err_ui));
                    }
                    ui.set_log_text(SharedString::from(log_text));
                    ui.set_log_count(log_count);
                });
            }
            BleHidEvent::StatusLog(msg) => {
                push_log(&ui_weak_ble, &logs_ble, msg);
            }
        });

        let arc = Arc::new(Mutex::new(BleHidPeripheralHandle::spawn(on_ble_event)));
        *ble_self_holder.lock().unwrap() = Some(arc.clone());
        arc
    };

    // Start built-in Windows Wire v1 Peer Server (accepts Win ↔ Win & Win ↔ Mac)
    let peer_server: Arc<Mutex<Option<PeerServerHandle>>> = Arc::new(Mutex::new(None));
    let raw_pairing_code = Arc::new(Mutex::new(String::new()));
    {
        let ui_weak_srv = ui.as_weak();
        let logs_srv = logs.clone();
        let dev_state_srv = device_state.clone();
        let tray_tx_srv = tray_state_tx.clone();
        let displays_sum_srv = displays_summary.clone();
        let geo_srv = canvas_geo.clone();
        let raw_code_srv = raw_pairing_code.clone();

        let on_peer_event = Arc::new(move |ev: PeerServerEvent| match ev {
            PeerServerEvent::Listening {
                local_ip,
                port,
                pairing_code,
            } => {
                if let Ok(mut st) = dev_state_srv.lock() {
                    st.local_ip = local_ip.clone();
                    st.local_port = port;
                }
                if let Ok(mut c) = raw_code_srv.lock() {
                    *c = pairing_code.clone();
                }
                let ep = format!("{local_ip}:{port}");
                let formatted = format_pairing_code(&pairing_code);
                let (log_text, log_count) = logs_srv.push(format!(
                    "本机加密配对服务已就绪：{ep}（配对码 {formatted}）"
                ));
                let ep_ui = ep.clone();
                let port_ui = port.to_string();
                let _ = ui_weak_srv.upgrade_in_event_loop(move |ui| {
                    ui.set_local_endpoint(SharedString::from(ep_ui.clone()));
                    ui.set_local_port_text(SharedString::from(port_ui));
                    ui.set_local_pairing_code_formatted(SharedString::from(formatted));
                    if !ui.get_is_ble_advertising() && !ui.get_is_ble_connected() {
                        ui.set_hero_headline(SharedString::from(format!("本机已就绪 · {ep_ui}")));
                        ui.set_sidebar_status_title(SharedString::from("本机服务就绪"));
                    }
                    ui.set_log_text(SharedString::from(log_text));
                    ui.set_log_count(log_count);
                });
            }
            PeerServerEvent::PeerConnected {
                peer_name,
                peer_os,
                displays,
                handshake_mode,
                ..
            } => {
                let os_kind = os_kind_from_str(&peer_os);
                let os_label = os_display_label(&peer_os).to_string();

                let (size_label, updated_geo) = {
                    let mut geo = geo_srv.lock().unwrap();
                    geo.remote_os_kind = os_kind;
                    let label = if let Some(d) = primary_display(&displays) {
                        if d.width_mm > 80.0 && d.height_mm > 60.0 {
                            geo.remote_w_mm = d.width_mm;
                            geo.remote_h_mm = d.height_mm;
                            geo.remote_uses_live_edid = true;
                            format!("{:.0}×{:.0}mm", d.width_mm, d.height_mm)
                        } else {
                            format!("{}×{}", d.width, d.height)
                        }
                    } else {
                        preset_dims_mm(geo.remote_preset_index).2.to_string()
                    };
                    (label, geo.clone())
                };

                if let Ok(mut st) = dev_state_srv.lock() {
                    st.connected_peer = Some(ConnectedPeerSummary {
                        name: peer_name.clone(),
                        os: peer_os.clone(),
                        endpoint: "局域网接入".to_string(),
                        direction: "接入本机".to_string(),
                    });
                }

                let (log_text, log_count) = logs_srv.push(format!(
                    "对端设备已接入：{peer_name} ({os_label}) · 认证：{handshake_mode}"
                ));
                send_tray_state(
                    &tray_tx_srv,
                    TrayState {
                        status_text: format!("已连接 {peer_name}"),
                        peer_name: Some(peer_name.clone()),
                        is_connected: true,
                        displays_summary: displays_sum_srv.lock().unwrap().clone(),
                    },
                );

                let name_ui = peer_name.clone();
                let _ = ui_weak_srv.upgrade_in_event_loop(move |ui| {
                    ui.set_is_connecting(false);
                    ui.set_is_connected(true);
                    ui.set_status_kind(2);
                    ui.set_status_badge(SharedString::from("已连接"));
                    ui.set_sidebar_status_title(SharedString::from(format!("已连 · {name_ui}")));
                    ui.set_hero_headline(SharedString::from(format!("{name_ui} 已就绪")));
                    ui.set_hero_subtitle(SharedString::from(format!(
                        "已通过 {os_label} 局域网加密通道接入（{handshake_mode}），鼠标滑过绿线即可跨屏控制"
                    )));
                    ui.set_remote_peer_name(SharedString::from(name_ui.clone()));
                    ui.set_remote_size_label(SharedString::from(size_label));
                    ui.set_target_device_name(SharedString::from(name_ui));
                    ui.set_transfer_status_text(SharedString::from(
                        "加密通道活跃，等待接收对端文件或剪贴板",
                    ));
                    apply_canvas_geometry_to_ui(&ui, &updated_geo);
                    ui.set_log_text(SharedString::from(log_text));
                    ui.set_log_count(log_count);
                });
                sync_devices_to_ui(&ui_weak_srv, &dev_state_srv);
            }
            PeerServerEvent::PeerDisconnected { peer_name, reason } => {
                if let Ok(mut st) = dev_state_srv.lock() {
                    st.connected_peer = None;
                }
                let updated_geo = {
                    let mut geo = geo_srv.lock().unwrap();
                    geo.remote_uses_live_edid = false;
                    let (pw, ph, _) = preset_dims_mm(geo.remote_preset_index);
                    geo.remote_w_mm = pw;
                    geo.remote_h_mm = ph;
                    geo.clone()
                };
                let preset_label = preset_dims_mm(updated_geo.remote_preset_index).2;
                let ep_local = {
                    let st = dev_state_srv.lock().unwrap();
                    format!("{}:{}", st.local_ip, st.local_port)
                };

                let (log_text, log_count) =
                    logs_srv.push(format!("对端已断开：{peer_name}（{reason}）"));
                send_tray_state(
                    &tray_tx_srv,
                    TrayState {
                        status_text: "服务就绪".to_string(),
                        peer_name: None,
                        is_connected: false,
                        displays_summary: displays_sum_srv.lock().unwrap().clone(),
                    },
                );
                let _ = ui_weak_srv.upgrade_in_event_loop(move |ui| {
                    ui.set_is_connecting(false);
                    ui.set_is_connected(false);
                    ui.set_status_kind(0);
                    ui.set_status_badge(SharedString::from("服务就绪"));
                    ui.set_sidebar_status_title(SharedString::from("本机服务就绪"));
                    ui.set_hero_headline(SharedString::from(format!("本机已就绪 · {ep_local}")));
                    ui.set_hero_subtitle(SharedString::from(format!(
                        "已断开与 {peer_name} 的连接，本机服务继续待命"
                    )));
                    ui.set_remote_peer_name(SharedString::from("待连接对端"));
                    ui.set_remote_size_label(SharedString::from(preset_label));
                    ui.set_target_device_name(SharedString::from("未连接设备"));
                    ui.set_transfer_status_text(SharedString::from("等待对端发送文件或同步剪贴板"));
                    apply_canvas_geometry_to_ui(&ui, &updated_geo);
                    ui.set_log_text(SharedString::from(log_text));
                    ui.set_log_count(log_count);
                });
                sync_devices_to_ui(&ui_weak_srv, &dev_state_srv);
            }
            PeerServerEvent::StatusLog(msg) => {
                push_log(&ui_weak_srv, &logs_srv, msg);
            }
        });

        match start_peer_server(DEFAULT_LAN_PORT, download_dir.clone(), on_peer_event) {
            Ok(handle) => {
                let code = handle.pairing_code();
                if let Ok(mut c) = raw_pairing_code.lock() {
                    *c = code.clone();
                }
                let ep = format!("{}:{}", handle.local_ip(), handle.port());
                ui.set_local_endpoint(SharedString::from(ep.as_str()));
                ui.set_local_port_text(SharedString::from(handle.port().to_string()));
                ui.set_local_pairing_code_formatted(SharedString::from(format_pairing_code(&code)));
                ui.set_hero_headline(SharedString::from(format!("本机已就绪 · {ep}")));
                if let Ok(mut guard) = peer_server.lock() {
                    *guard = Some(handle);
                }
            }
            Err(err) => {
                let (text, count) = logs.push(format!(
                    "本机监听服务启动受限（仍可主动连接其他设备）：{err:#}"
                ));
                ui.set_local_endpoint(SharedString::from("仅主动连接模式"));
                ui.set_local_pairing_code_formatted(SharedString::from("--- ---"));
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            }
        }
    }

    // Toggle BLE HID 0x1812 Advertising (Start / Stop Phone Bluetooth Connection)
    {
        let ui_weak = ui.as_weak();
        let ble = ble_hid.clone();
        let logs = logs.clone();
        ui.on_toggle_ble_advertising_clicked(move || {
            let Some(ui) = ui_weak.upgrade() else { return };
            if ui.get_is_ble_advertising() {
                if let Ok(b) = ble.lock() {
                    b.stop_advertising();
                }
            } else {
                push_log(
                    &ui_weak,
                    &logs,
                    "正在启动 Windows 原生 WinRT BLE HID (0x1812) 复合键鼠外设服务…",
                );
                if let Ok(b) = ble.lock() {
                    b.start_advertising();
                }
            }
        });
    }

    // Toggle Active BLE Phone Capture ("开始控制手机" / "返回电脑")
    {
        let ui_weak = ui.as_weak();
        let ble = ble_hid.clone();
        let cap_slot = ble_capture_slot.clone();
        let ble_conn = ble_connected_flag.clone();
        let edge_en = edge_enabled_flag.clone();
        let phone_scroll_dir = phone_scroll_direction.clone();
        let geo_arc = canvas_geo.clone();
        let logs = logs.clone();

        ui.on_toggle_ble_capture_clicked(move || {
            let Some(ui) = ui_weak.upgrade() else { return };
            if !ui.get_is_ble_connected() {
                push_log(&ui_weak, &logs, "尚未有手机订阅 BLE HID 键鼠服务，请先在手机蓝牙连接本机");
                return;
            }

            let next_capturing = !ui.get_is_capturing();
            if next_capturing {
                let edge = edge_from_index(geo_arc.lock().unwrap().peer_edge_index);
                let sender = ble.lock().unwrap().sender();
                if let Err(err) = ensure_ble_capture_handle(
                    &cap_slot,
                    enumerate_displays(),
                    edge,
                    sender,
                    ble_conn.clone(),
                    edge_en.clone(),
                    phone_scroll_dir.clone(),
                    geo_arc.clone(),
                    ui_weak.clone(),
                    logs.clone(),
                ) {
                    push_log(&ui_weak, &logs, format!("启动 Win32 键鼠捕获失败：{err:#}"));
                    return;
                }
                if let Ok(g) = cap_slot.lock() {
                    if let Some(h) = g.as_ref() {
                        h.set_capturing(true);
                    }
                }
                ui.set_is_capturing(true);
                ui.set_status_badge(SharedString::from("正在控制手机"));
                ui.set_sidebar_status_title(SharedString::from("正在控制手机"));
                let (text, count) = logs.push(
                    "已开始控制蓝牙手机（支持 Ctrl+A/C/V 自动转 ⌘；按 Ctrl+Alt+Tab、回滑边缘或连按三次 Esc 返回）",
                );
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            } else {
                if let Ok(g) = cap_slot.lock() {
                    if let Some(h) = g.as_ref() {
                        h.set_capturing(false);
                    }
                }
                if let Ok(b) = ble.lock() {
                    b.release_all();
                }
                ui.set_is_capturing(false);
                ui.set_status_badge(SharedString::from("蓝牙手机已连"));
                ui.set_sidebar_status_title(SharedString::from("手机已连接"));
                let (text, count) = logs.push("已停止手机控制，键鼠返回 Windows 电脑");
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            }
        });
    }

    // Bridge Win32 tray commands back to Slint UI event loop
    {
        let ui_weak = ui.as_weak();
        let download_dir = download_dir.clone();
        let active_stop = active_outbound_stop.clone();
        let peer_server_tray = peer_server.clone();
        let ble_tray = ble_hid.clone();
        let cap_tray = ble_capture_slot.clone();
        let exit_tray = app_exiting.clone();
        thread::spawn(move || {
            while let Ok(cmd) = tray_cmd_rx.recv() {
                match cmd {
                    TrayCommand::ShowWindow | TrayCommand::ShowStatus => {
                        let _ = ui_weak.upgrade_in_event_loop(|ui| {
                            let _ = ui.show();
                        });
                    }
                    TrayCommand::TriggerReconnect => {
                        let _ = ui_weak.upgrade_in_event_loop(|ui| {
                            let _ = ui.show();
                            if !ui.get_is_connected() && !ui.get_is_connecting() {
                                ui.invoke_connect_clicked();
                            }
                        });
                    }
                    TrayCommand::OpenDownloads => {
                        let _ = std::fs::create_dir_all(&download_dir);
                        open_folder_in_explorer(&download_dir);
                    }
                    TrayCommand::Quit => {
                        exit_tray.store(true, Ordering::SeqCst);
                        if let Ok(mut g) = cap_tray.lock() {
                            if let Some(mut h) = g.take() {
                                h.stop();
                            }
                        }
                        if let Ok(mut b) = ble_tray.lock() {
                            b.shutdown();
                        }
                        if let Ok(guard) = active_stop.lock() {
                            if let Some(flag) = guard.as_ref() {
                                flag.store(true, Ordering::SeqCst);
                            }
                        }
                        if let Ok(mut srv) = peer_server_tray.lock() {
                            if let Some(mut handle) = srv.take() {
                                handle.stop();
                            }
                        }
                        let _ = slint::quit_event_loop();
                        break;
                    }
                }
            }
        });
    }

    // Phone vertical scroll direction preference (live atomic update + JSON persistence)
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let scroll_dir_atomic = phone_scroll_direction.clone();
        let prefs_arc = user_prefs.clone();
        ui.on_set_phone_scroll_follow_host(move |follow_host| {
            let direction = PhoneScrollDirection::from_follow_host(follow_host);
            scroll_dir_atomic.store(direction.to_u8(), Ordering::Relaxed);

            let save_result = {
                let mut prefs = prefs_arc.lock().unwrap_or_else(|e| e.into_inner());
                prefs.phone_scroll_direction = direction;
                prefs.save_default()
            };

            match save_result {
                Ok(()) => {
                    let msg = if follow_host {
                        "手机上下滑动方向已设为：与本机相同（默认同步 Windows 触控板/滚轮方向）"
                    } else {
                        "手机上下滑动方向已设为：与本机相反（已实时反转）"
                    };
                    push_log(&ui_weak, &logs, msg);
                }
                Err(err) => {
                    push_log(&ui_weak, &logs, format!("保存手机滑动方向设置失败：{err:#}"));
                }
            }
        });
    }

    // Window close behavior (smoke_ms already parsed above)
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        ui.on_launch_at_login_toggled(move |enabled| match set_launch_at_login(enabled) {
            Ok(()) => {
                let msg = if enabled {
                    "已开启开机自动启动（登录 Windows 后将静默驻留系统托盘）"
                } else {
                    "已关闭开机自动启动"
                };
                push_log(&ui_weak, &logs, msg);
            }
            Err(err) => {
                push_log(&ui_weak, &logs, format!("更新开机启动项失败：{err:#}"));
                let actual = is_launch_at_login_enabled();
                if let Some(ui) = ui_weak.upgrade() {
                    ui.set_launch_at_login(actual);
                }
            }
        });
    }

    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let exit_flag = app_exiting.clone();
        ui.window().on_close_requested(move || {
            if smoke_ms.is_some() {
                return CloseRequestResponse::HideWindow;
            }
            if let Some(ui) = ui_weak.upgrade() {
                if ui.get_minimize_on_close() {
                    push_log(
                        &ui_weak,
                        &logs,
                        "主窗口已隐藏到右下角系统托盘（右键托盘图标可重新打开或退出）",
                    );
                    return CloseRequestResponse::HideWindow;
                }
            }
            exit_flag.store(true, Ordering::SeqCst);
            let _ = slint::quit_event_loop();
            CloseRequestResponse::HideWindow
        });
    }

    // Minimize-to-tray button
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        ui.on_minimize_to_tray_clicked(move || {
            if let Some(ui) = ui_weak.upgrade() {
                let _ = ui.hide();
                let (text, count) = logs.push("已最小化到右下角系统托盘后台运行");
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            }
        });
    }

    // Open downloads folder
    {
        let download_dir = download_dir.clone();
        ui.on_open_downloads_clicked(move || {
            let _ = std::fs::create_dir_all(&download_dir);
            open_folder_in_explorer(&download_dir);
        });
    }

    // Check local clipboard status
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        ui.on_check_clipboard_clicked(move || {
            let cb = ClipboardManager::new();
            let summary = match cb.read_current() {
                Ok(Some(ClipboardContent::Text(s))) => {
                    format!("本机剪贴板就绪：UTF-8 文本（{} 字节），连接对端后自动同步", s.len())
                }
                Ok(Some(ClipboardContent::Png(bytes))) => {
                    format!(
                        "本机剪贴板就绪：PNG 截图（{:.1} KB），连接对端后自动同步",
                        bytes.len() as f64 / 1024.0
                    )
                }
                Ok(None) => "本机剪贴板当前为空或暂不含文本/图片".to_string(),
                Err(err) => format!("读取本机剪贴板受限：{err:#}"),
            };
            let (text, count) = logs.push(&summary);
            if let Some(ui) = ui_weak.upgrade() {
                ui.set_transfer_status_text(SharedString::from(summary));
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            }
        });
    }

    // Copy pairing info with 1.4s emerald checkmark feedback
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let raw_code = raw_pairing_code.clone();
        ui.on_copy_code_clicked(move || {
            let Some(ui) = ui_weak.upgrade() else { return };
            let ep = ui.get_local_endpoint().to_string();
            let code = raw_code.lock().map(|g| g.clone()).unwrap_or_default();
            let clip_text = format!("btScreen 地址: {ep}  配对码: {code}");
            let cb = ClipboardManager::new();
            match cb.write_content(&ClipboardContent::Text(clip_text)) {
                Ok(()) => {
                    ui.set_did_copy_code(true);
                    let (text, count) = logs.push(format!("已复制本机配对信息：{ep} / 配对码 {code}"));
                    ui.set_log_text(SharedString::from(text));
                    ui.set_log_count(count);

                    let ui_reset = ui_weak.clone();
                    thread::spawn(move || {
                        thread::sleep(Duration::from_millis(1400));
                        let _ = ui_reset.upgrade_in_event_loop(|ui| {
                            ui.set_did_copy_code(false);
                        });
                    });
                }
                Err(err) => {
                    push_log(&ui_weak, &logs, format!("复制配对码失败：{err:#}"));
                }
            }
        });
    }

    // Regenerate 6-digit pairing code
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let peer_server = peer_server.clone();
        let raw_code = raw_pairing_code.clone();
        ui.on_refresh_code_clicked(move || {
            let new_code = peer_server
                .lock()
                .ok()
                .and_then(|g| g.as_ref().map(|h| h.regenerate_pairing_code()));
            if let (Some(ui), Some(code)) = (ui_weak.upgrade(), new_code) {
                if let Ok(mut c) = raw_code.lock() {
                    *c = code.clone();
                }
                let formatted = format_pairing_code(&code);
                ui.set_local_pairing_code_formatted(SharedString::from(formatted.as_str()));
                let (text, count) =
                    logs.push(format!("已刷新 6 位配对码：{formatted}（已重置防爆破计数）"));
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            }
        });
    }

    // Copy & Clear Logs
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        ui.on_copy_logs_clicked(move || {
            let (snapshot, _) = logs.snapshot();
            let cb = ClipboardManager::new();
            if cb.write_content(&ClipboardContent::Text(snapshot)).is_ok() {
                if let Some(ui) = ui_weak.upgrade() {
                    ui.set_did_copy_log(true);
                }
                let ui_reset = ui_weak.clone();
                thread::spawn(move || {
                    thread::sleep(Duration::from_millis(1400));
                    let _ = ui_reset.upgrade_in_event_loop(|ui| {
                        ui.set_did_copy_log(false);
                    });
                });
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        ui.on_clear_logs_clicked(move || {
            logs.clear();
            if let Some(ui) = ui_weak.upgrade() {
                ui.set_log_text(SharedString::from(""));
                ui.set_log_count(0);
            }
        });
    }

    // Interactive Canvas Controls: Edge snap, OS toggle (iOS/Win/Mac), Size preset, Toggle switch, and Drag!
    {
        let ui_weak = ui.as_weak();
        let geo_arc = canvas_geo.clone();
        let cap_slot = ble_capture_slot.clone();
        ui.on_edge_changed(move |edge_idx| {
            let snapshot = {
                let mut geo = geo_arc.lock().unwrap();
                geo.peer_edge_index = edge_idx.clamp(0, 3);
                geo.peer_offset_ratio = 0.5;
                geo.clone()
            };
            if let Ok(g) = cap_slot.lock() {
                if let Some(h) = g.as_ref() {
                    h.update_displays(enumerate_displays(), vec![edge_from_index(snapshot.peer_edge_index)]);
                }
            }
            if let Some(ui) = ui_weak.upgrade() {
                apply_canvas_geometry_to_ui(&ui, &snapshot);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let geo_arc = canvas_geo.clone();
        ui.on_remote_os_changed(move |os_idx| {
            let clamped = os_idx.clamp(0, 2);
            let (preset_idx, label, snapshot) = {
                let mut geo = geo_arc.lock().unwrap();
                geo.remote_os_kind = clamped;
                let next_preset = if clamped == 2 {
                    if geo.remote_preset_index == 5 { 5 } else { 4 }
                } else if geo.remote_preset_index >= 4 {
                    1
                } else {
                    geo.remote_preset_index
                };
                geo.remote_preset_index = next_preset;
                let (pw, ph, lbl) = preset_dims_mm(next_preset);
                geo.remote_w_mm = pw;
                geo.remote_h_mm = ph;
                (next_preset, lbl, geo.clone())
            };
            if let Some(ui) = ui_weak.upgrade() {
                ui.set_remote_preset_index(preset_idx);
                ui.set_remote_size_label(SharedString::from(label));
                apply_canvas_geometry_to_ui(&ui, &snapshot);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let geo_arc = canvas_geo.clone();
        ui.on_remote_preset_changed(move |preset_idx| {
            let (pw, ph, label) = preset_dims_mm(preset_idx);
            let snapshot = {
                let mut geo = geo_arc.lock().unwrap();
                geo.remote_preset_index = preset_idx.clamp(0, 5);
                geo.remote_uses_live_edid = false;
                geo.remote_w_mm = pw;
                geo.remote_h_mm = ph;
                geo.clone()
            };
            if let Some(ui) = ui_weak.upgrade() {
                ui.set_remote_size_label(SharedString::from(label));
                apply_canvas_geometry_to_ui(&ui, &snapshot);
            }
        });
    }
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let edge_en = edge_enabled_flag.clone();
        ui.on_edge_transition_toggled(move |enabled| {
            edge_en.store(enabled, Ordering::SeqCst);
            push_log(
                &ui_weak,
                &logs,
                if enabled {
                    "已开启「滑过边缘自动进入对端」"
                } else {
                    "已关闭「滑过边缘自动进入对端」（可通过按钮手动切换控制）"
                },
            );
        });
    }
    {
        let ui_weak = ui.as_weak();
        let geo_arc = canvas_geo.clone();
        let cap_slot = ble_capture_slot.clone();
        ui.on_canvas_drag_to(move |mx, my, cw, ch| {
            if cw <= 10.0 || ch <= 10.0 {
                return;
            }
            let cx = cw * 0.5;
            let cy = ch * 0.5;
            let dx = mx - cx;
            let dy = my - cy;

            let norm_x = dx / (cw * 0.28).max(40.0);
            let norm_y = dy / (ch * 0.36).max(30.0);
            let next_edge = if norm_x.abs() >= norm_y.abs() {
                if dx < 0.0 { 0 } else { 1 }
            } else if dy < 0.0 {
                2
            } else {
                3
            };

            let next_ratio = match next_edge {
                0 | 1 => ((my - ch * 0.16) / (ch * 0.68).max(20.0)).clamp(0.0, 1.0),
                _ => ((mx - cw * 0.25) / (cw * 0.50).max(20.0)).clamp(0.0, 1.0),
            };

            let (edge_changed, snapshot) = {
                let mut geo = geo_arc.lock().unwrap();
                let changed = geo.peer_edge_index != next_edge;
                geo.peer_edge_index = next_edge;
                geo.peer_offset_ratio = next_ratio;
                (changed, geo.clone())
            };
            if edge_changed {
                if let Ok(g) = cap_slot.lock() {
                    if let Some(h) = g.as_ref() {
                        h.update_displays(
                            enumerate_displays(),
                            vec![edge_from_index(snapshot.peer_edge_index)],
                        );
                    }
                }
            }
            if let Some(ui) = ui_weak.upgrade() {
                apply_canvas_geometry_to_ui(&ui, &snapshot);
            }
        });
    }

    // Refresh local displays & EDID
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let displays_summary = displays_summary.clone();
        let geo_arc = canvas_geo.clone();
        ui.on_refresh_displays_clicked(move || {
            let refreshed = enumerate_displays();
            let summary = format_displays_summary(&refreshed);
            if let Ok(mut guard) = displays_summary.lock() {
                *guard = summary.clone();
            }
            if let Some(ui) = ui_weak.upgrade() {
                let mut geo = geo_arc.lock().unwrap();
                apply_local_displays_to_ui(&ui, &refreshed, &mut geo);
                let (text, count) =
                    logs.push(format!("已刷新本机显示器（{} 台）：{summary}", refreshed.len()));
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
            }
        });
    }

    // Device filter tab changed
    {
        let ui_weak = ui.as_weak();
        let device_state = device_state.clone();
        ui.on_filter_changed(move |idx| {
            if let Ok(mut st) = device_state.lock() {
                st.filter_index = idx;
            }
            sync_devices_to_ui(&ui_weak, &device_state);
        });
    }

    // Selecting a row in Unified Device List (now activates real BLE HID 0x1812 for Bluetooth phones!)
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let device_state = device_state.clone();
        let ble = ble_hid.clone();
        let host_label = local_hostname.clone();
        ui.on_select_device(move |kind, name, endpoint, has_ltk| {
            let Some(ui) = ui_weak.upgrade() else { return };
            match kind {
                0 => {
                    let msg = format!("当前已与 {name}（{endpoint}）保持加密跨屏连接");
                    ui.set_hero_subtitle(SharedString::from(&msg));
                    let (text, count) = logs.push(&msg);
                    ui.set_log_text(SharedString::from(text));
                    ui.set_log_count(count);
                }
                1 | 2 => {
                    ui.set_host_input(endpoint.clone());
                    if has_ltk {
                        ui.set_pairing_code_input(SharedString::from(""));
                    }
                    let hint = if has_ltk {
                        format!("已选中 {name}（已存 LTK 密钥，直接点击「连接设备」免码重连）")
                    } else {
                        format!("已选中 {name}（{endpoint}），请填写对方 6 位配对码后点击「连接设备」")
                    };
                    ui.set_hero_subtitle(SharedString::from(&hint));
                    let (text, count) = logs.push(&hint);
                    ui.set_log_text(SharedString::from(text));
                    ui.set_log_count(count);
                }
                3 => {
                    let bt_cat = device_state
                        .lock()
                        .ok()
                        .and_then(|st| {
                            st.bt_devices
                                .iter()
                                .find(|b| b.address == endpoint.as_str())
                                .map(|b| b.category)
                        })
                        .unwrap_or(BluetoothDeviceCategory::Other);
                    match bt_cat {
                        BluetoothDeviceCategory::Phone => {
                            if ui.get_is_ble_connected() {
                                ui.invoke_toggle_ble_capture_clicked();
                            } else {
                                if !ui.get_is_ble_advertising() {
                                    if let Ok(b) = ble.lock() {
                                        b.start_advertising();
                                    }
                                }
                                let msg = format!(
                                    "正在为手机 {name} [{endpoint}] 广播 BLE HID (0x1812) 键鼠服务：请在手机「设置 › 蓝牙」先点 ⓘ 忽略旧配对「{host_label}」，再重新点击「{host_label}」连接"
                                );
                                ui.set_hero_subtitle(SharedString::from(&msg));
                                let (text, count) = logs.push(&msg);
                                ui.set_log_text(SharedString::from(text));
                                ui.set_log_count(count);
                            }
                        }
                        BluetoothDeviceCategory::Computer => {
                            let msg = format!(
                                "蓝牙电脑 {name} [{endpoint}]：电脑间建议在对方打开 btScreen 走局域网 Wire v1 加密通道（1–2ms 且支持文件互传）"
                            );
                            ui.set_hero_subtitle(SharedString::from(&msg));
                            let (text, count) = logs.push(&msg);
                            ui.set_log_text(SharedString::from(text));
                            ui.set_log_count(count);
                        }
                        _ => {
                            let msg = format!(
                                "系统蓝牙设备 {name} [{endpoint}]（{}）",
                                bt_cat.label_zh()
                            );
                            ui.set_hero_subtitle(SharedString::from(&msg));
                            let (text, count) = logs.push(&msg);
                            ui.set_log_text(SharedString::from(text));
                            ui.set_log_count(count);
                        }
                    }
                }
                _ => {}
            }
        });
    }

    // Unified LAN + Bluetooth Scan
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        let device_state = device_state.clone();
        ui.on_scan_clicked(move || {
            if let Some(ui) = ui_weak.upgrade() {
                if ui.get_is_scanning() {
                    return;
                }
                ui.set_is_scanning(true);
            }
            push_log(&ui_weak, &logs, "正在扫描局域网 _btscreen._tcp 设备并刷新 Windows 蓝牙…");

            let ui_weak_bg = ui_weak.clone();
            let logs_bg = logs.clone();
            let dev_state_bg = device_state.clone();
            thread::spawn(move || {
                let bt_devices = enumerate_bluetooth_devices();
                let discovered = discover_hosts(Duration::from_millis(1400));

                let (lan_other_count, bt_count, first_lan_ep) = {
                    let mut st = dev_state_bg.lock().expect("device state lock poisoned");
                    st.bt_devices = bt_devices;
                    st.lan_discovered = discovered;

                    let saved = PairedHostStore::load_default()
                        .unwrap_or_else(|_| PairedHostStore::in_memory());
                    let lan_rows = build_device_rows(
                        &SharedDeviceState {
                            filter_index: 1,
                            local_ip: st.local_ip.clone(),
                            local_port: st.local_port,
                            local_hostname: st.local_hostname.clone(),
                            connected_peer: st.connected_peer.clone(),
                            lan_discovered: st.lan_discovered.clone(),
                            bt_devices: Vec::new(),
                        },
                        &saved,
                    );
                    let first_ep = lan_rows
                        .iter()
                        .find(|r| r.kind == 1 || r.kind == 2)
                        .map(|r| r.endpoint.clone());
                    let lan_count = lan_rows.iter().filter(|r| r.kind == 1).count();
                    (lan_count, st.bt_devices.len(), first_ep)
                };

                let msg = if lan_other_count > 0 {
                    format!("扫描完成：发现 {lan_other_count} 台局域网 btScreen 对端设备、{bt_count} 台系统蓝牙设备")
                } else {
                    format!("扫描完成：已读取 {bt_count} 台系统蓝牙设备；局域网暂未发现其他 btScreen，可输入对方 IP:58221")
                };
                let (log_text, log_count) = logs_bg.push(&msg);

                sync_devices_to_ui(&ui_weak_bg, &dev_state_bg);
                let _ = ui_weak_bg.upgrade_in_event_loop(move |ui| {
                    if ui.get_host_input().trim().is_empty() {
                        if let Some(ep) = first_lan_ep {
                            ui.set_host_input(SharedString::from(ep));
                        }
                    }
                    ui.set_is_scanning(false);
                    ui.set_log_text(SharedString::from(log_text));
                    ui.set_log_count(log_count);
                });
            });
        });
    }

    // Disconnect button
    {
        let ui_weak = ui.as_weak();
        let active_stop = active_outbound_stop.clone();
        let peer_server = peer_server.clone();
        let logs = logs.clone();
        ui.on_disconnect_clicked(move || {
            if let Ok(guard) = active_stop.lock() {
                if let Some(flag) = guard.as_ref() {
                    flag.store(true, Ordering::SeqCst);
                }
            }
            if let Ok(guard) = peer_server.lock() {
                if let Some(srv) = guard.as_ref() {
                    srv.disconnect_current_peer();
                }
            }
            push_log(&ui_weak, &logs, "正在断开当前局域网连接…");
        });
    }

    // Outbound Connect button (Win ↔ Win or Win ↔ Mac)
    {
        let ui_weak = ui.as_weak();
        let active_stop = active_outbound_stop.clone();
        let logs = logs.clone();
        let tray_state_tx = tray_state_tx.clone();
        let displays_summary = displays_summary.clone();
        let device_state = device_state.clone();
        let download_dir = download_dir.clone();

        ui.on_connect_clicked(move || {
            let Some(ui) = ui_weak.upgrade() else { return };
            if ui.get_is_connected() || ui.get_is_connecting() {
                return;
            }

            let raw_host = ui.get_host_input().to_string();
            let trimmed_host = raw_host.trim();
            if trimmed_host.is_empty() {
                ui.set_status_kind(3);
                ui.set_status_badge(SharedString::from("请填地址"));
                let msg = "请先在「主动连接对端」填入对方局域网地址（如 192.168.1.10:58221），或点击下方局域网设备";
                ui.set_hero_subtitle(SharedString::from(msg));
                let (text, count) = logs.push(msg);
                ui.set_log_text(SharedString::from(text));
                ui.set_log_count(count);
                return;
            }

            let (host, port) = match parse_host_port(trimmed_host) {
                Ok(parsed) => parsed,
                Err(err) => {
                    ui.set_status_kind(3);
                    ui.set_status_badge(SharedString::from("地址无效"));
                    let msg = format!("地址格式错误：{err}");
                    ui.set_hero_subtitle(SharedString::from(&msg));
                    let (text, count) = logs.push(&msg);
                    ui.set_log_text(SharedString::from(text));
                    ui.set_log_count(count);
                    return;
                }
            };

            let code_raw = ui.get_pairing_code_input().trim().replace(' ', "");
            let pairing_code = if code_raw.is_empty() {
                None
            } else {
                Some(code_raw)
            };
            let peer_edge = edge_from_index(ui.get_peer_edge_index());
            let enable_capture = ui.get_enable_edge_transition();

            ui.set_is_connecting(true);
            ui.set_status_kind(1);
            ui.set_status_badge(SharedString::from("连接中"));
            ui.set_sidebar_status_title(SharedString::from("正在加密连接…"));
            ui.set_hero_headline(SharedString::from(format!("正在连接 {host}:{port}…")));
            ui.set_hero_subtitle(SharedString::from(format!(
                "正在执行 X25519 + ChaCha20 双向认证（停靠边缘：{}）",
                edge_label_zh(peer_edge)
            )));

            let stop_flag = Arc::new(AtomicBool::new(false));
            if let Ok(mut guard) = active_stop.lock() {
                *guard = Some(stop_flag.clone());
            }

            let ui_weak_bg = ui_weak.clone();
            let logs_bg = logs.clone();
            let tray_tx_bg = tray_state_tx.clone();
            let displays_sum = displays_summary.lock().unwrap().clone();
            let dev_state_bg = device_state.clone();
            let dl_dir = download_dir.clone();
            let active_stop_bg = active_stop.clone();

            thread::spawn(move || {
                send_tray_state(
                    &tray_tx_bg,
                    TrayState {
                        status_text: format!("正在连接 {host}:{port}…"),
                        peer_name: None,
                        is_connected: false,
                        displays_summary: displays_sum.clone(),
                    },
                );

                let mut store = PairedHostStore::load_default()
                    .unwrap_or_else(|_| PairedHostStore::in_memory());
                let mut injector = Win32InputInjector::new();
                let cfg = AgentConfig {
                    host: host.clone(),
                    port,
                    pairing_code,
                    mac_edge: peer_edge,
                    download_dir: dl_dir,
                    dry_run_input: false,
                    enable_capture,
                    ..AgentConfig::default()
                };

                let ui_status = ui_weak_bg.clone();
                let logs_status = logs_bg.clone();
                let tray_status = tray_tx_bg.clone();
                let dev_status = dev_state_bg.clone();
                let displays_status = displays_sum.clone();
                let endpoint_label = format!("{host}:{port}");
                let status_cb = move |msg: String| {
                    let is_live = msg.starts_with("Connected");
                    let peer_display_name = msg
                        .strip_prefix("Connected to ")
                        .map(|s| s.trim().to_string())
                        .unwrap_or_else(|| endpoint_label.clone());
                    let (log_text, log_count) = logs_status.push(&msg);

                    if is_live {
                        if let Ok(mut st) = dev_status.lock() {
                            st.connected_peer = Some(ConnectedPeerSummary {
                                name: peer_display_name.clone(),
                                os: "peer".to_string(),
                                endpoint: endpoint_label.clone(),
                                direction: "主动连接".to_string(),
                            });
                        }
                        send_tray_state(
                            &tray_status,
                            TrayState {
                                status_text: format!("已连接 {peer_display_name}"),
                                peer_name: Some(peer_display_name.clone()),
                                is_connected: true,
                                displays_summary: displays_status.clone(),
                            },
                        );
                        sync_devices_to_ui(&ui_status, &dev_status);
                    }

                    let name_ui = peer_display_name.clone();
                    let msg_clone = msg.clone();
                    let _ = ui_status.upgrade_in_event_loop(move |ui| {
                        ui.set_log_text(SharedString::from(log_text));
                        ui.set_log_count(log_count);
                        if is_live {
                            ui.set_is_connecting(false);
                            ui.set_is_connected(true);
                            ui.set_status_kind(2);
                            ui.set_status_badge(SharedString::from("已连接"));
                            ui.set_sidebar_status_title(SharedString::from(format!(
                                "已连 · {name_ui}"
                            )));
                            ui.set_hero_headline(SharedString::from(format!("{name_ui} 已就绪")));
                            ui.set_hero_subtitle(SharedString::from(
                                "鼠标滑过下方绿线进入对端，连按三次 Esc 可立即返回本机",
                            ));
                            ui.set_remote_peer_name(SharedString::from(name_ui.clone()));
                            ui.set_target_device_name(SharedString::from(name_ui));
                            ui.set_transfer_status_text(SharedString::from(
                                "加密通道活跃，等待接收对端文件或剪贴板",
                            ));
                        } else {
                            ui.set_hero_subtitle(SharedString::from(msg_clone));
                        }
                    });
                };

                let result = run_client_session(
                    &cfg,
                    &mut store,
                    &mut injector,
                    Some(stop_flag),
                    Some(&status_cb),
                );

                if let Ok(mut guard) = active_stop_bg.lock() {
                    *guard = None;
                }
                let ep_local = {
                    let mut st = dev_state_bg.lock().unwrap();
                    st.connected_peer = None;
                    format!("{}:{}", st.local_ip, st.local_port)
                };

                match result {
                    Ok(stats) => {
                        let peer_label = stats.peer_name.as_deref().unwrap_or(&host);
                        let summary = format!(
                            "已断开与 {peer_label} 的连接（键鼠 {} 包 · 文件 {} 个）",
                            stats.keyboard_reports
                                + stats.pointer_reports
                                + stats.pointer_high_res_reports,
                            stats.files_received.len()
                        );
                        let (log_text, log_count) = logs_bg.push(&summary);
                        send_tray_state(
                            &tray_tx_bg,
                            TrayState {
                                status_text: "服务就绪".to_string(),
                                peer_name: None,
                                is_connected: false,
                                displays_summary: displays_sum,
                            },
                        );
                        sync_devices_to_ui(&ui_weak_bg, &dev_state_bg);
                        let _ = ui_weak_bg.upgrade_in_event_loop(move |ui| {
                            ui.set_is_connecting(false);
                            ui.set_is_connected(false);
                            ui.set_status_kind(0);
                            ui.set_status_badge(SharedString::from("服务就绪"));
                            ui.set_sidebar_status_title(SharedString::from("本机服务就绪"));
                            ui.set_hero_headline(SharedString::from(format!("本机已就绪 · {ep_local}")));
                            ui.set_hero_subtitle(SharedString::from(summary));
                            ui.set_remote_peer_name(SharedString::from("待连接对端"));
                            ui.set_target_device_name(SharedString::from("未连接设备"));
                            ui.set_transfer_status_text(SharedString::from(
                                "等待对端发送文件或同步剪贴板",
                            ));
                            ui.set_log_text(SharedString::from(log_text));
                            ui.set_log_count(log_count);
                        });
                    }
                    Err(err) => {
                        let err_msg = format!("连接中断：{err:#}");
                        let (log_text, log_count) = logs_bg.push(&err_msg);
                        send_tray_state(
                            &tray_tx_bg,
                            TrayState {
                                status_text: "连接异常".to_string(),
                                peer_name: None,
                                is_connected: false,
                                displays_summary: displays_sum,
                            },
                        );
                        sync_devices_to_ui(&ui_weak_bg, &dev_state_bg);
                        let _ = ui_weak_bg.upgrade_in_event_loop(move |ui| {
                            ui.set_is_connecting(false);
                            ui.set_is_connected(false);
                            ui.set_status_kind(3);
                            ui.set_status_badge(SharedString::from("连接失败"));
                            ui.set_sidebar_status_title(SharedString::from("连接失败"));
                            ui.set_hero_headline(SharedString::from("局域网连接遇到问题"));
                            ui.set_hero_subtitle(SharedString::from(err_msg));
                            ui.set_remote_peer_name(SharedString::from("待连接对端"));
                            ui.set_target_device_name(SharedString::from("未连接设备"));
                            ui.set_log_text(SharedString::from(log_text));
                            ui.set_log_count(log_count);
                        });
                    }
                }
            });
        });
    }

    // One-Click Local Loopback Self-Test
    {
        let ui_weak = ui.as_weak();
        let logs = logs.clone();
        ui.on_run_self_test_clicked(move || {
            if let Some(ui) = ui_weak.upgrade() {
                if ui.get_is_self_testing() {
                    return;
                }
                ui.set_is_self_testing(true);
                ui.set_self_test_badge(SharedString::from("自检中…"));
            }
            push_log(
                &ui_weak,
                &logs,
                "开始本地回环全链路自检（6位配对握手 → LTK免码重连 → HID注入 → 剪贴板 → 文件SHA-256）…",
            );

            let ui_weak_bg = ui_weak.clone();
            let logs_bg = logs.clone();
            thread::spawn(move || match run_embedded_self_test() {
                Ok(summary) => {
                    let (log_text, log_count) =
                        logs_bg.push(format!("本地回环自检全部通过：{summary}"));
                    let _ = ui_weak_bg.upgrade_in_event_loop(move |ui| {
                        ui.set_is_self_testing(false);
                        ui.set_self_test_badge(SharedString::from("自检通过 ✓"));
                        ui.set_transfer_status_text(SharedString::from(summary));
                        ui.set_log_text(SharedString::from(log_text));
                        ui.set_log_count(log_count);
                    });
                }
                Err(err) => {
                    let msg = format!("本地回环自检失败：{err:#}");
                    let (log_text, log_count) = logs_bg.push(&msg);
                    let _ = ui_weak_bg.upgrade_in_event_loop(move |ui| {
                        ui.set_is_self_testing(false);
                        ui.set_self_test_badge(SharedString::from("自检失败"));
                        ui.set_transfer_status_text(SharedString::from(msg));
                        ui.set_log_text(SharedString::from(log_text));
                        ui.set_log_count(log_count);
                    });
                }
            });
        });
    }

    // Automatic background LAN + Bluetooth discovery shortly after launch
    {
        let ui_weak = ui.as_weak();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(250));
            let _ = ui_weak.upgrade_in_event_loop(|ui| {
                ui.invoke_scan_clicked();
            });
        });
    }

    // Optional automated GUI smoke-test timer (driven by BTSCREEN_GUI_SMOKE_MS env var)
    if let Some(ms) = smoke_ms {
        let ui_weak = ui.as_weak();
        let exit_smoke = app_exiting.clone();
        thread::spawn(move || {
            thread::sleep(Duration::from_millis(ms.max(400)));
            exit_smoke.store(true, Ordering::SeqCst);
            let _ = ui_weak.upgrade_in_event_loop(|ui| {
                let _ = ui.hide();
                let _ = slint::quit_event_loop();
            });
        });
    }

    if !start_minimized {
        ui.show().context("failed to display Slint MainWindow")?;
    } else {
        push_log(
            &ui.as_weak(),
            &logs,
            "已随 Windows 开机静默启动并驻留右下角系统托盘（点击托盘图标可打开主界面）",
        );
    }

    slint::run_event_loop_until_quit().context("Slint GUI event loop exited with error")?;

    // Clean shutdown of capture hooks, BLE HID peripheral, outbound session, and LAN peer server
    app_exiting.store(true, Ordering::SeqCst);
    if let Ok(mut g) = ble_capture_slot.lock() {
        if let Some(mut h) = g.take() {
            h.stop();
        }
    }
    if let Ok(mut b) = ble_hid.lock() {
        b.shutdown();
    }
    if let Ok(guard) = active_outbound_stop.lock() {
        if let Some(flag) = guard.as_ref() {
            flag.store(true, Ordering::SeqCst);
        }
    }
    if let Ok(mut guard) = peer_server.lock() {
        if let Some(mut handle) = guard.take() {
            handle.stop();
        }
    }
    Ok(())
}
