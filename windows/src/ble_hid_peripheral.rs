#![deny(unused_must_use)]

//! Native Windows 10/11 BLE HID-over-GATT (`0x1812` HOGP) Peripheral Transport.
//!
//! Uses official WinRT `Windows.Devices.Bluetooth.GenericAttributeProfile.GattServiceProvider`
//! to advertise this Windows PC as a composite BLE Keyboard + 5-Button Mouse + Consumer Control
//! peripheral so an iPhone, iPad, Android phone, or second computer can connect directly over
//! Bluetooth with zero companion app installed on the phone.
//!
//! Reuses the exact iOS 15–27 battle-tested composite HID Report Descriptor from
//! `macos/Sources/BTScreenCore/HIDDescriptor.swift` (Mouse Report ID `0x02` declared first so
//! iOS AssistiveTouch detects a true pointing device alongside keyboard & media keys).

use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use crate::protocol::{
    KeyboardReport, HID_MOD_LEFT_ALT, HID_MOD_LEFT_CTRL, HID_MOD_LEFT_GUI, HID_MOD_LEFT_SHIFT,
    HID_MOD_RIGHT_ALT, HID_MOD_RIGHT_CTRL, HID_MOD_RIGHT_GUI, HID_MOD_RIGHT_SHIFT,
};

/// Exact composite USB / BLE HID 1.1 Report Descriptor matching macOS `HIDDescriptor.compositeBytes`:
/// - Report ID `0x02`: 5-button Relative Mouse + Vertical Wheel + Horizontal AC Pan (5 bytes)
/// - Report ID `0x01`: 6KRO Keyboard (8 bytes input + 1 byte LED output)
/// - Report ID `0x03`: Consumer Control (2 bytes 16-bit bitmask)
pub const COMPOSITE_HID_DESCRIPTOR: &[u8] = &[
    // Report ID 0x02: Generic Desktop Mouse (placed first for iOS AssistiveTouch pointer detection)
    0x05, 0x01, // Usage Page (Generic Desktop)
    0x09, 0x02, // Usage (Mouse)
    0xA1, 0x01, // Collection (Application)
    0x85, 0x02, //   Report ID (2)
    0x09, 0x01, //   Usage (Pointer)
    0xA1, 0x00, //   Collection (Physical)
    0x05, 0x09, //     Usage Page (Button)
    0x19, 0x01, //     Usage Minimum (Button 1)
    0x29, 0x05, //     Usage Maximum (Button 5)
    0x15, 0x00, //     Logical Minimum (0)
    0x25, 0x01, //     Logical Maximum (1)
    0x75, 0x01, //     Report Size (1)
    0x95, 0x05, //     Report Count (5)
    0x81, 0x02, //     Input (Data, Var, Abs)
    0x95, 0x03, //     Report Count (3)
    0x81, 0x03, //     Input (Const, Var, Abs)
    0x05, 0x01, //     Usage Page (Generic Desktop)
    0x09, 0x30, //     Usage (X)
    0x09, 0x31, //     Usage (Y)
    0x09, 0x38, //     Usage (Wheel)
    0x15, 0x81, //     Logical Minimum (-127)
    0x25, 0x7F, //     Logical Maximum (127)
    0x75, 0x08, //     Report Size (8)
    0x95, 0x03, //     Report Count (3)
    0x81, 0x06, //     Input (Data, Var, Rel)
    0x05, 0x0C, //     Usage Page (Consumer)
    0x0A, 0x38, 0x02, // Usage (AC Pan / 0x0238)
    0x15, 0x81, //     Logical Minimum (-127)
    0x25, 0x7F, //     Logical Maximum (127)
    0x75, 0x08, //     Report Size (8)
    0x95, 0x01, //     Report Count (1)
    0x81, 0x06, //     Input (Data, Var, Rel)
    0xC0, //   End Collection (Physical)
    0xC0, // End Collection (Application)
    // Report ID 0x01: Generic Desktop Keyboard (6KRO + 5 LEDs)
    0x05, 0x01, // Usage Page (Generic Desktop)
    0x09, 0x06, // Usage (Keyboard)
    0xA1, 0x01, // Collection (Application)
    0x85, 0x01, //   Report ID (1)
    0x05, 0x07, //   Usage Page (Keyboard/Keypad)
    0x19, 0xE0, //   Usage Minimum (Left Control)
    0x29, 0xE7, //   Usage Maximum (Right GUI)
    0x15, 0x00, //   Logical Minimum (0)
    0x25, 0x01, //   Logical Maximum (1)
    0x75, 0x01, //   Report Size (1)
    0x95, 0x08, //   Report Count (8)
    0x81, 0x02, //   Input (Data, Var, Abs)
    0x95, 0x01, //   Report Count (1)
    0x75, 0x08, //   Report Size (8)
    0x81, 0x01, //   Input (Const)
    0x95, 0x05, //   Report Count (5)
    0x75, 0x01, //   Report Size (1)
    0x05, 0x08, //   Usage Page (LEDs)
    0x19, 0x01, //   Usage Minimum (Num Lock)
    0x29, 0x05, //   Usage Maximum (Kana)
    0x91, 0x02, //   Output (Data, Var, Abs)
    0x95, 0x01, //   Report Count (1)
    0x75, 0x03, //   Report Size (3)
    0x91, 0x03, //   Output (Const, Var, Abs)
    0x95, 0x06, //   Report Count (6)
    0x75, 0x08, //   Report Size (8)
    0x15, 0x00, //   Logical Minimum (0)
    0x26, 0xE7, 0x00, // Logical Maximum (231)
    0x05, 0x07, //   Usage Page (Keyboard/Keypad)
    0x19, 0x00, //   Usage Minimum (0)
    0x29, 0xE7, //   Usage Maximum (231)
    0x81, 0x00, //   Input (Data, Array, Abs)
    0xC0, // End Collection (Application)
    // Report ID 0x03: Consumer Control (16-bit Variable Bitmask for iOS)
    0x05, 0x0C, // Usage Page (Consumer)
    0x09, 0x01, // Usage (Consumer Control)
    0xA1, 0x01, // Collection (Application)
    0x85, 0x03, //   Report ID (3)
    0x15, 0x00, //   Logical Minimum (0)
    0x25, 0x01, //   Logical Maximum (1)
    0x75, 0x01, //   Report Size (1)
    0x95, 0x10, //   Report Count (16)
    0x0A, 0x23, 0x02, // Bit 0: AC Home
    0x0A, 0x40, 0x00, // Bit 1: Menu
    0x0A, 0x21, 0x02, // Bit 2: AC Search / Spotlight
    0x0A, 0x9D, 0x02, // Bit 3: Globe
    0x0A, 0xAE, 0x01, // Bit 4: AL Keyboard Layout
    0x0A, 0xB8, 0x00, // Bit 5: Eject
    0x0A, 0x65, 0x00, // Bit 6: Snapshot / Screenshot
    0x0A, 0xCD, 0x00, // Bit 7: Play/Pause
    0x0A, 0xB5, 0x00, // Bit 8: Scan Next
    0x0A, 0xB6, 0x00, // Bit 9: Scan Previous
    0x0A, 0xE9, 0x00, // Bit 10: Volume Up
    0x0A, 0xEA, 0x00, // Bit 11: Volume Down
    0x0A, 0xE2, 0x00, // Bit 12: Mute
    0x0A, 0x30, 0x00, // Bit 13: Power
    0x0A, 0x6F, 0x00, // Bit 14: Brightness Up
    0x0A, 0x70, 0x00, // Bit 15: Brightness Down
    0x81, 0x02, //   Input (Data, Var, Abs)
    0xC0, // End Collection (Application)
];

