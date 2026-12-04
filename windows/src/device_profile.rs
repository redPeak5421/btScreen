#![deny(unused_must_use)]

//! Automatic remote device platform & physical screen-dimension inference.
//!
//! Eliminates manual OS / screen-size pickers by deriving the remote platform
//! (`Windows`, `macOS`, `iOS`, `Android`, or `Placeholder`) and physical screen
//! dimensions (`mm`) automatically from:
//! 1. Live wire-protocol EDID dimensions (when reported by a LAN peer),
//! 2. Explicit peer OS hints (`PeerHello.os`),
//! 3. Device name / model keywords, and
//! 4. Bluetooth Class of Device (CoD) & BLE GAP Appearance values.

/// Detected operating-system family for a remote peer or previewed Bluetooth device.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DetectedPlatform {
    Placeholder,
    Windows,
    MacOs,
    Ios,
    Android,
}

impl DetectedPlatform {
    /// Maps the detected platform to the integer discriminant expected by Slint
    /// `DisplayCanvasCard.remote-os-kind` (`0=Placeholder, 1=Windows, 2=MacOs, 3=Ios, 4=Android`).
    pub const fn slint_os_kind(self) -> i32 {
        match self {
            Self::Placeholder => 0,
            Self::Windows => 1,
            Self::MacOs => 2,
            Self::Ios => 3,
            Self::Android => 4,
        }
    }

    /// Short user-facing display label for this platform.
    pub const fn label(self) -> &'static str {
        match self {
            Self::Placeholder => "待连接设备",
            Self::Windows => "Windows",
            Self::MacOs => "macOS",
            Self::Ios => "iOS",
            Self::Android => "Android",
        }
    }
}

/// Automatically inferred platform, form-factor, display label, and physical
/// dimensions (`mm`) for rendering the peer silhouette on the multi-screen canvas
/// and deciding whether Apple `⌘ Command` shortcut translation applies.
#[derive(Debug, Clone, PartialEq)]
pub struct ResolvedDeviceProfile {
    pub platform: DetectedPlatform,
    pub is_tablet: bool,
    pub model_label: String,
    pub width_mm: f64,
    pub height_mm: f64,
    pub uses_live_edid: bool,
}

impl ResolvedDeviceProfile {
    /// Default neutral placeholder shown before any remote device is connected or selected.
    pub fn placeholder() -> Self {
        Self {
            platform: DetectedPlatform::Placeholder,
            is_tablet: false,
            model_label: "连接后自动匹配".to_string(),
            width_mm: 345.0,
            height_mm: 216.0,
            uses_live_edid: false,
        }
    }

    /// Returns `true` when the remote device uses Apple `⌘ Command` shortcuts
    /// (`iOS` / `iPadOS` / `macOS`) so Windows `Ctrl+C/V/A/Z` should translate to `⌘`.
    pub const fn uses_apple_cmd_shortcuts(&self) -> bool {
        matches!(self.platform, DetectedPlatform::Ios | DetectedPlatform::MacOs)
    }
}

impl Default for ResolvedDeviceProfile {
    fn default() -> Self {
        Self::placeholder()
    }
}

/// Returns `true` if `haystack` contains `needle` starting at a non-ASCII-alphabetic boundary
/// (so `"ios"` matches `"My iOS"`, `"iOS设备"`, `"ios-18"`, but NOT `"bios"` or `"studios"`).
fn contains_word_start(haystack: &str, needle: &str) -> bool {
    let bytes = haystack.as_bytes();
    let mut search_from = 0;
    while let Some(rel) = haystack[search_from..].find(needle) {
        let idx = search_from + rel;
        let ok_before = idx == 0 || !bytes[idx - 1].is_ascii_alphabetic();
        if ok_before {
            return true;
        }
        search_from = idx + needle.len();
    }
    false
}

/// Returns `true` if `haystack` contains `needle` as a standalone token bounded on both sides
/// by non-ASCII-alphanumeric characters (or string edges).
fn contains_token(haystack: &str, needle: &str) -> bool {
    let bytes = haystack.as_bytes();
    let mut search_from = 0;
    while let Some(rel) = haystack[search_from..].find(needle) {
        let idx = search_from + rel;
        let end = idx + needle.len();
        let ok_before = idx == 0 || !bytes[idx - 1].is_ascii_alphanumeric();
        let ok_after = end == bytes.len() || !bytes[end].is_ascii_alphanumeric();
        if ok_before && ok_after {
            return true;
        }
        search_from = idx + 1;
    }
    false
}

