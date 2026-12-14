#![deny(unused_must_use)]

//! Persistent local user preferences for the Windows `btScreen` desktop agent.
//!
//! Stored as JSON under `dirs::config_dir()/btScreen/preferences.json` alongside
//! `paired_hosts.json`. Never logs or persists any user keystrokes or clipboard content.

use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

/// Vertical scroll direction mode when controlling a phone over BLE HID (`0x1812`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, Default)]
#[serde(rename_all = "snake_case")]
pub enum PhoneScrollDirection {
    /// Default: matches the Windows host's live touchpad/wheel vertical scroll direction.
    #[default]
    FollowHost,
    /// Inverted relative to the Windows host (for reversed preference, iOS Natural Scrolling OFF,
    /// or Android phones that expect uninverted HID wheel deltas).
    Inverted,
}

impl PhoneScrollDirection {
    /// Encodes this setting as a compact `u8` suitable for lock-free `AtomicU8` storage.
    pub const fn to_u8(self) -> u8 {
        match self {
            Self::FollowHost => 0,
            Self::Inverted => 1,
        }
    }

    /// Decodes a `u8` loaded from an `AtomicU8` back into a `PhoneScrollDirection`,
    /// safely defaulting unknown values to `FollowHost`.
    pub const fn from_u8(value: u8) -> Self {
        match value {
            1 => Self::Inverted,
            _ => Self::FollowHost,
        }
    }

    /// Converts the UI boolean (`true` = follow Windows host, `false` = inverted) to the enum.
    pub const fn from_follow_host(follow_host: bool) -> Self {
        if follow_host {
            Self::FollowHost
        } else {
            Self::Inverted
        }
    }

    /// Returns `true` when phone vertical scrolling follows the Windows host direction.
    pub const fn is_follow_host(self) -> bool {
        matches!(self, Self::FollowHost)
    }
}

/// Maps a captured Windows vertical scroll notch delta (`WM_MOUSEWHEEL / WHEEL_DELTA`)
/// into the vertical BLE HID Mouse Wheel (`Usage 0x38`) value sent to a connected phone.
///
/// - On Windows, `v < 0` moves content UP (scrolling down the page) and `v > 0` moves content DOWN.
/// - On iOS/iPadOS (Natural Scrolling ON by default), positive HID wheel moves content UP and
///   negative HID wheel moves content DOWN.
/// - Under `FollowHost`, negating `v` makes phone content move in the same direction as the
///   Windows host's live touchpad/wheel setting; under `Inverted`, `v` is passed through unchanged.
pub const fn map_phone_wheel_v(v: i16, direction: PhoneScrollDirection) -> i16 {
    match direction {
        PhoneScrollDirection::FollowHost => v.saturating_neg(),
        PhoneScrollDirection::Inverted => v,
    }
}

/// Persistent user preferences stored at `dirs::config_dir()/btScreen/preferences.json`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, Default)]
pub struct UserPreferences {
    #[serde(default)]
    pub phone_scroll_direction: PhoneScrollDirection,
}

impl UserPreferences {
    /// Returns the default config path `dirs::config_dir()/btScreen/preferences.json`.
    pub fn default_path() -> PathBuf {
        dirs::config_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("btScreen")
            .join("preferences.json")
    }

    /// Loads preferences from the default path, gracefully falling back to `Default`
    /// if the file is missing, unreadable, or malformed.
    pub fn load_default() -> Self {
        Self::load_from_or_default(&Self::default_path())
    }

    /// Loads preferences from `path`, returning `Ok(Self::default())` if `path` does not exist.
    pub fn load_from(path: &Path) -> Result<Self> {
        if !path.exists() {
            return Ok(Self::default());
        }
        let text = fs::read_to_string(path)
            .with_context(|| format!("read user preferences {}", path.display()))?;
        let parsed: Self = serde_json::from_str(&text)
            .with_context(|| format!("parse user preferences {}", path.display()))?;
        Ok(parsed)
    }

