use std::path::{Path, PathBuf};
use std::process::Command;

fn parse_numeric_version(raw: &str) -> (u16, u16, u16, u16) {
    let core = raw.split(['-', '+']).next().unwrap_or("1.4.0");
    let mut parts = core
        .split('.')
        .filter_map(|p| p.trim().parse::<u16>().ok());
    let major = parts.next().unwrap_or(1);
    let minor = parts.next().unwrap_or(4);
    let patch = parts.next().unwrap_or(0);
    let build = parts.next().unwrap_or(0);
    (major, minor, patch, build)
}

fn find_rc_exe() -> Option<PathBuf> {
    if let Ok(path_var) = std::env::var("PATH") {
        for dir in std::env::split_paths(&path_var) {
            let candidate = dir.join("rc.exe");
            if candidate.is_file() {
                return Some(candidate);
            }
        }
    }

    let kits_roots = [
        PathBuf::from(r"C:\Program Files (x86)\Windows Kits\10\bin"),
        PathBuf::from(r"C:\Program Files\Windows Kits\10\bin"),
    ];
    let arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_else(|_| "x86_64".to_string());
    let sdk_arch = match arch.as_str() {
        "aarch64" => "arm64",
        "x86" => "x86",
        _ => "x64",
    };

    for root in &kits_roots {
        if let Ok(entries) = std::fs::read_dir(root) {
            let mut versions: Vec<PathBuf> = entries
                .filter_map(|e| e.ok().map(|entry| entry.path()))
                .filter(|p| p.is_dir())
                .collect();
            versions.sort();
            for ver_dir in versions.into_iter().rev() {
                let candidate = ver_dir.join(sdk_arch).join("rc.exe");
                if candidate.is_file() {
                    return Some(candidate);
                }
            }
        }
        let direct = root.join(sdk_arch).join("rc.exe");
        if direct.is_file() {
            return Some(direct);
        }
    }

    None
}

fn compile_win32_resources(out_dir: &Path, manifest_dir: &Path, pkg_version: &str) {
    let icon_path = manifest_dir.join("assets").join("btScreen.ico");
    if !icon_path.is_file() {
        println!(
            "cargo:warning=windows/assets/btScreen.ico not found; skipping Win32 icon/version resource embedding"
        );
        return;
    }

    let Some(rc_exe) = find_rc_exe() else {
        println!(
            "cargo:warning=Windows SDK rc.exe not found; skipping Win32 icon/version resource embedding"
        );
        return;
    };

    let (maj, min, pat, bld) = parse_numeric_version(pkg_version);
    let icon_rc_path = icon_path.to_string_lossy().replace('\\', "/");

    // Raw Win32 RC script (requires zero external #include headers so rc.exe runs cleanly
    // regardless of INCLUDE environment setup, and omits RT_MANIFEST to avoid CVT1100
    // conflicts with /MANIFEST:EMBED below).
    let rc_content = format!(
        r#"1 ICON "{icon_rc_path}"

1 VERSIONINFO
FILEVERSION {maj},{min},{pat},{bld}
PRODUCTVERSION {maj},{min},{pat},{bld}
FILEFLAGSMASK 0x3fL
FILEFLAGS 0x0L
FILEOS 0x00040004L
FILETYPE 0x00000001L
FILESUBTYPE 0x00000000L
BEGIN
    BLOCK "StringFileInfo"
    BEGIN
        BLOCK "040904B0"
        BEGIN
            VALUE "CompanyName", "btScreen"
            VALUE "FileDescription", "btScreen - Cross-Screen Keyboard, Mouse & Transfer"
            VALUE "FileVersion", "{pkg_version}"
            VALUE "InternalName", "btScreen"
            VALUE "LegalCopyright", "MIT License"
            VALUE "OriginalFilename", "btScreen.exe"
            VALUE "ProductName", "btScreen"
            VALUE "ProductVersion", "{pkg_version}"
        END
    END
    BLOCK "VarFileInfo"
    BEGIN
        VALUE "Translation", 0x0409, 1200
    END
END
"#
    );

    let rc_path = out_dir.join("btScreen.rc");
    let res_path = out_dir.join("btScreen.res");
    std::fs::write(&rc_path, rc_content).expect("failed to write btScreen.rc");

    let status = Command::new(&rc_exe)
        .arg("/nologo")
        .arg("/fo")
        .arg(&res_path)
        .arg(&rc_path)
        .status()
        .expect("failed to invoke Windows SDK rc.exe");

    assert!(
        status.success(),
        "rc.exe failed to compile {} (exit: {:?})",
        rc_path.display(),
        status.code()
    );

    println!(
        "cargo:rustc-link-arg-bin=btScreen-WinAgent={}",
        res_path.display()
    );
}

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=assets/btScreen.ico");
    println!("cargo:rerun-if-changed=ui/app.slint");
    println!("cargo:rerun-if-changed=ui/theme.slint");
    println!("cargo:rerun-if-changed=ui/display_canvas.slint");
    println!("cargo:rerun-if-changed=ui/pages.slint");

    // Compile declarative Slint GUI with native Windows 11 Fluent style (auto light/dark).
    let config = slint_build::CompilerConfiguration::new().with_style("fluent".into());
    slint_build::compile_with_config("ui/app.slint", config)
        .expect("failed to compile windows/ui/app.slint");

    let target_os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let target_env = std::env::var("CARGO_CFG_TARGET_ENV").unwrap_or_default();
    if target_os == "windows" && target_env == "msvc" {
        let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR not set"));
        let manifest_dir =
            PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR not set"));
        let pkg_version = std::env::var("CARGO_PKG_VERSION").unwrap_or_else(|_| "1.4.0".into());

        // 1. Embed crisp multi-resolution app icon (ID 1) and Win32 VERSIONINFO metadata
        compile_win32_resources(&out_dir, &manifest_dir, &pkg_version);

        // 2. Embed Per-Monitor DPI Awareness v2 manifest linker flag on MSVC so
        // EnumDisplayMonitors / GetCursorPos / SetCursorPos report true physical coordinates.
        let (maj, min, pat, bld) = parse_numeric_version(&pkg_version);
        let manifest = format!(
            r#"<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
  <assemblyIdentity version="{maj}.{min}.{pat}.{bld}" processorArchitecture="*" name="com.btscreen.winagent" type="win32"/>
  <description>btScreen Windows Companion</description>
  <application xmlns="urn:schemas-microsoft-com:asm.v3">
    <windowsSettings>
      <dpiAware xmlns="http://schemas.microsoft.com/SMI/2005/WindowsSettings">true/pm</dpiAware>
      <dpiAwareness xmlns="http://schemas.microsoft.com/SMI/2016/WindowsSettings">PerMonitorV2, PerMonitor</dpiAwareness>
    </windowsSettings>
  </application>
</assembly>"#
        );
        let manifest_path = out_dir.join("btScreen-WinAgent.exe.manifest");
        std::fs::write(&manifest_path, manifest).expect("failed to write manifest");
        println!("cargo:rustc-link-arg-bin=btScreen-WinAgent=/MANIFEST:EMBED");
        println!(
            "cargo:rustc-link-arg-bin=btScreen-WinAgent=/MANIFESTINPUT:{}",
            manifest_path.display()
        );
    }
}