fn detect_platform_from_os_hint(os_hint: &str) -> Option<DetectedPlatform> {
    let lower = os_hint.trim().to_ascii_lowercase();
    if lower.is_empty() {
        return None;
    }
    if lower.contains("ipados") || contains_word_start(&lower, "ios") || lower.contains("iphone") || lower.contains("ipad") {
        return Some(DetectedPlatform::Ios);
    }
    if lower.contains("android") || lower.contains("harmony") {
        return Some(DetectedPlatform::Android);
    }
    if lower.contains("macos")
        || lower.contains("darwin")
        || lower.contains("mac os")
        || lower.contains("osx")
        || lower == "mac"
    {
        return Some(DetectedPlatform::MacOs);
    }
    if lower.contains("windows") || lower.contains("win32") || lower.contains("win64") || lower == "win" {
        return Some(DetectedPlatform::Windows);
    }
    None
}

fn detect_platform_from_name(name_lower: &str) -> Option<DetectedPlatform> {
    if name_lower.is_empty() {
        return None;
    }

    // 1. iOS / iPadOS
    if name_lower.contains("ipad")
        || name_lower.contains("iphone")
        || name_lower.contains("ipod")
        || contains_word_start(name_lower, "ios")
    {
        return Some(DetectedPlatform::Ios);
    }

    // 2. macOS
    if name_lower.contains("macbook")
        || name_lower.contains("imac")
        || name_lower.contains("mac mini")
        || name_lower.contains("mac studio")
        || name_lower.contains("mac pro")
        || name_lower.contains("studio display")
        || name_lower.contains("macos")
    {
        return Some(DetectedPlatform::MacOs);
    }

    // 3. Android
    if name_lower.contains("galaxy")
        || name_lower.contains("pixel")
        || name_lower.contains("xiaomi")
        || name_lower.contains("redmi")
        || contains_word_start(name_lower, "mi ")
        || name_lower.contains("huawei")
        || name_lower.contains("honor")
        || name_lower.contains("oppo")
        || name_lower.contains("oneplus")
        || name_lower.contains("vivo")
        || name_lower.contains("iqoo")
        || name_lower.contains("nothing")
        || name_lower.contains("matepad")
        || name_lower.contains("android")
    {
        return Some(DetectedPlatform::Android);
    }

    // 4. Windows
    if name_lower.contains("windows")
        || name_lower.contains("surface")
        || name_lower.contains("thinkpad")
        || name_lower.contains("legion")
        || contains_word_start(name_lower, "rog")
        || name_lower.contains("desktop-")
        || name_lower.contains("laptop-")
    {
        return Some(DetectedPlatform::Windows);
    }

    None
}

fn detect_platform_from_bt_metadata(
    bt_cod: Option<u32>,
    ble_appearance: Option<u16>,
) -> Option<DetectedPlatform> {
    if let Some(cod) = bt_cod {
        let major = (cod >> 8) & 0x1F;
        match major {
            0x01 => return Some(DetectedPlatform::Windows),
            0x02 => return Some(DetectedPlatform::Ios),
            _ => {}
        }
    }

    if let Some(appearance) = ble_appearance {
        if (0x0040..=0x007F).contains(&appearance) {
            return Some(DetectedPlatform::Ios);
        }
        if (0x0080..=0x00BF).contains(&appearance) {
            return Some(DetectedPlatform::Windows);
        }
    }

    None
}

fn is_cod_computer_handheld(bt_cod: Option<u32>) -> bool {
    let Some(cod) = bt_cod else {
        return false;
    };
    let major = (cod >> 8) & 0x1F;
    let minor = (cod >> 2) & 0x3F;
    major == 0x01 && matches!(minor, 0x04 | 0x05)
}

fn is_cod_computer_desktop(bt_cod: Option<u32>) -> bool {
    let Some(cod) = bt_cod else {
        return false;
    };
    let major = (cod >> 8) & 0x1F;
    let minor = (cod >> 2) & 0x3F;
    major == 0x01 && matches!(minor, 0x01 | 0x02)
}

