#![deny(unused_must_use)]

//! btScreen Windows 10/11 LAN Companion Agent library.
//!
//! Implements the btScreen Wire Protocol v1 (`protocol/wire_v1.md`),
//! X25519 + HKDF-SHA256 + HMAC-SHA256 + ChaCha20-Poly1305 encrypted transport,
//! USB HID Usage Page `0x07` <-> Windows PS/2 Set-1 scancode mapping,
//! lightweight mDNS discovery, Win32 display/EDID topology, low-latency input
//! injection/capture, clipboard & file transfer, and system tray integration.

pub mod ble_hid_peripheral;
pub mod bluetooth_enum;
pub mod capture_hud;
pub mod clipboard;
pub mod crypto;
pub mod device_profile;
pub mod discovery;
pub mod display_edid;
pub mod drag_drop;
pub mod input_capture;
pub mod input_inject;
pub mod peer_server;
pub mod protocol;
pub mod scancode;
pub mod session;
pub mod settings;
pub mod startup;
pub mod tray;
pub mod updater;
pub mod window_chrome;
