use crate::protocol::{DisplayDescriptor, ScreenEdge};

/// Standard 8-byte EDID 1.3/1.4 fixed header.
const EDID_HEADER: [u8; 8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00];

/// Inset from the target display entry edge (in pixels) to avoid immediately re-triggering exit.
const ENTRY_EDGE_INSET_PX: i32 = 4;

/// Ensures both the current process (best-effort) and calling thread run in
/// Windows Per-Monitor V2 DPI awareness so `EnumDisplayMonitors`, `GetCursorPos`,
/// `GetPhysicalCursorPos`, and `WH_MOUSE_LL` (`MSLLHOOKSTRUCT.pt`) all report
/// identical physical pixel coordinates on 125%/150%/175%/200% scaled displays.
pub fn ensure_per_monitor_dpi_awareness() {
    #[cfg(windows)]
    {
        use windows_sys::Win32::UI::HiDpi::{
            SetProcessDpiAwarenessContext, SetThreadDpiAwarenessContext,
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2,
        };
        unsafe {
            let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            let _ = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        }
    }
}

/// Parses physical display dimensions `(width_mm, height_mm)` from a raw EDID block.
///
/// Prefers Detailed Timing Descriptor #1 (bytes `54..72`) which provides 12-bit millimeter
/// precision when pixel clock is non-zero and dimensions lie within `80..=3000 mm`.
/// Falls back to Basic Display Parameters bytes `21` (horizontal cm) and `22` (vertical cm)
/// multiplied by `10.0` when both are non-zero.
pub fn parse_edid_physical_mm(edid: &[u8]) -> Option<(f64, f64)> {
    if edid.len() < 128 || edid[0..8] != EDID_HEADER {
        return None;
    }

    // 1. Prefer Detailed Timing Descriptor #1 (bytes 54..72) for millimeter precision.
    let pixel_clock = u16::from_le_bytes([edid[54], edid[55]]);
    if pixel_clock != 0 {
        let h_mm = (edid[66] as u16) | (((edid[68] & 0xF0) as u16) << 4);
        let v_mm = (edid[67] as u16) | (((edid[68] & 0x0F) as u16) << 8);
        if (80..=3000).contains(&h_mm) && (80..=3000).contains(&v_mm) {
            return Some((h_mm as f64, v_mm as f64));
        }
    }

    // 2. Fallback to Basic Display Parameters (bytes 21 & 22 in centimeters).
    let h_cm = edid[21];
    let v_cm = edid[22];
    if h_cm != 0 && v_cm != 0 {
        return Some((h_cm as f64 * 10.0, v_cm as f64 * 10.0));
    }

    None
}

/// Optionally extracts the ASCII Monitor Name (descriptor tag `0xFC`) from an EDID block.
#[cfg_attr(not(windows), allow(dead_code))]
fn parse_edid_monitor_name(edid: &[u8]) -> Option<String> {
    if edid.len() < 128 || edid[0..8] != EDID_HEADER {
        return None;
    }

    for offset in [54usize, 72, 90, 108] {
        let block = &edid[offset..offset + 18];
        if block[0] == 0 && block[1] == 0 && block[2] == 0 && block[3] == 0xFC {
            let text_bytes = &block[5..18];
            let end = text_bytes
                .iter()
                .position(|&b| b == 0x0A || b == 0x00)
                .unwrap_or(text_bytes.len());
            let name = String::from_utf8_lossy(&text_bytes[..end])
                .trim()
                .to_string();
            if !name.is_empty() {
                return Some(name);
            }
        }
    }

    None
}