/// HID Information characteristic (`0x2A4A`) value: bcdHID 1.11, country 0, RemoteWake | NormallyConnectable.
pub const HID_INFO_BYTES: [u8; 4] = [0x11, 0x01, 0x00, 0x03];

/// Expands a standard 16-bit Bluetooth SIG UUID (e.g. `0x1812`) into its canonical 128-bit UUID.
pub const fn sig_uuid_u128(short: u16) -> u128 {
    ((short as u128) << 96) | 0x0000_0000_0000_1000_8000_0080_5F9B_34FB
}

/// Encodes a 5-byte composite HID mouse report (`[buttons, dx, dy, wheel_v, wheel_h]`).
pub fn encode_mouse_report(buttons: u8, dx: i16, dy: i16, wheel_v: i16, wheel_h: i16) -> [u8; 5] {
    [
        buttons & 0x1F,
        (dx.clamp(-127, 127) as i8) as u8,
        (dy.clamp(-127, 127) as i8) as u8,
        (wheel_v.clamp(-127, 127) as i8) as u8,
        (wheel_h.clamp(-127, 127) as i8) as u8,
    ]
}

/// Splits potentially large relative pointer deltas into sequential `-127..=127` 5-byte HID packets.
pub fn split_pointer_reports(
    buttons: u8,
    mut dx: i32,
    mut dy: i32,
    mut wheel_v: i32,
    mut wheel_h: i32,
) -> Vec<[u8; 5]> {
    let mut packets = Vec::new();
    loop {
        let sx = dx.clamp(-127, 127);
        let sy = dy.clamp(-127, 127);
        let sv = wheel_v.clamp(-127, 127);
        let sh = wheel_h.clamp(-127, 127);
        packets.push(encode_mouse_report(
            buttons,
            sx as i16,
            sy as i16,
            sv as i16,
            sh as i16,
        ));
        dx -= sx;
        dy -= sy;
        wheel_v -= sv;
        wheel_h -= sh;
        if dx == 0 && dy == 0 && wheel_v == 0 && wheel_h == 0 {
            break;
        }
    }
    packets
}

/// Events emitted by the WinRT BLE HID Peripheral service to update the desktop GUI.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BleHidEvent {
    AdapterStatus {
        available: bool,
        low_energy: bool,
        peripheral_role: bool,
    },
    AdvertisingChanged(bool),
    ClientStatus {
        connected_count: usize,
        has_mouse: bool,
        has_keyboard: bool,
        has_consumer: bool,
        device_name: Option<String>,
        appearance: Option<u16>,
    },
    Error(String),
    StatusLog(String),
}

#[derive(Debug, Clone)]
enum BleCommand {
    StartAdvertising,
    StopAdvertising,
    SendMouse {
        buttons: u8,
        dx: i16,
        dy: i16,
        wheel_v: i16,
        wheel_h: i16,
    },
    SendKeyboard(KeyboardReport),
    SendConsumer(u16),
    ReleaseAll,
    Shutdown,
}

/// Translates Windows keyboard shortcuts into native iOS / iPadOS `⌘ Command` shortcuts:
/// - `LeftCtrl` / `RightCtrl` -> `LeftGUI (⌘)` / `RightGUI (⌘)` consistently across press & release
///   so `Ctrl+A`, `Ctrl+C`, `Ctrl+V`, `Ctrl+X`, `Ctrl+Z`, `Ctrl+F`, `Ctrl+S`, `Ctrl+H`, `Ctrl+Space`
///   work reliably with iOS `UIKeyCommand`.
/// - `Ctrl+Y` (Windows Redo, without Shift/Alt) -> `⌘+Shift+Z` (iOS Redo).
pub fn translate_keyboard_for_ios(report: KeyboardReport) -> KeyboardReport {
    let has_ctrl = (report.modifiers & (HID_MOD_LEFT_CTRL | HID_MOD_RIGHT_CTRL)) != 0;
    if !has_ctrl {
        return report;
    }

    let mut mods = report.modifiers;
    if (mods & HID_MOD_LEFT_CTRL) != 0 {
        mods &= !HID_MOD_LEFT_CTRL;
        mods |= HID_MOD_LEFT_GUI;
    }
    if (mods & HID_MOD_RIGHT_CTRL) != 0 {
        mods &= !HID_MOD_RIGHT_CTRL;
        mods |= HID_MOD_RIGHT_GUI;
    }

    let mut keys = report.keys;
    let has_shift = (mods & (HID_MOD_LEFT_SHIFT | HID_MOD_RIGHT_SHIFT)) != 0;
    let has_alt = (mods & (HID_MOD_LEFT_ALT | HID_MOD_RIGHT_ALT)) != 0;
    // Ctrl+Y (HID 0x1C) -> Cmd+Shift+Z (HID 0x1D)
    if !has_shift && !has_alt && keys[0] == 0x1C && keys[1..].iter().all(|&k| k == 0) {
        mods |= HID_MOD_LEFT_SHIFT;
        keys[0] = 0x1D;
    }

    KeyboardReport {
        modifiers: mods,
        reserved: 0,
        keys,
    }
}

/// Lock-free cloneable sender safe to call directly from Win32 `WH_MOUSE_LL` / `WH_KEYBOARD_LL` hooks.
#[derive(Clone)]
pub struct BleHidSender {
    tx: Sender<BleCommand>,
}

impl BleHidSender {
    pub fn send_mouse(&self, buttons: u8, dx: i16, dy: i16, wheel_v: i16, wheel_h: i16) {
        let _ = self.tx.send(BleCommand::SendMouse {
            buttons,
            dx,
            dy,
            wheel_v,
            wheel_h,
        });
    }