/// Automatically infers the remote device's platform, form factor, model label,
/// and physical dimensions (`mm`) without requiring manual user selection.
pub fn infer_device_profile(
    name: &str,
    os_hint: &str,
    bt_cod: Option<u32>,
    ble_appearance: Option<u16>,
    live_edid_mm: Option<(f64, f64)>,
) -> ResolvedDeviceProfile {
    let name_lower = name.trim().to_ascii_lowercase();
    let hint_lower = os_hint.trim().to_ascii_lowercase();

    let platform = detect_platform_from_os_hint(os_hint)
        .or_else(|| detect_platform_from_name(&name_lower))
        .or_else(|| detect_platform_from_bt_metadata(bt_cod, ble_appearance))
        .unwrap_or(DetectedPlatform::Placeholder);

    let (is_tablet, preset_w, preset_h, preset_label) = match platform {
        DetectedPlatform::Ios => {
            if name_lower.contains("ipad pro 13")
                || name_lower.contains("ipad air 13")
                || name_lower.contains("12.9")
            {
                (true, 215.5, 281.6, "iOS · iPad Pro")
            } else if name_lower.contains("ipad mini") {
                (true, 134.8, 195.4, "iOS · iPad mini")
            } else if name_lower.contains("ipad") || hint_lower.contains("ipados") {
                (true, 178.5, 247.6, "iOS · iPad")
            } else if name_lower.contains("pro max") || name_lower.contains("plus") {
                (false, 77.6, 160.8, "iOS · iPhone")
            } else if name_lower.contains("mini") {
                (false, 64.2, 131.5, "iOS · iPhone")
            } else {
                (false, 71.5, 149.6, "iOS · iPhone")
            }
        }
        DetectedPlatform::Android => {
            let tablet = name_lower.contains("pad")
                || name_lower.contains("tablet")
                || contains_token(&name_lower, "tab")
                || is_cod_computer_handheld(bt_cod);
            if tablet {
                (true, 165.0, 254.0, "Android · 平板")
            } else if name_lower.contains("ultra") || name_lower.contains("fold") {
                (false, 78.0, 163.0, "Android")
            } else {
                (false, 75.0, 161.0, "Android")
            }
        }
        DetectedPlatform::MacOs => {
            if name_lower.contains("imac")
                || name_lower.contains("studio display")
                || name_lower.contains("27")
            {
                (false, 597.0, 336.0, "macOS · 桌面")
            } else if name_lower.contains("mac mini")
                || name_lower.contains("mac studio")
                || name_lower.contains("mac pro")
            {
                (false, 531.0, 299.0, "macOS")
            } else if name_lower.contains("13")
                || name_lower.contains("14")
                || name_lower.contains("air")
            {
                (false, 312.0, 201.0, "macOS · 笔记本")
            } else {
                (false, 345.0, 223.0, "macOS")
            }
        }
        DetectedPlatform::Windows => {
            if name_lower.contains("desktop-") || is_cod_computer_desktop(bt_cod) {
                (false, 531.0, 299.0, "Windows · 台式")
            } else if name_lower.contains("surface") {
                (false, 287.0, 208.0, "Windows")
            } else {
                (false, 345.0, 216.0, "Windows")
            }
        }
        DetectedPlatform::Placeholder => (false, 345.0, 216.0, "连接后自动匹配"),
    };

    if let Some((w, h)) = live_edid_mm {
        if w.is_finite() && h.is_finite() && w > 60.0 && h > 50.0 {
            return ResolvedDeviceProfile {
                platform,
                is_tablet,
                model_label: format!("{} · {:.0}×{:.0}mm", platform.label(), w, h),
                width_mm: w,
                height_mm: h,
                uses_live_edid: true,
            };
        }
    }

    ResolvedDeviceProfile {
        platform,
        is_tablet,
        model_label: preset_label.to_string(),
        width_mm: preset_w,
        height_mm: preset_h,
        uses_live_edid: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn placeholder_when_no_hints_or_metadata() {
        let profile = infer_device_profile("", "", None, None, None);
        assert_eq!(profile.platform, DetectedPlatform::Placeholder);
        assert_eq!(profile.platform.slint_os_kind(), 0);
        assert_eq!(profile.platform.label(), "待连接设备");
        assert_eq!(profile.model_label, "连接后自动匹配");
        assert!(!profile.is_tablet);
        assert!(!profile.uses_live_edid);
        assert!(!profile.uses_apple_cmd_shortcuts());
        assert!((profile.width_mm - 345.0).abs() < 1e-6);
        assert!((profile.height_mm - 216.0).abs() < 1e-6);
    }

    #[test]
    fn os_hint_takes_highest_priority() {
        let p_mac = infer_device_profile("Workstation", "darwin", Some(0x000104), None, None);
        assert_eq!(p_mac.platform, DetectedPlatform::MacOs);
        assert_eq!(p_mac.platform.slint_os_kind(), 2);
        assert!(p_mac.uses_apple_cmd_shortcuts());

        let p_win = infer_device_profile("iPhone-Named-PC", "windows", None, None, None);
        assert_eq!(p_win.platform, DetectedPlatform::Windows);
        assert_eq!(p_win.platform.slint_os_kind(), 1);
        assert!(!p_win.uses_apple_cmd_shortcuts());

        let p_android = infer_device_profile("Unknown", "Android", None, None, None);
        assert_eq!(p_android.platform, DetectedPlatform::Android);
        assert_eq!(p_android.platform.slint_os_kind(), 4);
        assert!(!p_android.uses_apple_cmd_shortcuts());

        let p_ipados = infer_device_profile("My Tablet", "iPadOS", None, None, None);
        assert_eq!(p_ipados.platform, DetectedPlatform::Ios);
        assert!(p_ipados.is_tablet);
        assert_eq!(p_ipados.model_label, "iOS · iPad");
        assert!(p_ipados.uses_apple_cmd_shortcuts());
    }

    #[test]
    fn ios_device_presets_cover_iphone_and_ipad_sizes() {
        let pro_max = infer_device_profile("iPhone 16 Pro Max", "", None, None, None);
        assert_eq!(pro_max.platform, DetectedPlatform::Ios);
        assert!(!pro_max.is_tablet);
        assert_eq!(pro_max.model_label, "iOS · iPhone");
        assert!((pro_max.width_mm - 77.6).abs() < 1e-6);
        assert!((pro_max.height_mm - 160.8).abs() < 1e-6);

        let mini = infer_device_profile("iPhone 13 mini", "", None, None, None);
        assert!((mini.width_mm - 64.2).abs() < 1e-6);
        assert!((mini.height_mm - 131.5).abs() < 1e-6);

        let standard = infer_device_profile("Alex's iPhone", "", None, None, None);
        assert!((standard.width_mm - 71.5).abs() < 1e-6);
        assert!((standard.height_mm - 149.6).abs() < 1e-6);

        let ipad_pro_13 = infer_device_profile("iPad Pro 13-inch (M4)", "", None, None, None);
        assert!(ipad_pro_13.is_tablet);
        assert_eq!(ipad_pro_13.model_label, "iOS · iPad Pro");
        assert!((ipad_pro_13.width_mm - 215.5).abs() < 1e-6);
        assert!((ipad_pro_13.height_mm - 281.6).abs() < 1e-6);

        let ipad_mini = infer_device_profile("iPad mini 6", "", None, None, None);
        assert!(ipad_mini.is_tablet);
        assert_eq!(ipad_mini.model_label, "iOS · iPad mini");
        assert!((ipad_mini.width_mm - 134.8).abs() < 1e-6);

        let ipad = infer_device_profile("iPad Air", "", None, None, None);
        assert!(ipad.is_tablet);
        assert_eq!(ipad.model_label, "iOS · iPad");
        assert!((ipad.width_mm - 178.5).abs() < 1e-6);
    }

    #[test]
    fn android_presets_distinguish_tablet_ultra_and_standard() {
        let tab = infer_device_profile("Galaxy Tab S9", "", None, None, None);
        assert_eq!(tab.platform, DetectedPlatform::Android);
        assert!(tab.is_tablet);
        assert_eq!(tab.model_label, "Android · 平板");
        assert!((tab.width_mm - 165.0).abs() < 1e-6);

        let matepad = infer_device_profile("HUAWEI MatePad Pro", "", None, None, None);
        assert_eq!(matepad.platform, DetectedPlatform::Android);
        assert!(matepad.is_tablet);

        // CoD Computer + Handheld (major=0x01, minor=0x04 -> 0x000110) on Android
        let cod_tablet = infer_device_profile("Xiaomi Device", "", Some(0x000110), None, None);
        assert_eq!(cod_tablet.platform, DetectedPlatform::Android);
        assert!(cod_tablet.is_tablet);

        let ultra = infer_device_profile("Galaxy S24 Ultra", "", None, None, None);
        assert_eq!(ultra.platform, DetectedPlatform::Android);
        assert!(!ultra.is_tablet);
        assert!((ultra.width_mm - 78.0).abs() < 1e-6);

        let pixel = infer_device_profile("Pixel 9 Pro", "", None, None, None);
        assert_eq!(pixel.platform, DetectedPlatform::Android);
        assert!((pixel.width_mm - 75.0).abs() < 1e-6);

        let mi = infer_device_profile("Mi 14", "", None, None, None);
        assert_eq!(mi.platform, DetectedPlatform::Android);

        // Ensure "HDMI Display" does not trigger "mi " false positive
        let hdmi = infer_device_profile("HDMI Monitor", "", None, None, None);
        assert_eq!(hdmi.platform, DetectedPlatform::Placeholder);
    }

    #[test]
    fn macos_and_windows_presets_and_cod_classification() {
        let imac = infer_device_profile("Studio Display 27", "", None, None, None);
        assert_eq!(imac.platform, DetectedPlatform::MacOs);
        assert_eq!(imac.model_label, "macOS · 桌面");
        assert!((imac.width_mm - 597.0).abs() < 1e-6);

        let mba = infer_device_profile("MacBook Air", "", None, None, None);
        assert_eq!(mba.platform, DetectedPlatform::MacOs);
        assert_eq!(mba.model_label, "macOS · 笔记本");
        assert!((mba.width_mm - 312.0).abs() < 1e-6);

        let mbp16 = infer_device_profile("MacBook Pro 16", "", None, None, None);
        assert_eq!(mbp16.platform, DetectedPlatform::MacOs);
        assert!((mbp16.width_mm - 345.0).abs() < 1e-6);

        let desktop = infer_device_profile("DESKTOP-DEV01", "", None, None, None);
        assert_eq!(desktop.platform, DetectedPlatform::Windows);
        assert_eq!(desktop.model_label, "Windows · 台式");
        assert!((desktop.width_mm - 531.0).abs() < 1e-6);

        // CoD Computer Desktop (major=0x01, minor=0x01 -> 0x000104)
        let cod_desktop = infer_device_profile("Office-Box", "", Some(0x000104), None, None);
        assert_eq!(cod_desktop.platform, DetectedPlatform::Windows);
        assert_eq!(cod_desktop.model_label, "Windows · 台式");

        let surface = infer_device_profile("Surface Pro 11", "", None, None, None);
        assert_eq!(surface.platform, DetectedPlatform::Windows);
        assert!((surface.width_mm - 287.0).abs() < 1e-6);

        let laptop = infer_device_profile("ThinkPad X1", "", None, None, None);
        assert_eq!(laptop.platform, DetectedPlatform::Windows);
        assert!((laptop.width_mm - 345.0).abs() < 1e-6);
    }

    #[test]
    fn ble_appearance_and_bt_cod_fallback_for_unknown_names() {
        // Unknown phone via BLE appearance 0x0040 -> Ios default iPhone dimensions
        let ble_phone = infer_device_profile("BT-Device", "", None, Some(0x0040), None);
        assert_eq!(ble_phone.platform, DetectedPlatform::Ios);
        assert_eq!(ble_phone.model_label, "iOS · iPhone");
        assert!((ble_phone.width_mm - 71.5).abs() < 1e-6);

        // Unknown phone via CoD major=0x02 (Phone)
        let cod_phone = infer_device_profile("My Phone", "", Some(0x5A020C), None, None);
        assert_eq!(cod_phone.platform, DetectedPlatform::Ios);

        // Unknown computer via BLE appearance 0x0080 -> Windows
        let ble_pc = infer_device_profile("WorkPC", "", None, Some(0x0080), None);
        assert_eq!(ble_pc.platform, DetectedPlatform::Windows);
    }

    #[test]
    fn live_edid_overrides_preset_dimensions_when_valid() {
        let with_edid = infer_device_profile(
            "DESKTOP-WORK",
            "windows",
            None,
            None,
            Some((597.4, 336.1)),
        );
        assert_eq!(with_edid.platform, DetectedPlatform::Windows);
        assert!(with_edid.uses_live_edid);
        assert_eq!(with_edid.model_label, "Windows · 597×336mm");
        assert!((with_edid.width_mm - 597.4).abs() < 1e-6);
        assert!((with_edid.height_mm - 336.1).abs() < 1e-6);

        // Invalid/too-small EDID (e.g. 0x0 or 40x30) falls back to built-in preset
        let bad_edid = infer_device_profile(
            "MacBook Pro 14",
            "macos",
            None,
            None,
            Some((40.0, 30.0)),
        );
        assert!(!bad_edid.uses_live_edid);
        assert_eq!(bad_edid.model_label, "macOS · 笔记本");
        assert!((bad_edid.width_mm - 312.0).abs() < 1e-6);
    }
}
