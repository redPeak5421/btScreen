#![deny(unused_must_use)]

//! Local JSON persistence for Windows application settings (`%APPDATA%\btScreen\settings.json`),
//! mirroring macOS `BTScreenSettings`, `UpdateChannel`, and `WindowsInputSwitchShortcut`.
//!
//! Strictly local-only: never transmits telemetry or user input content.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};

use crate::protocol::DEFAULT_LAN_PORT;

/// Release track used when checking GitHub Releases for application updates.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "lowercase")]
pub enum UpdateChannel {
    #[default]
    Release,
    Prerelease,
}

impl UpdateChannel {
    pub const fn to_index(self) -> i32 {
        match self {
            Self::Release => 0,
            Self::Prerelease => 1,
        }
    }

    pub const fn from_index(index: i32) -> Self {
        match index {
            1 => Self::Prerelease,
            _ => Self::Release,
        }
    }

    pub const fn short_label_zh(self) -> &'static str {
        match self {
            Self::Release => "正式版",
            Self::Prerelease => "预览版",
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::Release => "正式版 (Release)",
            Self::Prerelease => "预览版 (Pre-release)",
        }
    }

    pub const fn includes_prereleases(self) -> bool {
        matches!(self, Self::Prerelease)
    }
}

/// Preferred keyboard shortcut for switching Windows IME / input language across peers.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "camelCase")]
pub enum InputSwitchShortcut {
    #[default]
    WinSpace,
    CtrlSpace,
    LeftAltShift,
}

impl InputSwitchShortcut {
    pub const fn to_index(self) -> i32 {
        match self {
            Self::WinSpace => 0,
            Self::CtrlSpace => 1,
            Self::LeftAltShift => 2,
        }
    }

    pub const fn from_index(index: i32) -> Self {
        match index {
            1 => Self::CtrlSpace,
            2 => Self::LeftAltShift,
            _ => Self::WinSpace,
        }
    }

    pub const fn display_name(self) -> &'static str {
        match self {
            Self::WinSpace => "Win + Space",
            Self::CtrlSpace => "Ctrl + Space",
            Self::LeftAltShift => "Alt + Shift",
        }
    }
}

/// Persistent user preferences for the btScreen Windows desktop application.
///
/// Every field carries `#[serde(default)]` via the struct attribute so older or partial
/// JSON files load cleanly and forward/backward schema evolution never breaks startup.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(default)]
pub struct WindowsAppSettings {
    pub enable_edge_transition: bool,
    pub minimize_on_close: bool,
    pub enable_triple_esc_exit: bool,
    pub show_floating_hud: bool,
    pub lock_local_cursor_while_capturing: bool,
    pub enable_shortcut_mapping: bool,
    pub enable_lan_server: bool,
    pub lan_port: u16,
    pub windows_input_switch_shortcut: InputSwitchShortcut,
    pub auto_check_updates_on_launch: bool,
    pub update_channel: UpdateChannel,
    pub peer_edge_index: i32,
    pub peer_offset_ratio: f32,
}

impl Default for WindowsAppSettings {
    fn default() -> Self {
        Self {
            enable_edge_transition: true,
            minimize_on_close: true,
            enable_triple_esc_exit: true,
            show_floating_hud: true,
            lock_local_cursor_while_capturing: true,
            enable_shortcut_mapping: true,
            enable_lan_server: true,
            lan_port: DEFAULT_LAN_PORT,
            windows_input_switch_shortcut: InputSwitchShortcut::WinSpace,
            auto_check_updates_on_launch: true,
            update_channel: UpdateChannel::Release,
            peer_edge_index: 1, // Right
            peer_offset_ratio: 0.5,
        }
    }
}

static ATOMIC_TMP_COUNTER: AtomicU64 = AtomicU64::new(1);

impl WindowsAppSettings {
    /// Returns the default local settings path: `%APPDATA%\btScreen\settings.json`.
    pub fn default_path() -> PathBuf {
        dirs::config_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("btScreen")
            .join("settings.json")
    }

    /// Loads settings from `%APPDATA%\btScreen\settings.json`, returning defaults if absent.
    pub fn load_default() -> Result<Self> {
        Self::load_from(&Self::default_path())
    }

    /// Loads settings from `path`, returning `Default::default()` when `path` does not exist.
    pub fn load_from(path: &Path) -> Result<Self> {
        if !path.exists() {
            return Ok(Self::default());
        }
        let raw = fs::read_to_string(path)
            .with_context(|| format!("read settings file {}", path.display()))?;
        let mut parsed: Self = serde_json::from_str(&raw)
            .with_context(|| format!("parse settings JSON {}", path.display()))?;
        parsed.sanitize();
        Ok(parsed)
    }

    /// Persists settings atomically to `%APPDATA%\btScreen\settings.json`.
    pub fn save_default(&self) -> Result<()> {
        self.save_to(&Self::default_path())
    }

    /// Persists settings atomically to `path` via temp file + rename in the same directory.
    pub fn save_to(&self, path: &Path) -> Result<()> {
        let mut sanitized = self.clone();
        sanitized.sanitize();

        let parent = path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .unwrap_or_else(|| Path::new("."));
        fs::create_dir_all(parent)
            .with_context(|| format!("create settings directory {}", parent.display()))?;

        let json = serde_json::to_string_pretty(&sanitized)
            .context("serialize WindowsAppSettings to JSON")?;

        let seq = ATOMIC_TMP_COUNTER.fetch_add(1, Ordering::Relaxed);
        let file_name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("settings.json");
        let tmp_path = parent.join(format!("{file_name}.tmp.{}.{seq}", std::process::id()));

        if let Err(err) = fs::write(&tmp_path, json.as_bytes()) {
            let _ = fs::remove_file(&tmp_path);
            return Err(err)
                .with_context(|| format!("write temporary settings file {}", tmp_path.display()));
        }

        if let Err(err) = fs::rename(&tmp_path, path) {
            let _ = fs::remove_file(&tmp_path);
            return Err(err).with_context(|| {
                format!(
                    "atomically replace settings file {} from {}",
                    path.display(),
                    tmp_path.display()
                )
            });
        }

        Ok(())
    }