    pub fn send_keyboard(&self, report: KeyboardReport) {
        let _ = self.tx.send(BleCommand::SendKeyboard(report));
    }

    pub fn send_consumer(&self, bitmask: u16) {
        let _ = self.tx.send(BleCommand::SendConsumer(bitmask));
    }

    pub fn release_all(&self) {
        let _ = self.tx.send(BleCommand::ReleaseAll);
    }
}

/// Thread-safe handle to the background Windows BLE HID (`0x1812`) peripheral worker.
pub struct BleHidPeripheralHandle {
    tx: Sender<BleCommand>,
    thread: Option<JoinHandle<()>>,
}

impl BleHidPeripheralHandle {
    /// Spawns the dedicated MTA WinRT BLE HID peripheral worker thread (idle until `start_advertising`).
    pub fn spawn(on_event: Arc<dyn Fn(BleHidEvent) + Send + Sync + 'static>) -> Self {
        let (tx, rx) = mpsc::channel::<BleCommand>();
        let thread = thread::spawn(move || {
            #[cfg(windows)]
            winrt_impl::run_worker(rx, on_event);

            #[cfg(not(windows))]
            {
                let _ = (rx, on_event);
            }
        });
        Self {
            tx,
            thread: Some(thread),
        }
    }

    /// Returns a lock-free sender suitable for real-time Win32 low-level input hook threads.
    pub fn sender(&self) -> BleHidSender {
        BleHidSender {
            tx: self.tx.clone(),
        }
    }

    pub fn start_advertising(&self) {
        let _ = self.tx.send(BleCommand::StartAdvertising);
    }

    pub fn stop_advertising(&self) {
        let _ = self.tx.send(BleCommand::StopAdvertising);
    }

    pub fn send_mouse(&self, buttons: u8, dx: i16, dy: i16, wheel_v: i16, wheel_h: i16) {
        let _ = self.tx.send(BleCommand::SendMouse {
            buttons,
            dx,
            dy,
            wheel_v,
            wheel_h,
        });
    }

    pub fn send_keyboard(&self, report: KeyboardReport) {
        let _ = self.tx.send(BleCommand::SendKeyboard(report));
    }

    pub fn send_consumer(&self, bitmask: u16) {
        let _ = self.tx.send(BleCommand::SendConsumer(bitmask));
    }

    pub fn release_all(&self) {
        let _ = self.tx.send(BleCommand::ReleaseAll);
    }