/// Computes the exact clamped target pixel `(x, y)` inside the chosen display for an edge entry.
///
/// Insets the coordinate 4px inward from the entry edge so cursor placement does not immediately
/// re-trigger an outward edge transition.
pub fn resolve_edge_cursor_pos(
    displays: &[DisplayDescriptor],
    display_index: u8,
    edge: ScreenEdge,
    normalized_ratio: f32,
) -> (i32, i32) {
    let Some(display) = displays
        .get(display_index as usize)
        .or_else(|| displays.first())
    else {
        return (0, 0);
    };

    let ratio = if normalized_ratio.is_finite() {
        normalized_ratio.clamp(0.0, 1.0) as f64
    } else {
        0.5
    };

    let width = display.width.max(1) as i32;
    let height = display.height.max(1) as i32;

    let min_x = display.x;
    let max_x = display.x.saturating_add(width - 1);
    let min_y = display.y;
    let max_y = display.y.saturating_add(height - 1);

    let inset_x = ENTRY_EDGE_INSET_PX.min((width - 1) / 2);
    let inset_y = ENTRY_EDGE_INSET_PX.min((height - 1) / 2);

    let along_x = (min_x as f64 + ratio * (width - 1) as f64).round() as i32;
    let along_y = (min_y as f64 + ratio * (height - 1) as f64).round() as i32;

    match edge {
        ScreenEdge::Left => (
            min_x.saturating_add(inset_x).clamp(min_x, max_x),
            along_y.clamp(min_y, max_y),
        ),
        ScreenEdge::Right => (
            max_x.saturating_sub(inset_x).clamp(min_x, max_x),
            along_y.clamp(min_y, max_y),
        ),
        ScreenEdge::Top => (
            along_x.clamp(min_x, max_x),
            min_y.saturating_add(inset_y).clamp(min_y, max_y),
        ),
        ScreenEdge::Bottom => (
            along_x.clamp(min_x, max_x),
            max_y.saturating_sub(inset_y).clamp(min_y, max_y),
        ),
    }
}

fn fallback_display() -> DisplayDescriptor {
    // 1920x1080 @ 96 DPI (~24" physical estimate)
    DisplayDescriptor {
        id: "DISPLAY1".to_string(),
        name: "Primary Display".to_string(),
        x: 0,
        y: 0,
        width: 1920,
        height: 1080,
        width_mm: 1920.0 / 96.0 * 25.4,
        height_mm: 1080.0 / 96.0 * 25.4,
        dpi_scale: 1.0,
        is_primary: true,
    }
}

/// Enumerates all active displays with geometry, per-monitor DPI scaling, and physical EDID size.
///
/// Guarantees at least one fallback display is returned even in headless / virtual sessions.
#[cfg(windows)]
pub fn enumerate_displays() -> Vec<DisplayDescriptor> {
    win32::enumerate_displays_win32()
}

/// Non-Windows fallback implementation returning a single synthetic primary display.
#[cfg(not(windows))]
pub fn enumerate_displays() -> Vec<DisplayDescriptor> {
    vec![fallback_display()]
}

