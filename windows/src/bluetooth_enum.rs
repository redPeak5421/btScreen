#![deny(unused_must_use)]

//! Read-only Windows Bluetooth device enumeration (paired & connected devices)
//! loaded dynamically from `BluetoothApis.dll` so machines without a Bluetooth
//! radio never fail DLL loading.

use std::ffi::c_void;
use std::fmt;

/// High-level category inferred from the Bluetooth Class of Device (CoD).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BluetoothDeviceCategory {
    Computer,
    Phone,
    Peripheral,
    Audio,
    Other,
}

impl BluetoothDeviceCategory {
    pub fn label_zh(self) -> &'static str {
        match self {
            Self::Computer => "电脑",
            Self::Phone => "手机",
            Self::Peripheral => "键鼠外设",
            Self::Audio => "音频设备",
            Self::Other => "蓝牙设备",
        }
    }

    pub fn from_class_of_device(cod: u32) -> Self {
        // Bluetooth Assigned Numbers: Major Device Class is bits 12..8
        let major = (cod >> 8) & 0x1F;
        match major {
            0x01 => Self::Computer,
            0x02 => Self::Phone,
            0x04 => Self::Audio,
            0x05 => Self::Peripheral,
            _ => Self::Other,
        }
    }
}

/// Extracts the 6-bit Minor Device Class (`bits 7..2`) from a Bluetooth Class of Device (CoD).
pub const fn minor_class_of_device(cod: u32) -> u32 {
    (cod >> 2) & 0x3F
}

/// Snapshot of a paired or remembered Windows Bluetooth device.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WindowsBluetoothDevice {
    pub name: String,
    pub address: String,
    pub category: BluetoothDeviceCategory,
    pub class_of_device: u32,
    pub connected: bool,
    pub remembered: bool,
    pub authenticated: bool,
}

impl WindowsBluetoothDevice {
    /// Returns the 6-bit Bluetooth Minor Device Class (`bits 7..2`) of this device.
    pub const fn minor_device_class(&self) -> u32 {
        minor_class_of_device(self.class_of_device)
    }
}

impl fmt::Display for WindowsBluetoothDevice {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "{} [{}] ({}, {})",
            self.name,
            self.address,
            self.category.label_zh(),
            if self.connected { "已连接" } else { "已配对" }
        )
    }
}

/// Formats a 48-bit Bluetooth MAC stored in `BLUETOOTH_ADDRESS.ullLong` as `AA:BB:CC:DD:EE:FF`.
pub fn format_bt_address(raw: u64) -> String {
    let b = raw.to_le_bytes();
    format!(
        "{:02X}:{:02X}:{:02X}:{:02X}:{:02X}:{:02X}",
        b[5], b[4], b[3], b[2], b[1], b[0]
    )
}