    /// Loads preferences from `path`, falling back to `Self::default()` on any I/O or parse error.
    pub fn load_from_or_default(path: &Path) -> Self {
        Self::load_from(path).unwrap_or_default()
    }

    /// Saves preferences atomically to the default path.
    pub fn save_default(&self) -> Result<()> {
        self.save_to(&Self::default_path())
    }

    /// Saves preferences atomically to `path` via a sibling temporary file and rename.
    pub fn save_to(&self, path: &Path) -> Result<()> {
        let parent = match path.parent() {
            Some(p) if !p.as_os_str().is_empty() => p,
            _ => Path::new("."),
        };
        fs::create_dir_all(parent)
            .with_context(|| format!("create preferences dir {}", parent.display()))?;

        let json =
            serde_json::to_string_pretty(self).context("serialize user preferences to JSON")?;

        let file_name = path
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("preferences.json");
        let tmp_path = parent.join(format!(".{file_name}.{}.tmp", Uuid::new_v4()));

        let write_result = (|| -> Result<()> {
            let mut file = File::create(&tmp_path)
                .with_context(|| format!("create temp preferences file {}", tmp_path.display()))?;
            file.write_all(json.as_bytes())
                .with_context(|| format!("write temp preferences file {}", tmp_path.display()))?;
            file.sync_all()
                .with_context(|| format!("sync temp preferences file {}", tmp_path.display()))?;
            Ok(())
        })();

        if let Err(err) = write_result {
            let _ = fs::remove_file(&tmp_path);
            return Err(err);
        }

        if let Err(err) = fs::rename(&tmp_path, path) {
            let _ = fs::remove_file(&tmp_path);
            return Err(err).with_context(|| {
                format!(
                    "atomically replace user preferences file {}",
                    path.display()
                )
            });
        }

        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn make_temp_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("btscreen_prefs_{label}_{}", Uuid::new_v4()));
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    #[test]
    fn map_phone_wheel_v_handles_positive_negative_zero_and_i16_min() {
        // FollowHost negates with saturation
        assert_eq!(map_phone_wheel_v(1, PhoneScrollDirection::FollowHost), -1);
        assert_eq!(map_phone_wheel_v(5, PhoneScrollDirection::FollowHost), -5);
        assert_eq!(map_phone_wheel_v(-1, PhoneScrollDirection::FollowHost), 1);
        assert_eq!(map_phone_wheel_v(-5, PhoneScrollDirection::FollowHost), 5);
        assert_eq!(map_phone_wheel_v(0, PhoneScrollDirection::FollowHost), 0);
        assert_eq!(
            map_phone_wheel_v(i16::MAX, PhoneScrollDirection::FollowHost),
            -i16::MAX
        );
        assert_eq!(
            map_phone_wheel_v(i16::MIN, PhoneScrollDirection::FollowHost),
            i16::MAX
        );

        // Inverted passes through unchanged
        assert_eq!(map_phone_wheel_v(1, PhoneScrollDirection::Inverted), 1);
        assert_eq!(map_phone_wheel_v(5, PhoneScrollDirection::Inverted), 5);
        assert_eq!(map_phone_wheel_v(-1, PhoneScrollDirection::Inverted), -1);
        assert_eq!(map_phone_wheel_v(-5, PhoneScrollDirection::Inverted), -5);
        assert_eq!(map_phone_wheel_v(0, PhoneScrollDirection::Inverted), 0);
        assert_eq!(
            map_phone_wheel_v(i16::MAX, PhoneScrollDirection::Inverted),
            i16::MAX
        );
        assert_eq!(
            map_phone_wheel_v(i16::MIN, PhoneScrollDirection::Inverted),
            i16::MIN
        );
    }