#[cfg(windows)]
mod win32 {
    use super::*;
    use std::mem::{size_of, zeroed};
    use std::ptr;
    use windows_sys::Win32::Devices::DeviceAndDriverInstallation::{
        SetupDiDestroyDeviceInfoList, SetupDiEnumDeviceInfo, SetupDiGetClassDevsW,
        SetupDiGetDeviceInstanceIdW, SetupDiOpenDevRegKey, DICS_FLAG_GLOBAL, DIGCF_DEVICEINTERFACE,
        DIGCF_PRESENT, DIREG_DEV, HDEVINFO, SP_DEVINFO_DATA,
    };
    use windows_sys::Win32::Devices::Display::GUID_DEVINTERFACE_MONITOR;
    use windows_sys::Win32::Foundation::{BOOL, INVALID_HANDLE_VALUE, LPARAM, RECT};
    use windows_sys::Win32::Graphics::Gdi::{
        EnumDisplayDevicesW, EnumDisplayMonitors, GetMonitorInfoW, DISPLAY_DEVICEW,
        DISPLAY_DEVICE_ACTIVE, HDC, HMONITOR, MONITORINFO, MONITORINFOEXW,
    };
    use windows_sys::Win32::System::Registry::{
        RegCloseKey, RegQueryValueExW, HKEY, KEY_READ, REG_BINARY,
    };
    use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, MDT_EFFECTIVE_DPI};
    use windows_sys::Win32::UI::WindowsAndMessaging::MONITORINFOF_PRIMARY;

    /// Flag for `EnumDisplayDevicesW` to retrieve the monitor's PnP device interface name.
    const EDD_GET_DEVICE_INTERFACE_NAME: u32 = 0x0000_0001;
    const ERROR_SUCCESS_CODE: u32 = 0;

    struct RawMonitor {
        hmonitor: HMONITOR,
        rect: RECT,
        is_primary: bool,
        adapter_name_w: [u16; 32],
    }

    struct EdidEntry {
        instance_id_upper: String,
        hardware_code_upper: Option<String>,
        physical_mm: (f64, f64),
        monitor_name: Option<String>,
        used: bool,
    }

    struct DevInfoGuard(HDEVINFO);

    impl Drop for DevInfoGuard {
        fn drop(&mut self) {
            if self.0 != 0 && self.0 != INVALID_HANDLE_VALUE as isize {
                unsafe {
                    SetupDiDestroyDeviceInfoList(self.0);
                }
            }
        }
    }

    unsafe extern "system" fn monitor_enum_proc(
        hmonitor: HMONITOR,
        _hdc: HDC,
        _lprc: *mut RECT,
        lparam: LPARAM,
    ) -> BOOL {
        let monitors = &mut *(lparam as *mut Vec<RawMonitor>);
        let mut info: MONITORINFOEXW = zeroed();
        info.monitorInfo.cbSize = size_of::<MONITORINFOEXW>() as u32;

        if GetMonitorInfoW(hmonitor, &mut info as *mut MONITORINFOEXW as *mut MONITORINFO) != 0 {
            monitors.push(RawMonitor {
                hmonitor,
                rect: info.monitorInfo.rcMonitor,
                is_primary: (info.monitorInfo.dwFlags & MONITORINFOF_PRIMARY) != 0,
                adapter_name_w: info.szDevice,
            });
        }
        1
    }

    fn utf16_slice_to_string(buf: &[u16]) -> String {
        let len = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        String::from_utf16_lossy(&buf[..len])
    }

    /// Converts a Windows device interface path such as
    /// `\\?\DISPLAY#DEL419A#5&12345&0&UID4352#{e6f07b5f-ee97-4a90-b076-33f57bf4eaa7}`
    /// into its uppercase PnP device instance ID `DISPLAY\DEL419A\5&12345&0&UID4352`.
    fn normalize_interface_to_instance_id(interface_path: &str) -> Option<String> {
        let stripped = interface_path
            .strip_prefix(r"\\?\")
            .or_else(|| interface_path.strip_prefix(r"\\.\"))
            .unwrap_or(interface_path);
        let parts: Vec<&str> = stripped.split('#').collect();
        if parts.len() >= 3 {
            Some(format!("{}\\{}\\{}", parts[0], parts[1], parts[2]).to_ascii_uppercase())
        } else {
            None
        }
    }

    /// Extracts the 7-character monitor PnP hardware code (e.g. `DEL419A`) from strings like
    /// `DISPLAY\DEL419A\...`, `MONITOR\DEL419A\...`, or `\\?\DISPLAY#DEL419A#...`.
    fn extract_hardware_code(id: &str) -> Option<String> {
        let cleaned = id
            .strip_prefix(r"\\?\")
            .or_else(|| id.strip_prefix(r"\\.\"))
            .unwrap_or(id);
        let sep = if cleaned.contains('#') { '#' } else { '\\' };
        let mut parts = cleaned.split(sep);
        let _bus = parts.next()?;
        let hw = parts.next()?.trim();
        if hw.is_empty() {
            None
        } else {
            Some(hw.to_ascii_uppercase())
        }
    }

    fn collect_registry_edids() -> Vec<EdidEntry> {
        let mut results = Vec::new();
        let hdev = unsafe {
            SetupDiGetClassDevsW(
                &GUID_DEVINTERFACE_MONITOR,
                ptr::null(),
                ptr::null_mut(),
                DIGCF_PRESENT | DIGCF_DEVICEINTERFACE,
            )
        };
        if hdev == 0 || hdev == INVALID_HANDLE_VALUE as isize {
            return results;
        }
        let _guard = DevInfoGuard(hdev);

        let edid_val_name: [u16; 5] = [b'E' as u16, b'D' as u16, b'I' as u16, b'D' as u16, 0];

        let mut index = 0u32;
        loop {
            let mut devinfo: SP_DEVINFO_DATA = unsafe { zeroed() };
            devinfo.cbSize = size_of::<SP_DEVINFO_DATA>() as u32;

            let ok = unsafe { SetupDiEnumDeviceInfo(hdev, index, &mut devinfo) };
            if ok == 0 {
                break;
            }
            index += 1;

            // Read PnP Device Instance ID for exact matching with EnumDisplayDevicesW.
            let mut inst_buf = [0u16; 512];
            let mut required = 0u32;
            let inst_ok = unsafe {
                SetupDiGetDeviceInstanceIdW(
                    hdev,
                    &devinfo,
                    inst_buf.as_mut_ptr(),
                    inst_buf.len() as u32,
                    &mut required,
                )
            };
            let instance_id_upper = if inst_ok != 0 {
                utf16_slice_to_string(&inst_buf).to_ascii_uppercase()
            } else {
                String::new()
            };

            let hkey: HKEY = unsafe {
                SetupDiOpenDevRegKey(
                    hdev,
                    &devinfo,
                    DICS_FLAG_GLOBAL,
                    0,
                    DIREG_DEV,
                    KEY_READ,
                )
            };
            if hkey.is_null() || hkey == INVALID_HANDLE_VALUE {
                continue;
            }

            let mut reg_type = 0u32;
            let mut data_len = 0u32;
            let query_size = unsafe {
                RegQueryValueExW(
                    hkey,
                    edid_val_name.as_ptr(),
                    ptr::null(),
                    &mut reg_type,
                    ptr::null_mut(),
                    &mut data_len,
                )
            };

            if query_size == ERROR_SUCCESS_CODE && reg_type == REG_BINARY && data_len >= 128 {
                let mut edid_bytes = vec![0u8; data_len as usize];
                let query_data = unsafe {
                    RegQueryValueExW(
                        hkey,
                        edid_val_name.as_ptr(),
                        ptr::null(),
                        &mut reg_type,
                        edid_bytes.as_mut_ptr(),
                        &mut data_len,
                    )
                };
                if query_data == ERROR_SUCCESS_CODE {
                    edid_bytes.truncate(data_len as usize);
                    if let Some(physical_mm) = parse_edid_physical_mm(&edid_bytes) {
                        let hardware_code_upper = extract_hardware_code(&instance_id_upper);
                        let monitor_name = parse_edid_monitor_name(&edid_bytes);
                        results.push(EdidEntry {
                            instance_id_upper,
                            hardware_code_upper,
                            physical_mm,
                            monitor_name,
                            used: false,
                        });
                    }
                }
            }

            unsafe {
                RegCloseKey(hkey);
            }
        }

        results
    }

    fn query_monitor_device_info(adapter_name_w: &[u16; 32]) -> (String, Option<String>, Option<String>) {
        let mut fallback_string = String::new();
        let mut fallback_dev_id = None;
        let mut fallback_iface_id = None;

        for dev_idx in 0u32..16 {
            let mut dd: DISPLAY_DEVICEW = unsafe { zeroed() };
            dd.cb = size_of::<DISPLAY_DEVICEW>() as u32;
            if unsafe { EnumDisplayDevicesW(adapter_name_w.as_ptr(), dev_idx, &mut dd, 0) } == 0 {
                break;
            }

            let dev_string = utf16_slice_to_string(&dd.DeviceString).trim().to_string();
            let dev_id = utf16_slice_to_string(&dd.DeviceID);
            let is_active = (dd.StateFlags & DISPLAY_DEVICE_ACTIVE) != 0;

            // Also query device interface name for exact PnP instance matching.
            let mut dd_iface: DISPLAY_DEVICEW = unsafe { zeroed() };
            dd_iface.cb = size_of::<DISPLAY_DEVICEW>() as u32;
            let iface_instance = if unsafe {
                EnumDisplayDevicesW(
                    adapter_name_w.as_ptr(),
                    dev_idx,
                    &mut dd_iface,
                    EDD_GET_DEVICE_INTERFACE_NAME,
                )
            } != 0
            {
                let iface_path = utf16_slice_to_string(&dd_iface.DeviceID);
                normalize_interface_to_instance_id(&iface_path)
            } else {
                None
            };

            let hw_code = iface_instance
                .as_deref()
                .and_then(extract_hardware_code)
                .or_else(|| extract_hardware_code(&dev_id));

            if is_active {
                return (dev_string, iface_instance, hw_code);
            }

            if fallback_string.is_empty() && !dev_string.is_empty() {
                fallback_string = dev_string;
                fallback_dev_id = iface_instance;
                fallback_iface_id = hw_code;
            }
        }

        (fallback_string, fallback_dev_id, fallback_iface_id)
    }

    pub fn enumerate_displays_win32() -> Vec<DisplayDescriptor> {
        // Opt both process and calling thread into Per-Monitor V2 DPI awareness so
        // rcMonitor coordinates always match physical pixels on high-DPI laptops.
        crate::display_edid::ensure_per_monitor_dpi_awareness();

        let mut raw_monitors: Vec<RawMonitor> = Vec::new();
        unsafe {
            let _ = EnumDisplayMonitors(
                ptr::null_mut(),
                ptr::null(),
                Some(monitor_enum_proc),
                &mut raw_monitors as *mut Vec<RawMonitor> as LPARAM,
            );
        }

        if raw_monitors.is_empty() {
            return vec![fallback_display()];
        }

        let mut edid_entries = collect_registry_edids();
        let mut displays = Vec::with_capacity(raw_monitors.len());

        for (idx, raw) in raw_monitors.iter().enumerate() {
            let width = (raw.rect.right - raw.rect.left).max(1) as u32;
            let height = (raw.rect.bottom - raw.rect.top).max(1) as u32;

            let mut dpi_x = 96u32;
            let mut dpi_y = 96u32;
            let hr = unsafe {
                GetDpiForMonitor(raw.hmonitor, MDT_EFFECTIVE_DPI, &mut dpi_x, &mut dpi_y)
            };
            let effective_dpi = if hr == 0 && dpi_x > 0 {
                dpi_x as f64
            } else {
                96.0
            };
            let dpi_scale = effective_dpi / 96.0;

            let adapter_full = utf16_slice_to_string(&raw.adapter_name_w);
            let display_id = adapter_full
                .strip_prefix(r"\\.\")
                .unwrap_or(&adapter_full)
                .trim()
                .to_string();
            let display_id = if display_id.is_empty() {
                format!("DISPLAY{}", idx + 1)
            } else {
                display_id
            };

            let (dev_string, instance_id_opt, hw_code_opt) =
                query_monitor_device_info(&raw.adapter_name_w);

            // Match EDID entry by exact PnP instance ID, then hardware code, then first unused entry.
            let matched_idx = instance_id_opt
                .as_ref()
                .and_then(|inst| {
                    edid_entries
                        .iter()
                        .position(|e| !e.used && !e.instance_id_upper.is_empty() && e.instance_id_upper == *inst)
                })
                .or_else(|| {
                    hw_code_opt.as_ref().and_then(|hw| {
                        edid_entries.iter().position(|e| {
                            !e.used && e.hardware_code_upper.as_deref() == Some(hw.as_str())
                        })
                    })
                })
                .or_else(|| edid_entries.iter().position(|e| !e.used));

            let (width_mm, height_mm, edid_name) = if let Some(entry_idx) = matched_idx {
                let entry = &mut edid_entries[entry_idx];
                entry.used = true;
                (
                    entry.physical_mm.0,
                    entry.physical_mm.1,
                    entry.monitor_name.clone(),
                )
            } else {
                // Graceful DPI-based fallback for virtual/RDP/headless displays without EDID.
                (
                    width as f64 / effective_dpi * 25.4,
                    height as f64 / effective_dpi * 25.4,
                    None,
                )
            };

            let name = match (edid_name, dev_string.is_empty()) {
                (Some(edid_n), _)
                    if dev_string.is_empty()
                        || dev_string.eq_ignore_ascii_case("Generic PnP Monitor")
                        || dev_string.eq_ignore_ascii_case("Generic Monitor") =>
                {
                    edid_n
                }
                (_, false) => dev_string,
                (Some(edid_n), true) => edid_n,
                (None, true) => display_id.clone(),
            };

            displays.push(DisplayDescriptor {
                id: display_id,
                name,
                x: raw.rect.left,
                y: raw.rect.top,
                width,
                height,
                width_mm,
                height_mm,
                dpi_scale,
                is_primary: raw.is_primary,
            });
        }

        // Keep primary display first so display_index = 0 consistently refers to primary.
        displays.sort_by_key(|d| !d.is_primary);
        displays
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn base_valid_edid() -> [u8; 128] {
        let mut edid = [0u8; 128];
        edid[0..8].copy_from_slice(&EDID_HEADER);
        edid
    }

    #[test]
    fn parse_edid_prefers_dtd_millimeter_precision() {
        let mut edid = base_valid_edid();
        // Basic display parameters in cm: 60cm x 34cm (coarse)
        edid[21] = 60;
        edid[22] = 34;

        // DTD #1 (bytes 54..72): non-zero pixel clock + 597mm x 336mm (Dell U2723QE)
        // 597 = 0x255 -> low=0x55, high4=0x2
        // 336 = 0x150 -> low=0x50, high4=0x1
        edid[54] = 0x02;
        edid[55] = 0x3A;
        edid[66] = 0x55;
        edid[67] = 0x50;
        edid[68] = (0x02 << 4) | 0x01;

        let parsed = parse_edid_physical_mm(&edid);
        assert_eq!(parsed, Some((597.0, 336.0)));
    }

    #[test]
    fn parse_edid_falls_back_to_cm_when_dtd_missing_or_zero_clock() {
        let mut edid = base_valid_edid();
        edid[21] = 52; // 520 mm
        edid[22] = 29; // 290 mm
        // Pixel clock = 0 -> DTD #1 not a timing block
        edid[54] = 0;
        edid[55] = 0;

        assert_eq!(parse_edid_physical_mm(&edid), Some((520.0, 290.0)));
    }

    #[test]
    fn parse_edid_falls_back_to_cm_when_dtd_size_out_of_range() {
        let mut edid = base_valid_edid();
        edid[21] = 61;
        edid[22] = 35;

        // Non-zero pixel clock, but bogus 10mm x 10mm DTD size (< 80mm)
        edid[54] = 0x10;
        edid[55] = 0x20;
        edid[66] = 10;
        edid[67] = 10;
        edid[68] = 0;

        assert_eq!(parse_edid_physical_mm(&edid), Some((610.0, 350.0)));

        // Also test > 3000mm out of range (4000 = 0xFA0)
        edid[66] = 0xA0;
        edid[67] = 0xA0;
        edid[68] = 0xFF;
        assert_eq!(parse_edid_physical_mm(&edid), Some((610.0, 350.0)));
    }

    #[test]
    fn parse_edid_rejects_short_invalid_header_or_zero_sizes() {
        // Too short
        assert_eq!(parse_edid_physical_mm(&[0u8; 64]), None);

        // Wrong header
        let mut bad_header = [0u8; 128];
        bad_header[21] = 50;
        bad_header[22] = 30;
        assert_eq!(parse_edid_physical_mm(&bad_header), None);

        // Valid header but all zero sizes (e.g. aspect-ratio-only EDID without DTD size)
        let zero_edid = base_valid_edid();
        assert_eq!(parse_edid_physical_mm(&zero_edid), None);

        // One cm byte zero
        let mut one_zero = base_valid_edid();
        one_zero[21] = 50;
        one_zero[22] = 0;
        assert_eq!(parse_edid_physical_mm(&one_zero), None);
    }

    #[test]
    fn parse_edid_monitor_name_extracts_fc_descriptor() {
        let mut edid = base_valid_edid();
        // Descriptor block #2 at offset 72
        edid[72..77].copy_from_slice(&[0x00, 0x00, 0x00, 0xFC, 0x00]);
        let name = b"DELL U2723QE\n";
        edid[77..77 + name.len()].copy_from_slice(name);
        assert_eq!(
            parse_edid_monitor_name(&edid).as_deref(),
            Some("DELL U2723QE")
        );
    }

    #[test]
    fn resolve_edge_cursor_pos_computes_inset_and_clamping() {
        let displays = vec![
            DisplayDescriptor {
                id: "DISPLAY1".into(),
                name: "Primary".into(),
                x: 0,
                y: 0,
                width: 2560,
                height: 1440,
                width_mm: 597.0,
                height_mm: 336.0,
                dpi_scale: 1.5,
                is_primary: true,
            },
            DisplayDescriptor {
                id: "DISPLAY2".into(),
                name: "Secondary".into(),
                x: -1920,
                y: 100,
                width: 1920,
                height: 1080,
                width_mm: 527.0,
                height_mm: 296.0,
                dpi_scale: 1.0,
                is_primary: false,
            },
        ];

        // Primary display (index 0)
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 0, ScreenEdge::Left, 0.5),
            (4, 720)
        );
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 0, ScreenEdge::Right, 0.0),
            (2555, 0)
        );
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 0, ScreenEdge::Top, 1.0),
            (2559, 4)
        );
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 0, ScreenEdge::Bottom, 0.5),
            (1280, 1435)
        );

        // Secondary display with negative X origin (index 1)
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 1, ScreenEdge::Left, 0.0),
            (-1916, 100)
        );
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 1, ScreenEdge::Right, 1.0),
            (-5, 1179)
        );

        // Out-of-bounds display_index falls back to primary; out-of-range / NaN ratio clamped
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 99, ScreenEdge::Left, -5.0),
            (4, 0)
        );
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 99, ScreenEdge::Left, 5.0),
            (4, 1439)
        );
        assert_eq!(
            resolve_edge_cursor_pos(&displays, 0, ScreenEdge::Left, f32::NAN),
            (4, 720)
        );

        // Empty slice safely returns (0, 0)
        assert_eq!(resolve_edge_cursor_pos(&[], 0, ScreenEdge::Left, 0.5), (0, 0));
    }

    #[test]
    fn enumerate_displays_returns_at_least_one_valid_display() {
        let displays = enumerate_displays();
        assert!(!displays.is_empty());
        for d in &displays {
            assert!(d.width > 0);
            assert!(d.height > 0);
            assert!(d.width_mm > 0.0);
            assert!(d.height_mm > 0.0);
            assert!(d.dpi_scale > 0.0);
        }
    }
}