/// Enumerates paired / remembered / connected Windows Bluetooth devices without
/// triggering slow radio inquiry scans (fast, non-blocking).
pub fn enumerate_bluetooth_devices() -> Vec<WindowsBluetoothDevice> {
    #[cfg(windows)]
    {
        win32::enumerate_win32_bt_devices()
    }
    #[cfg(not(windows))]
    {
        Vec::new()
    }
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use std::mem::{size_of, zeroed};
    use std::ptr;
    use windows_sys::Win32::Foundation::FreeLibrary;
    use windows_sys::Win32::System::LibraryLoader::{GetProcAddress, LoadLibraryW};

    const BLUETOOTH_MAX_NAME_SIZE: usize = 248;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct SystemTimeWin {
        year: u16,
        month: u16,
        day_of_week: u16,
        day: u16,
        hour: u16,
        minute: u16,
        second: u16,
        milliseconds: u16,
    }

    #[repr(C)]
    struct BluetoothDeviceSearchParams {
        dw_size: u32,
        f_return_authenticated: i32,
        f_return_remembered: i32,
        f_return_unknown: i32,
        f_return_connected: i32,
        f_issue_inquiry: i32,
        c_timeout_multiplier: u8,
        h_radio: *mut c_void,
    }

    #[repr(C)]
    struct BluetoothDeviceInfo {
        dw_size: u32,
        address: u64,
        ul_class_of_device: u32,
        f_connected: i32,
        f_remembered: i32,
        f_authenticated: i32,
        st_last_seen: SystemTimeWin,
        st_last_used: SystemTimeWin,
        sz_name: [u16; BLUETOOTH_MAX_NAME_SIZE],
    }

    type FnFindFirst = unsafe extern "system" fn(
        *const BluetoothDeviceSearchParams,
        *mut BluetoothDeviceInfo,
    ) -> *mut c_void;
    type FnFindNext = unsafe extern "system" fn(*mut c_void, *mut BluetoothDeviceInfo) -> i32;
    type FnFindClose = unsafe extern "system" fn(*mut c_void) -> i32;

    pub(super) fn enumerate_win32_bt_devices() -> Vec<WindowsBluetoothDevice> {
        let dll_name: Vec<u16> = "BluetoothApis.dll\0".encode_utf16().collect();
        let module = unsafe { LoadLibraryW(dll_name.as_ptr()) };
        if module.is_null() {
            return Vec::new();
        }

        let result = unsafe {
            let p_first = GetProcAddress(module, b"BluetoothFindFirstDevice\0".as_ptr());
            let p_next = GetProcAddress(module, b"BluetoothFindNextDevice\0".as_ptr());
            let p_close = GetProcAddress(module, b"BluetoothFindDeviceClose\0".as_ptr());

            match (p_first, p_next, p_close) {
                (Some(f1), Some(f2), Some(f3)) => {
                    let find_first: FnFindFirst = std::mem::transmute(f1);
                    let find_next: FnFindNext = std::mem::transmute(f2);
                    let find_close: FnFindClose = std::mem::transmute(f3);
                    query_devices(find_first, find_next, find_close)
                }
                _ => Vec::new(),
            }
        };

        unsafe {
            let _ = FreeLibrary(module);
        }

        result
    }

    unsafe fn query_devices(
        find_first: FnFindFirst,
        find_next: FnFindNext,
        find_close: FnFindClose,
    ) -> Vec<WindowsBluetoothDevice> {
        let params = BluetoothDeviceSearchParams {
            dw_size: size_of::<BluetoothDeviceSearchParams>() as u32,
            f_return_authenticated: 1,
            f_return_remembered: 1,
            f_return_unknown: 0,
            f_return_connected: 1,
            f_issue_inquiry: 0, // Fast: read Windows cached/paired devices without blocking UI
            c_timeout_multiplier: 1,
            h_radio: ptr::null_mut(),
        };

        let mut info: BluetoothDeviceInfo = zeroed();
        info.dw_size = size_of::<BluetoothDeviceInfo>() as u32;

        let handle = find_first(&params, &mut info);
        if handle.is_null() {
            return Vec::new();
        }

        let mut out = Vec::new();
        loop {
            let name_len = info
                .sz_name
                .iter()
                .position(|&c| c == 0)
                .unwrap_or(info.sz_name.len());
            let raw_name = String::from_utf16_lossy(&info.sz_name[..name_len])
                .trim()
                .to_string();
            let address = format_bt_address(info.address);
            let name = if raw_name.is_empty() {
                format!("蓝牙设备 ({})", &address[address.len().saturating_sub(5)..])
            } else {
                raw_name
            };
            let category = BluetoothDeviceCategory::from_class_of_device(info.ul_class_of_device);
            out.push(WindowsBluetoothDevice {
                name,
                address,
                category,
                class_of_device: info.ul_class_of_device,
                connected: info.f_connected != 0,
                remembered: info.f_remembered != 0,
                authenticated: info.f_authenticated != 0,
            });

            info = zeroed();
            info.dw_size = size_of::<BluetoothDeviceInfo>() as u32;
            if find_next(handle, &mut info) == 0 {
                break;
            }
        }

        let _ = find_close(handle);

        // Connected devices first, then phones/computers, then alphabetical
        out.sort_by(|a, b| {
            b.connected
                .cmp(&a.connected)
                .then_with(|| {
                    let rank = |c: BluetoothDeviceCategory| match c {
                        BluetoothDeviceCategory::Phone => 0,
                        BluetoothDeviceCategory::Computer => 1,
                        BluetoothDeviceCategory::Peripheral => 2,
                        BluetoothDeviceCategory::Audio => 3,
                        BluetoothDeviceCategory::Other => 4,
                    };
                    rank(a.category).cmp(&rank(b.category))
                })
                .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
        });
        out
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn format_bt_address_matches_canonical_mac_order() {
        assert_eq!(format_bt_address(0x0000_AABB_CCDD_EEFF), "AA:BB:CC:DD:EE:FF");
    }

    #[test]
    fn class_of_device_decodes_major_categories() {
        assert_eq!(
            BluetoothDeviceCategory::from_class_of_device(0x00010C),
            BluetoothDeviceCategory::Computer
        );
        assert_eq!(
            BluetoothDeviceCategory::from_class_of_device(0x5A020C),
            BluetoothDeviceCategory::Phone
        );
        assert_eq!(
            BluetoothDeviceCategory::from_class_of_device(0x0025C0),
            BluetoothDeviceCategory::Peripheral
        );
        assert_eq!(
            BluetoothDeviceCategory::from_class_of_device(0x240404),
            BluetoothDeviceCategory::Audio
        );
    }

    #[test]
    fn class_of_device_decodes_minor_device_class() {
        // Desktop workstation: major=0x01, minor=0x01 (0x000104)
        assert_eq!(minor_class_of_device(0x000104), 0x01);
        // Laptop: major=0x01, minor=0x03 (0x00010C)
        assert_eq!(minor_class_of_device(0x00010C), 0x03);
        // Handheld PC/PDA: major=0x01, minor=0x04 (0x000110)
        assert_eq!(minor_class_of_device(0x000110), 0x04);
        // Smartphone: major=0x02, minor=0x03 (0x5A020C)
        let phone = WindowsBluetoothDevice {
            name: "iPhone".to_string(),
            address: "AA:BB:CC:DD:EE:FF".to_string(),
            category: BluetoothDeviceCategory::Phone,
            class_of_device: 0x5A020C,
            connected: true,
            remembered: true,
            authenticated: true,
        };
        assert_eq!(phone.minor_device_class(), 0x03);
    }
}