    fn sanitize(&mut self) {
        if self.lan_port == 0 {
            self.lan_port = DEFAULT_LAN_PORT;
        }
        self.peer_edge_index = self.peer_edge_index.clamp(0, 3);
        if !self.peer_offset_ratio.is_finite() {
            self.peer_offset_ratio = 0.5;
        } else {
            self.peer_offset_ratio = self.peer_offset_ratio.clamp(0.0, 1.0);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    fn temp_settings_path(tag: &str) -> PathBuf {
        std::env::temp_dir()
            .join(format!("btscreen-settings-{tag}-{}", Uuid::new_v4()))
            .join("settings.json")
    }

    #[test]
    fn update_channel_and_input_shortcut_indices_and_labels() {
        assert_eq!(UpdateChannel::Release.to_index(), 0);
        assert_eq!(UpdateChannel::Prerelease.to_index(), 1);
        assert_eq!(UpdateChannel::from_index(0), UpdateChannel::Release);
        assert_eq!(UpdateChannel::from_index(1), UpdateChannel::Prerelease);
        assert_eq!(UpdateChannel::from_index(99), UpdateChannel::Release);
        assert_eq!(UpdateChannel::Release.short_label_zh(), "正式版");
        assert_eq!(UpdateChannel::Prerelease.short_label_zh(), "预览版");
        assert_eq!(UpdateChannel::Release.display_name(), "正式版 (Release)");
        assert_eq!(
            UpdateChannel::Prerelease.display_name(),
            "预览版 (Pre-release)"
        );

        assert_eq!(InputSwitchShortcut::WinSpace.to_index(), 0);
        assert_eq!(InputSwitchShortcut::CtrlSpace.to_index(), 1);
        assert_eq!(InputSwitchShortcut::LeftAltShift.to_index(), 2);
        assert_eq!(
            InputSwitchShortcut::from_index(0),
            InputSwitchShortcut::WinSpace
        );
        assert_eq!(
            InputSwitchShortcut::from_index(1),
            InputSwitchShortcut::CtrlSpace
        );
        assert_eq!(
            InputSwitchShortcut::from_index(2),
            InputSwitchShortcut::LeftAltShift
        );
        assert_eq!(
            InputSwitchShortcut::from_index(-1),
            InputSwitchShortcut::WinSpace
        );
        assert_eq!(InputSwitchShortcut::WinSpace.display_name(), "Win + Space");
        assert_eq!(
            InputSwitchShortcut::CtrlSpace.display_name(),
            "Ctrl + Space"
        );
        assert_eq!(
            InputSwitchShortcut::LeftAltShift.display_name(),
            "Alt + Shift"
        );
    }

    #[test]
    fn settings_roundtrip_and_atomic_overwrite() {
        let path = temp_settings_path("roundtrip");
        let dir = path.parent().unwrap().to_path_buf();

        // Missing file returns clean defaults
        let initial = WindowsAppSettings::load_from(&path).expect("missing file defaults");
        assert_eq!(initial, WindowsAppSettings::default());

        let mut custom = WindowsAppSettings {
            enable_edge_transition: false,
            minimize_on_close: false,
            enable_triple_esc_exit: false,
            show_floating_hud: false,
            lock_local_cursor_while_capturing: false,
            enable_shortcut_mapping: false,
            enable_lan_server: false,
            lan_port: 58300,
            windows_input_switch_shortcut: InputSwitchShortcut::LeftAltShift,
            auto_check_updates_on_launch: false,
            update_channel: UpdateChannel::Prerelease,
            peer_edge_index: 2,
            peer_offset_ratio: 0.75,
        };
        custom.save_to(&path).expect("save first time");

        let loaded = WindowsAppSettings::load_from(&path).expect("load saved");
        assert_eq!(loaded, custom);

        // Overwrite atomically
        custom.update_channel = UpdateChannel::Release;
        custom.peer_edge_index = 0;
        custom.save_to(&path).expect("atomic overwrite");
        let reloaded = WindowsAppSettings::load_from(&path).expect("reload");
        assert_eq!(reloaded, custom);

        let _ = fs::remove_dir_all(dir);
    }

    #[test]
    fn partial_and_forward_compatible_json_uses_defaults() {
        let path = temp_settings_path("partial");
        let dir = path.parent().unwrap().to_path_buf();
        fs::create_dir_all(&dir).unwrap();

        fs::write(
            &path,
            r#"{
                "update_channel": "prerelease",
                "lan_port": 0,
                "peer_edge_index": 99,
                "peer_offset_ratio": 1.8,
                "future_unknown_flag": true
            }"#,
        )
        .unwrap();

        let loaded = WindowsAppSettings::load_from(&path).expect("load partial JSON");
        assert_eq!(loaded.update_channel, UpdateChannel::Prerelease);
        assert_eq!(loaded.lan_port, DEFAULT_LAN_PORT);
        assert_eq!(loaded.peer_edge_index, 3);
        assert!((loaded.peer_offset_ratio - 1.0).abs() < 1e-6);
        assert!(loaded.enable_edge_transition);
        assert!(loaded.show_floating_hud);
        assert!(loaded.lock_local_cursor_while_capturing);

        let _ = fs::remove_dir_all(dir);
    }
}