    pub fn shutdown(&mut self) {
        let _ = self.tx.send(BleCommand::Shutdown);
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for BleHidPeripheralHandle {
    fn drop(&mut self) {
        self.shutdown();
    }
}

#[cfg(windows)]
mod winrt_impl {
    use super::*;
    use std::sync::atomic::{AtomicU8, Ordering};
    use std::sync::Mutex;

    use windows::core::{GUID, IInspectable, Result as WinResult};
    use windows::Devices::Bluetooth::GenericAttributeProfile::{
        GattCharacteristicProperties, GattLocalCharacteristic, GattLocalCharacteristicParameters,
        GattLocalDescriptorParameters, GattProtectionLevel, GattReadRequestedEventArgs,
        GattServiceProvider, GattServiceProviderAdvertisingParameters, GattWriteRequestedEventArgs,
    };
    use windows::Devices::Bluetooth::{BluetoothAdapter, BluetoothError, BluetoothLEDevice};
    use windows::Foundation::TypedEventHandler;
    use windows::Storage::Streams::{DataReader, DataWriter, IBuffer};
    use windows::Win32::System::WinRT::{RoInitialize, RoUninitialize, RO_INIT_MULTITHREADED};

    fn sig_guid(short: u16) -> GUID {
        GUID::from_u128(sig_uuid_u128(short))
    }

    fn make_buffer(bytes: &[u8]) -> WinResult<IBuffer> {
        let writer = DataWriter::new()?;
        writer.WriteBytes(bytes)?;
        writer.DetachBuffer()
    }

    fn bt_error_name(err: BluetoothError) -> &'static str {
        match err {
            BluetoothError::Success => "Success",
            BluetoothError::RadioNotAvailable => "RadioNotAvailable（蓝牙开关未打开或不可用）",
            BluetoothError::ResourceInUse => "ResourceInUse（蓝牙资源被占用）",
            BluetoothError::DeviceNotConnected => "DeviceNotConnected",
            BluetoothError::OtherError => "OtherError",
            BluetoothError::DisabledByPolicy => {
                "DisabledByPolicy（被 Windows 系统策略拦截 0x1812 服务）"
            }
            BluetoothError::NotSupported => "NotSupported（网卡驱动不支持此 BLE 外设能力）",
            BluetoothError::DisabledByUser => "DisabledByUser（蓝牙权限被用户关闭）",
            BluetoothError::ConsentRequired => "ConsentRequired",
            BluetoothError::TransportNotSupported => "TransportNotSupported（不支持 BLE 传输）",
            _ => "UnknownBluetoothError",
        }
    }

    struct ActiveGattServer {
        hid_provider: GattServiceProvider,
        battery_provider: Option<GattServiceProvider>,
        mouse_input: GattLocalCharacteristic,
        boot_mouse_input: GattLocalCharacteristic,
        keyboard_input: GattLocalCharacteristic,
        boot_keyboard_input: GattLocalCharacteristic,
        consumer_input: GattLocalCharacteristic,
        protocol_mode: Arc<AtomicU8>,
        last_keyboard: Arc<Mutex<[u8; 8]>>,
        last_consumer: Arc<Mutex<[u8; 2]>>,
        last_keyboard_notify: Mutex<Option<Instant>>,
    }

    impl ActiveGattServer {
        fn stop(&self) {
            let _ = self.hid_provider.StopAdvertising();
            if let Some(ref bat) = self.battery_provider {
                let _ = bat.StopAdvertising();
            }
        }

        fn has_any_subscribers(&self) -> (usize, bool, bool, bool) {
            let m1 = self
                .mouse_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) as usize)
                .unwrap_or(0);
            let m2 = self
                .boot_mouse_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) as usize)
                .unwrap_or(0);
            let k1 = self
                .keyboard_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) as usize)
                .unwrap_or(0);
            let k2 = self
                .boot_keyboard_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) as usize)
                .unwrap_or(0);
            let c1 = self
                .consumer_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) as usize)
                .unwrap_or(0);
            let count = m1.max(m2).max(k1).max(k2).max(c1);
            (count, (m1 + m2) > 0, (k1 + k2) > 0, c1 > 0)
        }

        fn notify_mouse_packet(&self, pkt: &[u8; 5]) {
            if let Ok(buf) = make_buffer(pkt) {
                if self
                    .mouse_input
                    .SubscribedClients()
                    .map(|c| c.Size().unwrap_or(0) > 0)
                    .unwrap_or(false)
                {
                    if let Ok(op) = self.mouse_input.NotifyValueAsync(&buf) {
                        let _ = op.get();
                    }
                }
            }
            // Boot Mouse fallback (3-byte [buttons, dx, dy] or 4-byte [buttons, dx, dy, wheel])
            if self
                .boot_mouse_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) > 0)
                .unwrap_or(false)
            {
                if let Ok(buf) = make_buffer(&pkt[..4]) {
                    if let Ok(op) = self.boot_mouse_input.NotifyValueAsync(&buf) {
                        let _ = op.get();
                    }
                }
            }
        }

        fn notify_keyboard(&self, report: &KeyboardReport) {
            // Space consecutive BLE keyboard state transitions by >=20ms so iOS UIKeyCommand
            // (Cmd+A / Cmd+C / Cmd+V) never coalesces a keydown+keyup pair in one BLE interval.
            if let Ok(mut guard) = self.last_keyboard_notify.lock() {
                if let Some(prev) = *guard {
                    let min_gap = Duration::from_millis(20);
                    let elapsed = prev.elapsed();
                    if elapsed < min_gap {
                        thread::sleep(min_gap - elapsed);
                    }
                }
                *guard = Some(Instant::now());
            }

            let bytes = report.to_bytes();
            if let Ok(mut guard) = self.last_keyboard.lock() {
                *guard = bytes;
            }
            if let Ok(buf) = make_buffer(&bytes) {
                let use_boot = self.protocol_mode.load(Ordering::Relaxed) == 0;
                if !use_boot
                    && self
                        .keyboard_input
                        .SubscribedClients()
                        .map(|c| c.Size().unwrap_or(0) > 0)
                        .unwrap_or(false)
                {
                    if let Ok(op) = self.keyboard_input.NotifyValueAsync(&buf) {
                        let _ = op.get();
                    }
                } else if self
                    .boot_keyboard_input
                    .SubscribedClients()
                    .map(|c| c.Size().unwrap_or(0) > 0)
                    .unwrap_or(false)
                {
                    if let Ok(op) = self.boot_keyboard_input.NotifyValueAsync(&buf) {
                        let _ = op.get();
                    }
                }
            }
        }

        fn notify_consumer(&self, bitmask: u16) {
            let bytes = bitmask.to_le_bytes();
            if let Ok(mut guard) = self.last_consumer.lock() {
                *guard = bytes;
            }
            if self
                .consumer_input
                .SubscribedClients()
                .map(|c| c.Size().unwrap_or(0) > 0)
                .unwrap_or(false)
            {
                if let Ok(buf) = make_buffer(&bytes) {
                    if let Ok(op) = self.consumer_input.NotifyValueAsync(&buf) {
                        let _ = op.get();
                    }
                }
            }
        }
    }

    fn create_report_reference_descriptor(
        characteristic: &GattLocalCharacteristic,
        report_id: u8,
        report_type: u8,
    ) -> Result<(), String> {
        let params = GattLocalDescriptorParameters::new()
            .map_err(|e| format!("创建 0x2908 描述符参数失败: {e}"))?;
        params
            .SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
            .map_err(|e| format!("设置 0x2908 加密级别失败: {e}"))?;
        let val = make_buffer(&[report_id, report_type])
            .map_err(|e| format!("构造 0x2908 缓冲区失败: {e}"))?;
        params
            .SetStaticValue(&val)
            .map_err(|e| format!("设置 0x2908 静态值失败: {e}"))?;
        let res = characteristic
            .CreateDescriptorAsync(sig_guid(0x2908), &params)
            .map_err(|e| format!("CreateDescriptorAsync(0x2908) 调用失败: {e}"))?
            .get()
            .map_err(|e| format!("CreateDescriptorAsync(0x2908) 等待失败: {e}"))?;
        let err = res.Error().unwrap_or(BluetoothError::OtherError);
        if err != BluetoothError::Success {
            return Err(format!(
                "创建 Report Reference (0x2908 id={report_id}) 返回 {}",
                bt_error_name(err)
            ));
        }
        Ok(())
    }

    fn attach_static_read_handler(
        characteristic: &GattLocalCharacteristic,
        value_fn: Arc<dyn Fn() -> Vec<u8> + Send + Sync + 'static>,
    ) {
        let handler = TypedEventHandler::<GattLocalCharacteristic, GattReadRequestedEventArgs>::new(
            move |_, args| {
                if let Some(args) = args.as_ref() {
                    if let Ok(deferral) = args.GetDeferral() {
                        if let Ok(req_op) = args.GetRequestAsync() {
                            if let Ok(req) = req_op.get() {
                                let bytes = value_fn();
                                if let Ok(buf) = make_buffer(&bytes) {
                                    let _ = req.RespondWithValue(&buf);
                                }
                            }
                        }
                        let _ = deferral.Complete();
                    }
                }
                Ok(())
            },
        );
        let _ = characteristic.ReadRequested(&handler);
    }

    fn attach_write_ack_handler(
        characteristic: &GattLocalCharacteristic,
        on_write: Arc<dyn Fn(&[u8]) + Send + Sync + 'static>,
    ) {
        let handler =
            TypedEventHandler::<GattLocalCharacteristic, GattWriteRequestedEventArgs>::new(
                move |_, args| {
                    if let Some(args) = args.as_ref() {
                        if let Ok(deferral) = args.GetDeferral() {
                            if let Ok(req_op) = args.GetRequestAsync() {
                                if let Ok(req) = req_op.get() {
                                    if let Ok(val) = req.Value() {
                                        if let Ok(reader) = DataReader::FromBuffer(&val) {
                                            let len =
                                                reader.UnconsumedBufferLength().unwrap_or(0) as usize;
                                            let mut data = vec![0u8; len];
                                            if reader.ReadBytes(&mut data).is_ok() {
                                                on_write(&data);
                                            }
                                        }
                                    }
                                    let _ = req.Respond();
                                }
                            }
                            let _ = deferral.Complete();
                        }
                    }
                    Ok(())
                },
            );
        let _ = characteristic.WriteRequested(&handler);
    }

    fn probe_adapter_status() -> (bool, bool, bool) {
        let Ok(op) = BluetoothAdapter::GetDefaultAsync() else {
            return (false, false, false);
        };
        match op.get() {
            Ok(adapter) => {
                let is_le = adapter.IsLowEnergySupported().unwrap_or(false);
                let is_periph = adapter.IsPeripheralRoleSupported().unwrap_or(false);
                (true, is_le, is_periph)
            }
            Err(_) => (false, false, false),
        }
    }

    fn inspect_first_subscribed_client(
        chars: &[&GattLocalCharacteristic],
    ) -> (Option<String>, Option<u16>) {
        for ch in chars {
            let Ok(clients) = ch.SubscribedClients() else {
                continue;
            };
            if clients.Size().unwrap_or(0) == 0 {
                continue;
            }
            let Ok(client) = clients.GetAt(0) else {
                continue;
            };
            let Ok(session) = client.Session() else {
                continue;
            };
            let Ok(dev_id) = session.DeviceId() else {
                continue;
            };
            let Ok(id_str) = dev_id.Id() else {
                continue;
            };
            let Ok(op) = BluetoothLEDevice::FromIdAsync(&id_str) else {
                continue;
            };
            let Ok(le_dev) = op.get() else {
                continue;
            };
            let name = le_dev
                .Name()
                .ok()
                .map(|s| s.to_string().trim().to_string())
                .filter(|s| !s.is_empty());
            let appearance = le_dev
                .Appearance()
                .ok()
                .and_then(|a| a.RawValue().ok())
                .filter(|&v| v != 0);
            if name.is_some() || appearance.is_some() {
                return (name, appearance);
            }
        }
        (None, None)
    }

    fn start_gatt_server(
        on_event: &Arc<dyn Fn(BleHidEvent) + Send + Sync + 'static>,
    ) -> Result<ActiveGattServer, String> {
        let adapter_op = match BluetoothAdapter::GetDefaultAsync() {
            Ok(op) => op,
            Err(e) => {
                on_event(BleHidEvent::AdapterStatus {
                    available: false,
                    low_energy: false,
                    peripheral_role: false,
                });
                return Err(format!("查询 Windows 蓝牙适配器失败: {e}"));
            }
        };
        let adapter = match adapter_op.get() {
            Ok(a) => a,
            Err(_) => {
                on_event(BleHidEvent::AdapterStatus {
                    available: false,
                    low_energy: false,
                    peripheral_role: false,
                });
                return Err(
                    "未检测到可用蓝牙适配器，无法开启 BLE 手机直连（局域网 Win ↔ Win/Mac 模式仍可正常使用）"
                        .to_string(),
                );
            }
        };

        let is_le = adapter.IsLowEnergySupported().unwrap_or(false);
        let is_periph = adapter.IsPeripheralRoleSupported().unwrap_or(false);
        on_event(BleHidEvent::AdapterStatus {
            available: true,
            low_energy: is_le,
            peripheral_role: is_periph,
        });
        on_event(BleHidEvent::StatusLog(format!(
            "已检测本机蓝牙适配器：BLE 低功耗={} · 外设广播角色(Peripheral)={}",
            if is_le { "支持" } else { "不支持" },
            if is_periph { "支持" } else { "不支持" }
        )));

        if !is_le {
            return Err("当前蓝牙网卡不支持低功耗蓝牙 (BLE)".to_string());
        }
        if !is_periph {
            return Err(
                "当前蓝牙网卡硬件/驱动不支持 BLE 外设模式 (IsPeripheralRoleSupported=false)，无法向手机广播蓝牙键鼠；可更换/外接支持 BLE 外设的蓝牙 5.x 适配器（如 Intel AX200/AX210 或 TP-Link UB500）".to_string(),
            );
        }

        // Best-effort Battery Service (0x180F -> 0x2A19 = 100%)
        let battery_provider = (|| -> Option<GattServiceProvider> {
            let bat_res = GattServiceProvider::CreateAsync(sig_guid(0x180F))
                .ok()?
                .get()
                .ok()?;
            if bat_res.Error().ok()? != BluetoothError::Success {
                return None;
            }
            let prov = bat_res.ServiceProvider().ok()?;
            let svc = prov.Service().ok()?;
            let p = GattLocalCharacteristicParameters::new().ok()?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read | GattCharacteristicProperties::Notify,
            )
            .ok()?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .ok()?;
            let val = make_buffer(&[100u8]).ok()?;
            p.SetStaticValue(&val).ok()?;
            let _ = svc
                .CreateCharacteristicAsync(sig_guid(0x2A19), &p)
                .ok()?
                .get()
                .ok()?;
            let adv = GattServiceProviderAdvertisingParameters::new().ok()?;
            adv.SetIsDiscoverable(false).ok()?;
            adv.SetIsConnectable(true).ok()?;
            let _ = prov.StartAdvertisingWithParameters(&adv);
            Some(prov)
        })();

        // Primary HID Service (0x1812)
        let hid_res = GattServiceProvider::CreateAsync(sig_guid(0x1812))
            .map_err(|e| format!("调用 GattServiceProvider::CreateAsync(0x1812) 失败: {e}"))?
            .get()
            .map_err(|e| format!("等待 GattServiceProvider(0x1812) 创建失败: {e}"))?;
        let hid_err = hid_res.Error().unwrap_or(BluetoothError::OtherError);
        if hid_err != BluetoothError::Success {
            return Err(format!(
                "创建 BLE HID (0x1812) 服务失败：WinRT 返回 {}",
                bt_error_name(hid_err)
            ));
        }

        let hid_provider = hid_res
            .ServiceProvider()
            .map_err(|e| format!("获取 HID ServiceProvider 失败: {e}"))?;
        let hid_service = hid_provider
            .Service()
            .map_err(|e| format!("获取 HID GattLocalService 失败: {e}"))?;

        let protocol_mode = Arc::new(AtomicU8::new(0x01)); // 0x01 = Report Protocol
        let last_keyboard = Arc::new(Mutex::new([0u8; 8]));
        let last_consumer = Arc::new(Mutex::new([0u8; 2]));

        // 1. HID Control Point (0x2A4C)
        {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(GattCharacteristicProperties::WriteWithoutResponse)
                .map_err(|e| e.to_string())?;
            p.SetWriteProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4C), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            if let Ok(ch) = r.Characteristic() {
                attach_write_ack_handler(&ch, Arc::new(|_| {}));
            }
        }

        // 2. Protocol Mode (0x2A4E)
        {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read
                    | GattCharacteristicProperties::WriteWithoutResponse,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            p.SetWriteProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4E), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            if let Ok(ch) = r.Characteristic() {
                let pm_r = protocol_mode.clone();
                attach_static_read_handler(
                    &ch,
                    Arc::new(move || vec![pm_r.load(Ordering::Relaxed)]),
                );
                let pm_w = protocol_mode.clone();
                attach_write_ack_handler(
                    &ch,
                    Arc::new(move |bytes| {
                        if let Some(&mode) = bytes.first() {
                            pm_w.store(mode, Ordering::Relaxed);
                        }
                    }),
                );
            }
        }

        // 3. HID Information (0x2A4A)
        {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(GattCharacteristicProperties::Read)
                .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let buf = make_buffer(&HID_INFO_BYTES).map_err(|e| e.to_string())?;
            p.SetStaticValue(&buf).map_err(|e| e.to_string())?;
            let _ = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4A), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
        }

        // 4. Boot Mouse Input Report (0x2A33)
        let boot_mouse_input = {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read | GattCharacteristicProperties::Notify,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A33), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let ch = r
                .Characteristic()
                .map_err(|e| format!("创建 Boot Mouse (0x2A33) 失败: {e}"))?;
            attach_static_read_handler(&ch, Arc::new(|| vec![0u8; 4]));
            ch
        };

        // 5. Boot Keyboard Input Report (0x2A22)
        let boot_keyboard_input = {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read | GattCharacteristicProperties::Notify,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A22), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let ch = r
                .Characteristic()
                .map_err(|e| format!("创建 Boot Keyboard (0x2A22) 失败: {e}"))?;
            let lk = last_keyboard.clone();
            attach_static_read_handler(
                &ch,
                Arc::new(move || lk.lock().map(|g| g.to_vec()).unwrap_or_else(|_| vec![0; 8])),
            );
            ch
        };

        // 6. Boot Keyboard Output Report (0x2A32)
        {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read
                    | GattCharacteristicProperties::Write
                    | GattCharacteristicProperties::WriteWithoutResponse,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            p.SetWriteProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A32), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            if let Ok(ch) = r.Characteristic() {
                attach_static_read_handler(&ch, Arc::new(|| vec![0u8]));
                attach_write_ack_handler(&ch, Arc::new(|_| {}));
            }
        }

        // 7. Report Map (0x2A4B) — exact iOS-proven composite descriptor
        {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(GattCharacteristicProperties::Read)
                .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4B), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let ch = r
                .Characteristic()
                .map_err(|e| format!("创建 Report Map (0x2A4B) 失败: {e}"))?;
            let ev_rm = on_event.clone();
            attach_static_read_handler(
                &ch,
                Arc::new(move || {
                    ev_rm(BleHidEvent::StatusLog(
                        "手机已读取 BLE HID 描述表 (0x2A4B)，正在建立键鼠通道…".to_string(),
                    ));
                    COMPOSITE_HID_DESCRIPTOR.to_vec()
                }),
            );
        }

        // 8. Report Characteristics (0x2A4D) in same order as Report Map: Mouse (2), Keyboard In (1), Keyboard Out (1), Consumer (3)
        let mouse_input = {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read | GattCharacteristicProperties::Notify,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4D), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let ch = r
                .Characteristic()
                .map_err(|e| format!("创建 Mouse Report (0x2A4D) 失败: {e}"))?;
            create_report_reference_descriptor(&ch, 0x02, 0x01)?;
            attach_static_read_handler(&ch, Arc::new(|| vec![0u8; 5]));
            ch
        };

        let keyboard_input = {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read | GattCharacteristicProperties::Notify,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4D), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let ch = r
                .Characteristic()
                .map_err(|e| format!("创建 Keyboard Report (0x2A4D) 失败: {e}"))?;
            create_report_reference_descriptor(&ch, 0x01, 0x01)?;
            let lk = last_keyboard.clone();
            attach_static_read_handler(
                &ch,
                Arc::new(move || lk.lock().map(|g| g.to_vec()).unwrap_or_else(|_| vec![0; 8])),
            );
            ch
        };

        // Keyboard LED Output Report (id=1, type=2)
        {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read
                    | GattCharacteristicProperties::Write
                    | GattCharacteristicProperties::WriteWithoutResponse,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            p.SetWriteProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4D), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            if let Ok(ch) = r.Characteristic() {
                let _ = create_report_reference_descriptor(&ch, 0x01, 0x02);
                attach_static_read_handler(&ch, Arc::new(|| vec![0u8]));
                attach_write_ack_handler(&ch, Arc::new(|_| {}));
            }
        }

        let consumer_input = {
            let p = GattLocalCharacteristicParameters::new().map_err(|e| e.to_string())?;
            p.SetCharacteristicProperties(
                GattCharacteristicProperties::Read | GattCharacteristicProperties::Notify,
            )
            .map_err(|e| e.to_string())?;
            p.SetReadProtectionLevel(GattProtectionLevel::EncryptionRequired)
                .map_err(|e| e.to_string())?;
            let r = hid_service
                .CreateCharacteristicAsync(sig_guid(0x2A4D), &p)
                .map_err(|e| e.to_string())?
                .get()
                .map_err(|e| e.to_string())?;
            let ch = r
                .Characteristic()
                .map_err(|e| format!("创建 Consumer Report (0x2A4D) 失败: {e}"))?;
            create_report_reference_descriptor(&ch, 0x03, 0x01)?;
            let lc = last_consumer.clone();
            attach_static_read_handler(
                &ch,
                Arc::new(move || lc.lock().map(|g| g.to_vec()).unwrap_or_else(|_| vec![0; 2])),
            );
            ch
        };

        // Subscribe status handlers across all input report channels
        let notify_sub_change = {
            let m_c = mouse_input.clone();
            let bm_c = boot_mouse_input.clone();
            let k_c = keyboard_input.clone();
            let bk_c = boot_keyboard_input.clone();
            let c_c = consumer_input.clone();
            let ev = on_event.clone();
            Arc::new(move || {
                let m1 = m_c
                    .SubscribedClients()
                    .map(|v| v.Size().unwrap_or(0) as usize)
                    .unwrap_or(0);
                let m2 = bm_c
                    .SubscribedClients()
                    .map(|v| v.Size().unwrap_or(0) as usize)
                    .unwrap_or(0);
                let k1 = k_c
                    .SubscribedClients()
                    .map(|v| v.Size().unwrap_or(0) as usize)
                    .unwrap_or(0);
                let k2 = bk_c
                    .SubscribedClients()
                    .map(|v| v.Size().unwrap_or(0) as usize)
                    .unwrap_or(0);
                let c1 = c_c
                    .SubscribedClients()
                    .map(|v| v.Size().unwrap_or(0) as usize)
                    .unwrap_or(0);
                let connected_count = m1.max(m2).max(k1).max(k2).max(c1);
                let has_mouse = (m1 + m2) > 0;
                let has_keyboard = (k1 + k2) > 0;
                let has_consumer = c1 > 0;

                // Push baseline zero reports so iOS AssistiveTouch wakes the cursor immediately
                if m1 > 0 {
                    if let Ok(buf) = make_buffer(&[0u8; 5]) {
                        let _ = m_c.NotifyValueAsync(&buf);
                    }
                }
                if k1 > 0 {
                    if let Ok(buf) = make_buffer(&[0u8; 8]) {
                        let _ = k_c.NotifyValueAsync(&buf);
                    }
                }
                if c1 > 0 {
                    if let Ok(buf) = make_buffer(&[0u8; 2]) {
                        let _ = c_c.NotifyValueAsync(&buf);
                    }
                }

                let (device_name, appearance) = if connected_count > 0 {
                    inspect_first_subscribed_client(&[&m_c, &bm_c, &k_c, &bk_c, &c_c])
                } else {
                    (None, None)
                };

                ev(BleHidEvent::ClientStatus {
                    connected_count,
                    has_mouse,
                    has_keyboard,
                    has_consumer,
                    device_name,
                    appearance,
                });
            })
        };

        for ch in [
            &mouse_input,
            &boot_mouse_input,
            &keyboard_input,
            &boot_keyboard_input,
            &consumer_input,
        ] {
            let cb = notify_sub_change.clone();
            let handler = TypedEventHandler::<GattLocalCharacteristic, IInspectable>::new(
                move |_, _| {
                    cb();
                    Ok(())
                },
            );
            let _ = ch.SubscribedClientsChanged(&handler);
        }

        // Start connectable + discoverable BLE advertising of 0x1812
        let adv = GattServiceProviderAdvertisingParameters::new().map_err(|e| e.to_string())?;
        adv.SetIsDiscoverable(true).map_err(|e| e.to_string())?;
        adv.SetIsConnectable(true).map_err(|e| e.to_string())?;
        hid_provider
            .StartAdvertisingWithParameters(&adv)
            .map_err(|e| format!("开启 BLE HID (0x1812) 广播失败: {e}"))?;

        Ok(ActiveGattServer {
            hid_provider,
            battery_provider,
            mouse_input,
            boot_mouse_input,
            keyboard_input,
            boot_keyboard_input,
            consumer_input,
            protocol_mode,
            last_keyboard,
            last_consumer,
            last_keyboard_notify: Mutex::new(None),
        })
    }

    pub(super) fn run_worker(
        rx: Receiver<BleCommand>,
        on_event: Arc<dyn Fn(BleHidEvent) + Send + Sync + 'static>,
    ) {
        let ro_ok = unsafe { RoInitialize(RO_INIT_MULTITHREADED).is_ok() };
        let mut active: Option<ActiveGattServer> = None;

        // Proactively probe BLE adapter capabilities at worker startup so the GUI
        // immediately knows whether BLE peripheral mode is supported without showing errors.
        let (available, low_energy, peripheral_role) = probe_adapter_status();
        on_event(BleHidEvent::AdapterStatus {
            available,
            low_energy,
            peripheral_role,
        });

        while let Ok(cmd) = rx.recv() {
            match cmd {
                BleCommand::StartAdvertising => {
                    if active.is_some() {
                        on_event(BleHidEvent::StatusLog(
                            "BLE HID 键鼠广播已在运行中，请在手机蓝牙列表中连接本机".to_string(),
                        ));
                        continue;
                    }
                    match start_gatt_server(&on_event) {
                        Ok(server) => {
                            let (cnt, hm, hk, hc) = server.has_any_subscribers();
                            let (device_name, appearance) = if cnt > 0 {
                                inspect_first_subscribed_client(&[
                                    &server.mouse_input,
                                    &server.boot_mouse_input,
                                    &server.keyboard_input,
                                    &server.boot_keyboard_input,
                                    &server.consumer_input,
                                ])
                            } else {
                                (None, None)
                            };
                            active = Some(server);
                            on_event(BleHidEvent::AdvertisingChanged(true));
                            on_event(BleHidEvent::StatusLog(
                                "BLE HID 键鼠外设 (0x1812) 广播已开启！请在手机「设置 › 蓝牙」连接本机（若此前已在系统蓝牙配对过本机，请先点 ⓘ 忽略此设备再重新连接）".to_string(),
                            ));
                            if cnt > 0 {
                                on_event(BleHidEvent::ClientStatus {
                                    connected_count: cnt,
                                    has_mouse: hm,
                                    has_keyboard: hk,
                                    has_consumer: hc,
                                    device_name,
                                    appearance,
                                });
                            }
                        }
                        Err(err) => {
                            on_event(BleHidEvent::AdvertisingChanged(false));
                            on_event(BleHidEvent::Error(err));
                        }
                    }
                }
                BleCommand::StopAdvertising => {
                    if let Some(srv) = active.take() {
                        srv.notify_keyboard(&KeyboardReport::EMPTY);
                        srv.notify_mouse_packet(&[0u8; 5]);
                        srv.notify_consumer(0);
                        srv.stop();
                    }
                    on_event(BleHidEvent::ClientStatus {
                        connected_count: 0,
                        has_mouse: false,
                        has_keyboard: false,
                        has_consumer: false,
                        device_name: None,
                        appearance: None,
                    });
                    on_event(BleHidEvent::AdvertisingChanged(false));
                    on_event(BleHidEvent::StatusLog("已暂停蓝牙 BLE HID 外设广播".to_string()));
                }
                BleCommand::SendMouse {
                    buttons,
                    dx,
                    dy,
                    wheel_v,
                    wheel_h,
                } => {
                    // Coalesce consecutive queued pure-motion mouse commands so BLE never lags
                    let mut sum_dx = dx as i32;
                    let mut sum_dy = dy as i32;
                    let mut sum_wv = wheel_v as i32;
                    let mut sum_wh = wheel_h as i32;
                    let mut cur_buttons = buttons;
                    let mut deferred: Option<BleCommand> = None;

                    loop {
                        match rx.try_recv() {
                            Ok(BleCommand::SendMouse {
                                buttons: nb,
                                dx: ndx,
                                dy: ndy,
                                wheel_v: nwv,
                                wheel_h: nwh,
                            }) if nb == cur_buttons => {
                                sum_dx += ndx as i32;
                                sum_dy += ndy as i32;
                                sum_wv += nwv as i32;
                                sum_wh += nwh as i32;
                            }
                            Ok(other) => {
                                deferred = Some(other);
                                break;
                            }
                            Err(TryRecvError::Empty) | Err(TryRecvError::Disconnected) => break,
                        }
                    }

                    if let Some(ref srv) = active {
                        for pkt in split_pointer_reports(cur_buttons, sum_dx, sum_dy, sum_wv, sum_wh) {
                            srv.notify_mouse_packet(&pkt);
                        }
                    }

                    // Execute any non-coalesced trailing command immediately
                    if let Some(next) = deferred {
                        match next {
                            BleCommand::SendMouse {
                                buttons: b,
                                dx: x,
                                dy: y,
                                wheel_v: wv,
                                wheel_h: wh,
                            } => {
                                cur_buttons = b;
                                if let Some(ref srv) = active {
                                    for pkt in split_pointer_reports(
                                        cur_buttons,
                                        x as i32,
                                        y as i32,
                                        wv as i32,
                                        wh as i32,
                                    ) {
                                        srv.notify_mouse_packet(&pkt);
                                    }
                                }
                            }
                            BleCommand::SendKeyboard(rep) => {
                                if let Some(ref srv) = active {
                                    srv.notify_keyboard(&rep);
                                }
                            }
                            BleCommand::SendConsumer(mask) => {
                                if let Some(ref srv) = active {
                                    srv.notify_consumer(mask);
                                }
                            }
                            BleCommand::ReleaseAll => {
                                if let Some(ref srv) = active {
                                    srv.notify_keyboard(&KeyboardReport::EMPTY);
                                    srv.notify_mouse_packet(&[0u8; 5]);
                                    srv.notify_consumer(0);
                                }
                            }
                            BleCommand::StopAdvertising => {
                                if let Some(srv) = active.take() {
                                    srv.stop();
                                }
                                on_event(BleHidEvent::AdvertisingChanged(false));
                            }
                            BleCommand::Shutdown => {
                                if let Some(srv) = active.take() {
                                    srv.stop();
                                }
                                break;
                            }
                            BleCommand::StartAdvertising => {}
                        }
                    }
                }
                BleCommand::SendKeyboard(rep) => {
                    if let Some(ref srv) = active {
                        srv.notify_keyboard(&rep);
                    }
                }
                BleCommand::SendConsumer(mask) => {
                    if let Some(ref srv) = active {
                        srv.notify_consumer(mask);
                    }
                }
                BleCommand::ReleaseAll => {
                    if let Some(ref srv) = active {
                        srv.notify_keyboard(&KeyboardReport::EMPTY);
                        srv.notify_mouse_packet(&[0u8; 5]);
                        srv.notify_consumer(0);
                    }
                }
                BleCommand::Shutdown => {
                    if let Some(srv) = active.take() {
                        srv.notify_keyboard(&KeyboardReport::EMPTY);
                        srv.notify_mouse_packet(&[0u8; 5]);
                        srv.notify_consumer(0);
                        srv.stop();
                    }
                    break;
                }
            }
        }

        if ro_ok {
            unsafe {
                RoUninitialize();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn sig_uuid_expands_1812_and_2908_canonically() {
        assert_eq!(sig_uuid_u128(0x1812), 0x00001812_0000_1000_8000_00805F9B34FB);
        assert_eq!(sig_uuid_u128(0x2908), 0x00002908_0000_1000_8000_00805F9B34FB);
    }

    #[test]
    fn composite_descriptor_matches_macos_report_ids() {
        // Starts with Mouse (Usage 0x02) + Report ID 0x02 for iOS AssistiveTouch detection
        assert!(COMPOSITE_HID_DESCRIPTOR.len() > 120);
        assert_eq!(&COMPOSITE_HID_DESCRIPTOR[0..8], &[0x05, 0x01, 0x09, 0x02, 0xA1, 0x01, 0x85, 0x02]);
    }

    #[test]
    fn split_pointer_reports_preserves_large_deltas_without_overflow() {
        let packets = split_pointer_reports(0x01, 260, -150, 0, 0);
        assert_eq!(packets.len(), 3);
        let total_x: i32 = packets.iter().map(|p| (p[1] as i8) as i32).sum();
        let total_y: i32 = packets.iter().map(|p| (p[2] as i8) as i32).sum();
        assert_eq!(total_x, 260);
        assert_eq!(total_y, -150);
        assert!(packets.iter().all(|p| p[0] == 0x01));
    }

    #[test]
    fn translate_keyboard_for_ios_maps_ctrl_combos_to_cmd_and_redo() {
        // Ctrl + C (0x06) -> Cmd + C
        let ctrl_c = KeyboardReport::new(HID_MOD_LEFT_CTRL, [0x06, 0, 0, 0, 0, 0]);
        let mapped_c = translate_keyboard_for_ios(ctrl_c);
        assert_eq!(mapped_c.modifiers, HID_MOD_LEFT_GUI);
        assert_eq!(mapped_c.keys[0], 0x06);

        // Ctrl + A (0x04) & Ctrl + V (0x19)
        let mapped_a = translate_keyboard_for_ios(KeyboardReport::new(
            HID_MOD_LEFT_CTRL,
            [0x04, 0, 0, 0, 0, 0],
        ));
        assert_eq!(mapped_a.modifiers, HID_MOD_LEFT_GUI);
        assert_eq!(mapped_a.keys[0], 0x04);

        // Ctrl + Y (0x1C) -> Cmd + Shift + Z (0x1D)
        let mapped_y = translate_keyboard_for_ios(KeyboardReport::new(
            HID_MOD_LEFT_CTRL,
            [0x1C, 0, 0, 0, 0, 0],
        ));
        assert_eq!(mapped_y.modifiers, HID_MOD_LEFT_GUI | HID_MOD_LEFT_SHIFT);
        assert_eq!(mapped_y.keys[0], 0x1D);

        // Plain Shift + A stays untouched
        let plain = KeyboardReport::new(HID_MOD_LEFT_SHIFT, [0x04, 0, 0, 0, 0, 0]);
        assert_eq!(translate_keyboard_for_ios(plain), plain);
    }

    #[cfg(windows)]
    #[test]
    fn worker_proactively_emits_adapter_status_on_startup() {
        let (tx, rx) = mpsc::channel();
        let mut handle = BleHidPeripheralHandle::spawn(Arc::new(move |ev| {
            let _ = tx.send(ev);
        }));
        let ev = rx
            .recv_timeout(Duration::from_secs(5))
            .expect("expected proactive AdapterStatus on worker startup");
        assert!(matches!(ev, BleHidEvent::AdapterStatus { .. }));
        handle.shutdown();
    }
}