    #[test]
    fn phone_scroll_direction_atomic_and_bool_helpers_roundtrip() {
        assert_eq!(
            PhoneScrollDirection::default(),
            PhoneScrollDirection::FollowHost
        );
        assert_eq!(PhoneScrollDirection::FollowHost.to_u8(), 0);
        assert_eq!(PhoneScrollDirection::Inverted.to_u8(), 1);
        assert_eq!(
            PhoneScrollDirection::from_u8(0),
            PhoneScrollDirection::FollowHost
        );
        assert_eq!(
            PhoneScrollDirection::from_u8(1),
            PhoneScrollDirection::Inverted
        );
        assert_eq!(
            PhoneScrollDirection::from_u8(99),
            PhoneScrollDirection::FollowHost
        );

        assert!(PhoneScrollDirection::FollowHost.is_follow_host());
        assert!(!PhoneScrollDirection::Inverted.is_follow_host());
        assert_eq!(
            PhoneScrollDirection::from_follow_host(true),
            PhoneScrollDirection::FollowHost
        );
        assert_eq!(
            PhoneScrollDirection::from_follow_host(false),
            PhoneScrollDirection::Inverted
        );
    }

    #[test]
    fn user_preferences_default_and_legacy_empty_json_migration() {
        let def = UserPreferences::default();
        assert_eq!(def.phone_scroll_direction, PhoneScrollDirection::FollowHost);

        let from_empty: UserPreferences =
            serde_json::from_str("{}").expect("empty JSON should deserialize with defaults");
        assert_eq!(
            from_empty.phone_scroll_direction,
            PhoneScrollDirection::FollowHost
        );

        let from_unknown_fields: UserPreferences =
            serde_json::from_str(r#"{"legacy_or_future_flag": true}"#)
                .expect("unknown keys should be ignored cleanly");
        assert_eq!(
            from_unknown_fields.phone_scroll_direction,
            PhoneScrollDirection::FollowHost
        );

        let from_inverted: UserPreferences =
            serde_json::from_str(r#"{"phone_scroll_direction": "inverted"}"#)
                .expect("snake_case inverted should deserialize");
        assert_eq!(
            from_inverted.phone_scroll_direction,
            PhoneScrollDirection::Inverted
        );

        let serialized = serde_json::to_string(&from_inverted).expect("serialize");
        assert!(serialized.contains("\"inverted\""));
    }

    #[test]
    fn user_preferences_save_load_roundtrip_and_graceful_fallback() {
        let temp_dir = make_temp_dir("roundtrip");
        let prefs_path = temp_dir.join("nested").join("preferences.json");

        // Missing file -> defaults
        assert_eq!(
            UserPreferences::load_from(&prefs_path).expect("missing file defaults"),
            UserPreferences::default()
        );
        assert_eq!(
            UserPreferences::load_from_or_default(&prefs_path),
            UserPreferences::default()
        );

        // Save Inverted & reload
        let prefs_inv = UserPreferences {
            phone_scroll_direction: PhoneScrollDirection::Inverted,
        };
        prefs_inv.save_to(&prefs_path).expect("save inverted");
        let loaded_inv = UserPreferences::load_from(&prefs_path).expect("load inverted");
        assert_eq!(loaded_inv, prefs_inv);

        // Overwrite atomically with FollowHost & reload
        let prefs_follow = UserPreferences {
            phone_scroll_direction: PhoneScrollDirection::FollowHost,
        };
        prefs_follow
            .save_to(&prefs_path)
            .expect("overwrite follow_host");
        let loaded_follow = UserPreferences::load_from(&prefs_path).expect("load follow_host");
        assert_eq!(loaded_follow, prefs_follow);

        // Verify no leftover .tmp files in directory
        let remaining_entries: Vec<String> = fs::read_dir(prefs_path.parent().unwrap())
            .expect("read_dir")
            .filter_map(|e| e.ok())
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(remaining_entries, vec!["preferences.json".to_string()]);

        // Corrupt JSON -> load_from fails, load_from_or_default gracefully falls back
        fs::write(&prefs_path, "{ not valid json").expect("write corrupt file");
        assert!(UserPreferences::load_from(&prefs_path).is_err());
        assert_eq!(
            UserPreferences::load_from_or_default(&prefs_path),
            UserPreferences::default()
        );

        let _ = fs::remove_dir_all(&temp_dir);
    }
}
