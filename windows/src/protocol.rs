#![deny(unused_must_use)]

//! Binary framing and message codec matching `protocol/wire_v1.md` byte-for-byte.

use std::fmt;
use std::io::{Read, Write};
use std::str::FromStr;

use anyhow::{anyhow, bail, ensure, Context, Result};
use serde::{Deserialize, Serialize};

/// Default TCP listening port for btScreen LAN hub.
pub const DEFAULT_LAN_PORT: u16 = 58221;
/// Wire protocol version defined by `protocol/wire_v1.md`.
pub const PROTOCOL_VERSION: u8 = 1;
/// Maximum allowed TCP record body length (16 MiB).
pub const MAX_RECORD_LEN: usize = 16 * 1024 * 1024;

// Handshake frame types (0x01..0x03)
pub const FRAME_CLIENT_HELLO: u8 = 0x01;
pub const FRAME_SERVER_HELLO: u8 = 0x02;
pub const FRAME_CLIENT_AUTH: u8 = 0x03;

// Control & topology frame types (0x10..0x15)
pub const FRAME_DEVICE_INFO: u8 = 0x10;
pub const FRAME_HEARTBEAT_PING: u8 = 0x11;
pub const FRAME_HEARTBEAT_PONG: u8 = 0x12;
pub const FRAME_ENTER_EDGE: u8 = 0x13;
pub const FRAME_RETURN_EDGE: u8 = 0x14;
pub const FRAME_RELEASE_ALL: u8 = 0x15;

// High-frequency HID data plane frame types (0x20..0x23)
pub const FRAME_KEYBOARD_REPORT: u8 = 0x20;
pub const FRAME_POINTER_REPORT: u8 = 0x21;
pub const FRAME_POINTER_HIGH_RES: u8 = 0x22;
pub const FRAME_CONSUMER_REPORT: u8 = 0x23;

// Clipboard & file transfer frame types (0x30..0x36)
pub const FRAME_CLIPBOARD_TICKET: u8 = 0x30;
pub const FRAME_CLIPBOARD_PULL_REQUEST: u8 = 0x31;
pub const FRAME_CLIPBOARD_CHUNK: u8 = 0x32;
pub const FRAME_CLIPBOARD_ACK: u8 = 0x33;
pub const FRAME_FILE_OFFER: u8 = 0x34;
pub const FRAME_FILE_CHUNK: u8 = 0x35;
pub const FRAME_FILE_ACK: u8 = 0x36;

/// Chunk flag indicating the final chunk in a clipboard or file stream.
pub const CHUNK_FLAG_FINAL: u8 = 0x01;

// USB HID modifier bitmask constants (Usage Page 0x07, bits 0..7)
pub const HID_MOD_LEFT_CTRL: u8 = 1 << 0;
pub const HID_MOD_LEFT_SHIFT: u8 = 1 << 1;
pub const HID_MOD_LEFT_ALT: u8 = 1 << 2;
pub const HID_MOD_LEFT_GUI: u8 = 1 << 3;
pub const HID_MOD_RIGHT_CTRL: u8 = 1 << 4;
pub const HID_MOD_RIGHT_SHIFT: u8 = 1 << 5;
pub const HID_MOD_RIGHT_ALT: u8 = 1 << 6;
pub const HID_MOD_RIGHT_GUI: u8 = 1 << 7;

// USB HID mouse button bitmask constants
pub const HID_BTN_LEFT: u8 = 1 << 0;
pub const HID_BTN_RIGHT: u8 = 1 << 1;
pub const HID_BTN_MIDDLE: u8 = 1 << 2;
pub const HID_BTN_X1: u8 = 1 << 3;
pub const HID_BTN_X2: u8 = 1 << 4;

/// Exact plaintext lengths for handshake frames.
pub const CLIENT_HELLO_LEN: usize = 67;
pub const SERVER_HELLO_PREFIX_LEN: usize = 67;
pub const SERVER_HELLO_LEN: usize = 99;
pub const CLIENT_AUTH_LEN: usize = 33;

/// Writes a single length-prefixed record (`[4B BE u32 len][body]`) and flushes.
pub fn write_record<W: Write>(writer: &mut W, body: &[u8]) -> Result<()> {
    ensure!(
        !body.is_empty() && body.len() <= MAX_RECORD_LEN,
        "record length {} out of valid range 1..={}",
        body.len(),
        MAX_RECORD_LEN
    );
    let len_be = (body.len() as u32).to_be_bytes();
    writer.write_all(&len_be).context("write record length")?;
    writer.write_all(body).context("write record body")?;
    writer.flush().context("flush record stream")?;
    Ok(())
}

/// Reads a single length-prefixed record, strictly validating `1..=MAX_RECORD_LEN`.
pub fn read_record<R: Read>(reader: &mut R) -> Result<Vec<u8>> {
    let mut len_buf = [0u8; 4];
    reader
        .read_exact(&mut len_buf)
        .context("read record length")?;
    let len = u32::from_be_bytes(len_buf) as usize;
    ensure!(
        (1..=MAX_RECORD_LEN).contains(&len),
        "invalid record length {len} (expected 1..={MAX_RECORD_LEN})"
    );
    let mut body = vec![0u8; len];
    reader
        .read_exact(&mut body)
        .context("read record body")?;
    Ok(body)
}

/// Screen edge identifier used in `EnterEdge` (`0x13`) and `ReturnEdge` (`0x14`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
#[repr(u8)]
pub enum ScreenEdge {
    Left = 0,
    Right = 1,
    Top = 2,
    Bottom = 3,
}

impl ScreenEdge {
    pub const fn to_u8(self) -> u8 {
        self as u8
    }

    pub fn from_u8(value: u8) -> Result<Self> {
        match value {
            0 => Ok(Self::Left),
            1 => Ok(Self::Right),
            2 => Ok(Self::Top),
            3 => Ok(Self::Bottom),
            other => bail!("invalid ScreenEdge byte: 0x{other:02x}"),
        }
    }

    pub const fn opposite(self) -> Self {
        match self {
            Self::Left => Self::Right,
            Self::Right => Self::Left,
            Self::Top => Self::Bottom,
            Self::Bottom => Self::Top,
        }
    }
}

impl TryFrom<u8> for ScreenEdge {
    type Error = anyhow::Error;

    fn try_from(value: u8) -> Result<Self> {
        Self::from_u8(value)
    }
}

impl From<ScreenEdge> for u8 {
    fn from(edge: ScreenEdge) -> Self {
        edge.to_u8()
    }
}

impl fmt::Display for ScreenEdge {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Left => f.write_str("left"),
            Self::Right => f.write_str("right"),
            Self::Top => f.write_str("top"),
            Self::Bottom => f.write_str("bottom"),
        }
    }
}

impl FromStr for ScreenEdge {
    type Err = anyhow::Error;

    fn from_str(s: &str) -> Result<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "left" => Ok(Self::Left),
            "right" => Ok(Self::Right),
            "top" => Ok(Self::Top),
            "bottom" => Ok(Self::Bottom),
            other => bail!("invalid screen edge '{other}' (expected left|right|top|bottom)"),
        }
    }
}

/// Physical & virtual geometry descriptor for a connected display.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DisplayDescriptor {
    pub id: String,
    pub name: String,
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub width_mm: f64,
    pub height_mm: f64,
    pub dpi_scale: f64,
    pub is_primary: bool,
}

/// JSON payload for `0x10 DeviceInfo`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DeviceInfoPayload {
    pub device_id: String,
    pub name: String,
    pub os: String,
    pub protocol_version: u8,
    pub displays: Vec<DisplayDescriptor>,
}

/// 8-byte USB HID 6-Key-Rollover keyboard report (`0x20`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub struct KeyboardReport {
    pub modifiers: u8,
    pub reserved: u8,
    pub keys: [u8; 6],
}

impl KeyboardReport {
    pub const EMPTY: Self = Self {
        modifiers: 0,
        reserved: 0,
        keys: [0; 6],
    };

    pub const fn new(modifiers: u8, keys: [u8; 6]) -> Self {
        Self {
            modifiers,
            reserved: 0,
            keys,
        }
    }

    pub const fn to_bytes(&self) -> [u8; 8] {
        [
            self.modifiers,
            self.reserved,
            self.keys[0],
            self.keys[1],
            self.keys[2],
            self.keys[3],
            self.keys[4],
            self.keys[5],
        ]
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == 8,
            "KeyboardReport payload must be 8 bytes, got {}",
            bytes.len()
        );
        Ok(Self {
            modifiers: bytes[0],
            reserved: bytes[1],
            keys: [bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7]],
        })
    }
}

/// 5-byte relative pointer + wheel report (`0x21`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub struct PointerReport {
    pub buttons: u8,
    pub dx: i8,
    pub dy: i8,
    pub wheel_v: i8,
    pub wheel_h: i8,
}

impl PointerReport {
    pub const EMPTY: Self = Self {
        buttons: 0,
        dx: 0,
        dy: 0,
        wheel_v: 0,
        wheel_h: 0,
    };

    pub const fn to_bytes(&self) -> [u8; 5] {
        [
            self.buttons,
            self.dx as u8,
            self.dy as u8,
            self.wheel_v as u8,
            self.wheel_h as u8,
        ]
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == 5,
            "PointerReport payload must be 5 bytes, got {}",
            bytes.len()
        );
        Ok(Self {
            buttons: bytes[0],
            dx: bytes[1] as i8,
            dy: bytes[2] as i8,
            wheel_v: bytes[3] as i8,
            wheel_h: bytes[4] as i8,
        })
    }
}

/// 10-byte high-resolution relative pointer + smooth scroll report (`0x22`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub struct PointerHighResReport {
    pub buttons: u8,
    pub dx: i16,
    pub dy: i16,
    pub wheel_v: i16,
    pub wheel_h: i16,
    pub flags: u8,
}

impl PointerHighResReport {
    pub const EMPTY: Self = Self {
        buttons: 0,
        dx: 0,
        dy: 0,
        wheel_v: 0,
        wheel_h: 0,
        flags: 0,
    };

    pub fn to_bytes(&self) -> [u8; 10] {
        let dx = self.dx.to_be_bytes();
        let dy = self.dy.to_be_bytes();
        let wv = self.wheel_v.to_be_bytes();
        let wh = self.wheel_h.to_be_bytes();
        [
            self.buttons,
            dx[0],
            dx[1],
            dy[0],
            dy[1],
            wv[0],
            wv[1],
            wh[0],
            wh[1],
            self.flags,
        ]
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == 10,
            "PointerHighResReport payload must be 10 bytes, got {}",
            bytes.len()
        );
        Ok(Self {
            buttons: bytes[0],
            dx: i16::from_be_bytes([bytes[1], bytes[2]]),
            dy: i16::from_be_bytes([bytes[3], bytes[4]]),
            wheel_v: i16::from_be_bytes([bytes[5], bytes[6]]),
            wheel_h: i16::from_be_bytes([bytes[7], bytes[8]]),
            flags: bytes[9],
        })
    }
}

/// 2-byte little-endian Consumer Control bitmask report (`0x23`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default, Serialize, Deserialize)]
pub struct ConsumerReport {
    pub bitmask: u16,
}

impl ConsumerReport {
    pub const EMPTY: Self = Self { bitmask: 0 };

    pub const AC_HOME: u16 = 1 << 0;
    pub const MENU: u16 = 1 << 1;
    pub const AC_SEARCH: u16 = 1 << 2;
    pub const GLOBE: u16 = 1 << 3;
    pub const AL_KEYBOARD_LAYOUT: u16 = 1 << 4;
    pub const EJECT: u16 = 1 << 5;
    pub const SNAPSHOT: u16 = 1 << 6;
    pub const PLAY_PAUSE: u16 = 1 << 7;
    pub const SCAN_NEXT: u16 = 1 << 8;
    pub const SCAN_PREV: u16 = 1 << 9;
    pub const VOLUME_UP: u16 = 1 << 10;
    pub const VOLUME_DOWN: u16 = 1 << 11;
    pub const MUTE: u16 = 1 << 12;
    pub const POWER: u16 = 1 << 13;
    pub const BRIGHTNESS_UP: u16 = 1 << 14;
    pub const BRIGHTNESS_DOWN: u16 = 1 << 15;

    pub const fn to_bytes(&self) -> [u8; 2] {
        self.bitmask.to_le_bytes()
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == 2,
            "ConsumerReport payload must be 2 bytes, got {}",
            bytes.len()
        );
        Ok(Self {
            bitmask: u16::from_le_bytes([bytes[0], bytes[1]]),
        })
    }
}

/// JSON payload for `0x30 ClipboardTicket`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardTicketPayload {
    pub ticket_id: String,
    pub mime_types: Vec<String>,
    pub byte_length: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inline_utf8: Option<String>,
}

/// JSON payload for `0x31 ClipboardPullRequest`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ClipboardPullRequestPayload {
    pub ticket_id: String,
    pub preferred_mime: String,
}

/// JSON payload for `0x34 FileOffer`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileOfferPayload {
    pub transfer_id: String,
    pub filename: String,
    pub total_bytes: u64,
    pub sha256_hex: String,
}

/// Handshake authentication mode (`ClientHello[2]`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum HandshakeMode {
    PairWithCode = 0x00,
    ReconnectWithLTK = 0x01,
}

impl HandshakeMode {
    pub const fn to_u8(self) -> u8 {
        self as u8
    }

    pub fn from_u8(value: u8) -> Result<Self> {
        match value {
            0x00 => Ok(Self::PairWithCode),
            0x01 => Ok(Self::ReconnectWithLTK),
            other => bail!("invalid HandshakeMode byte: 0x{other:02x}"),
        }
    }
}

impl fmt::Display for HandshakeMode {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::PairWithCode => f.write_str("PairWithCode"),
            Self::ReconnectWithLTK => f.write_str("ReconnectWithLTK"),
        }
    }
}

/// Handshake response status (`ServerHello[2]`).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum HandshakeStatus {
    Ok = 0x00,
    UnsupportedVersion = 0x01,
    PairingNotActive = 0x02,
    UnknownDevice = 0x03,
    RateLimited = 0x04,
}

impl HandshakeStatus {
    pub const fn to_u8(self) -> u8 {
        self as u8
    }

    pub fn from_u8(value: u8) -> Result<Self> {
        match value {
            0x00 => Ok(Self::Ok),
            0x01 => Ok(Self::UnsupportedVersion),
            0x02 => Ok(Self::PairingNotActive),
            0x03 => Ok(Self::UnknownDevice),
            0x04 => Ok(Self::RateLimited),
            other => bail!("invalid HandshakeStatus byte: 0x{other:02x}"),
        }
    }
}

impl fmt::Display for HandshakeStatus {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Ok => f.write_str("OK"),
            Self::UnsupportedVersion => f.write_str("UnsupportedVersion"),
            Self::PairingNotActive => f.write_str("PairingNotActive"),
            Self::UnknownDevice => f.write_str("UnknownDevice"),
            Self::RateLimited => f.write_str("RateLimited"),
        }
    }
}

/// Flight 1: Client -> Server (`0x01`, 67 bytes total including frame type).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClientHello {
    pub version: u8,
    pub mode: HandshakeMode,
    pub client_ephemeral_pub: [u8; 32],
    pub client_nonce: [u8; 16],
    pub client_device_id: [u8; 16],
}

impl ClientHello {
    /// Serializes the full 67-byte plaintext `ClientHello` frame (including `0x01` frame type).
    pub fn to_frame_bytes(&self) -> [u8; CLIENT_HELLO_LEN] {
        let mut out = [0u8; CLIENT_HELLO_LEN];
        out[0] = FRAME_CLIENT_HELLO;
        out[1] = self.version;
        out[2] = self.mode.to_u8();
        out[3..35].copy_from_slice(&self.client_ephemeral_pub);
        out[35..51].copy_from_slice(&self.client_nonce);
        out[51..67].copy_from_slice(&self.client_device_id);
        out
    }

    /// Parses a 67-byte plaintext `ClientHello` frame (starting with `0x01`).
    pub fn from_frame_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == CLIENT_HELLO_LEN,
            "ClientHello must be {} bytes, got {}",
            CLIENT_HELLO_LEN,
            bytes.len()
        );
        ensure!(
            bytes[0] == FRAME_CLIENT_HELLO,
            "unexpected frame type 0x{:02x} for ClientHello",
            bytes[0]
        );
        let mut client_ephemeral_pub = [0u8; 32];
        let mut client_nonce = [0u8; 16];
        let mut client_device_id = [0u8; 16];
        client_ephemeral_pub.copy_from_slice(&bytes[3..35]);
        client_nonce.copy_from_slice(&bytes[35..51]);
        client_device_id.copy_from_slice(&bytes[51..67]);
        Ok(Self {
            version: bytes[1],
            mode: HandshakeMode::from_u8(bytes[2])?,
            client_ephemeral_pub,
            client_nonce,
            client_device_id,
        })
    }
}

/// Flight 2: Server -> Client (`0x02`, 99 bytes total including frame type).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ServerHello {
    pub version: u8,
    pub status: HandshakeStatus,
    pub server_ephemeral_pub: [u8; 32],
    pub server_nonce: [u8; 16],
    pub server_device_id: [u8; 16],
    pub server_mac: [u8; 32],
}

impl ServerHello {
    /// Returns the 67-byte prefix `ServerHello[0..67]` used in the handshake MAC transcript.
    pub fn prefix_bytes(&self) -> [u8; SERVER_HELLO_PREFIX_LEN] {
        let mut out = [0u8; SERVER_HELLO_PREFIX_LEN];
        out[0] = FRAME_SERVER_HELLO;
        out[1] = self.version;
        out[2] = self.status.to_u8();
        out[3..35].copy_from_slice(&self.server_ephemeral_pub);
        out[35..51].copy_from_slice(&self.server_nonce);
        out[51..67].copy_from_slice(&self.server_device_id);
        out
    }

    /// Serializes the full 99-byte plaintext `ServerHello` frame (including `0x02` frame type).
    pub fn to_frame_bytes(&self) -> [u8; SERVER_HELLO_LEN] {
        let mut out = [0u8; SERVER_HELLO_LEN];
        out[0..67].copy_from_slice(&self.prefix_bytes());
        out[67..99].copy_from_slice(&self.server_mac);
        out
    }

    /// Parses a 99-byte plaintext `ServerHello` frame (starting with `0x02`).
    pub fn from_frame_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == SERVER_HELLO_LEN,
            "ServerHello must be {} bytes, got {}",
            SERVER_HELLO_LEN,
            bytes.len()
        );
        ensure!(
            bytes[0] == FRAME_SERVER_HELLO,
            "unexpected frame type 0x{:02x} for ServerHello",
            bytes[0]
        );
        let mut server_ephemeral_pub = [0u8; 32];
        let mut server_nonce = [0u8; 16];
        let mut server_device_id = [0u8; 16];
        let mut server_mac = [0u8; 32];
        server_ephemeral_pub.copy_from_slice(&bytes[3..35]);
        server_nonce.copy_from_slice(&bytes[35..51]);
        server_device_id.copy_from_slice(&bytes[51..67]);
        server_mac.copy_from_slice(&bytes[67..99]);
        Ok(Self {
            version: bytes[1],
            status: HandshakeStatus::from_u8(bytes[2])?,
            server_ephemeral_pub,
            server_nonce,
            server_device_id,
            server_mac,
        })
    }
}

/// Flight 3: Client -> Server (`0x03`, 33 bytes total including frame type).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ClientAuth {
    pub client_mac: [u8; 32],
}

impl ClientAuth {
    pub fn to_frame_bytes(&self) -> [u8; CLIENT_AUTH_LEN] {
        let mut out = [0u8; CLIENT_AUTH_LEN];
        out[0] = FRAME_CLIENT_AUTH;
        out[1..33].copy_from_slice(&self.client_mac);
        out
    }

    pub fn from_frame_bytes(bytes: &[u8]) -> Result<Self> {
        ensure!(
            bytes.len() == CLIENT_AUTH_LEN,
            "ClientAuth must be {} bytes, got {}",
            CLIENT_AUTH_LEN,
            bytes.len()
        );
        ensure!(
            bytes[0] == FRAME_CLIENT_AUTH,
            "unexpected frame type 0x{:02x} for ClientAuth",
            bytes[0]
        );
        let mut client_mac = [0u8; 32];
        client_mac.copy_from_slice(&bytes[1..33]);
        Ok(Self { client_mac })
    }
}

/// Complete union of all plaintext btScreen Wire Protocol v1 frames.
#[derive(Debug, Clone, PartialEq)]
pub enum WireFrame {
    // 0x01..0x03 Handshake
    ClientHello(ClientHello),
    ServerHello(ServerHello),
    ClientAuth(ClientAuth),

    // 0x10..0x15 Control & Topology
    DeviceInfo(DeviceInfoPayload),
    HeartbeatPing {
        timestamp_ms: u64,
    },
    HeartbeatPong {
        timestamp_ms: u64,
    },
    EnterEdge {
        edge: ScreenEdge,
        normalized_ratio: f32,
        display_index: u8,
    },
    ReturnEdge {
        edge: ScreenEdge,
        normalized_ratio: f32,
        display_index: u8,
    },
    ReleaseAll,

    // 0x20..0x23 High-Frequency HID Data Plane
    Keyboard(KeyboardReport),
    Pointer(PointerReport),
    PointerHighRes(PointerHighResReport),
    Consumer(ConsumerReport),

    // 0x30..0x36 Clipboard & File Transfer
    ClipboardTicket(ClipboardTicketPayload),
    ClipboardPullRequest(ClipboardPullRequestPayload),
    ClipboardChunk {
        ticket_id: [u8; 16],
        seq: u32,
        is_final: bool,
        data: Vec<u8>,
    },
    ClipboardAck {
        ticket_id: [u8; 16],
        status: u8,
    },
    FileOffer(FileOfferPayload),
    FileChunk {
        transfer_id: [u8; 16],
        seq: u32,
        is_final: bool,
        data: Vec<u8>,
    },
    FileAck {
        transfer_id: [u8; 16],
        status: u8,
    },
}

impl WireFrame {
    /// Returns the 1-byte wire frame type discriminator.
    pub const fn frame_type(&self) -> u8 {
        match self {
            Self::ClientHello(_) => FRAME_CLIENT_HELLO,
            Self::ServerHello(_) => FRAME_SERVER_HELLO,
            Self::ClientAuth(_) => FRAME_CLIENT_AUTH,
            Self::DeviceInfo(_) => FRAME_DEVICE_INFO,
            Self::HeartbeatPing { .. } => FRAME_HEARTBEAT_PING,
            Self::HeartbeatPong { .. } => FRAME_HEARTBEAT_PONG,
            Self::EnterEdge { .. } => FRAME_ENTER_EDGE,
            Self::ReturnEdge { .. } => FRAME_RETURN_EDGE,
            Self::ReleaseAll => FRAME_RELEASE_ALL,
            Self::Keyboard(_) => FRAME_KEYBOARD_REPORT,
            Self::Pointer(_) => FRAME_POINTER_REPORT,
            Self::PointerHighRes(_) => FRAME_POINTER_HIGH_RES,
            Self::Consumer(_) => FRAME_CONSUMER_REPORT,
            Self::ClipboardTicket(_) => FRAME_CLIPBOARD_TICKET,
            Self::ClipboardPullRequest(_) => FRAME_CLIPBOARD_PULL_REQUEST,
            Self::ClipboardChunk { .. } => FRAME_CLIPBOARD_CHUNK,
            Self::ClipboardAck { .. } => FRAME_CLIPBOARD_ACK,
            Self::FileOffer(_) => FRAME_FILE_OFFER,
            Self::FileChunk { .. } => FRAME_FILE_CHUNK,
            Self::FileAck { .. } => FRAME_FILE_ACK,
        }
    }

    /// Serializes this frame into `[FrameType (1B) || Payload]`.
    pub fn encode(&self) -> Vec<u8> {
        match self {
            Self::ClientHello(h) => h.to_frame_bytes().to_vec(),
            Self::ServerHello(h) => h.to_frame_bytes().to_vec(),
            Self::ClientAuth(a) => a.to_frame_bytes().to_vec(),

            Self::DeviceInfo(payload) => encode_json_frame(FRAME_DEVICE_INFO, payload),
            Self::HeartbeatPing { timestamp_ms } => {
                let mut out = Vec::with_capacity(9);
                out.push(FRAME_HEARTBEAT_PING);
                out.extend_from_slice(&timestamp_ms.to_be_bytes());
                out
            }
            Self::HeartbeatPong { timestamp_ms } => {
                let mut out = Vec::with_capacity(9);
                out.push(FRAME_HEARTBEAT_PONG);
                out.extend_from_slice(&timestamp_ms.to_be_bytes());
                out
            }
            Self::EnterEdge {
                edge,
                normalized_ratio,
                display_index,
            } => encode_edge_frame(FRAME_ENTER_EDGE, *edge, *normalized_ratio, *display_index),
            Self::ReturnEdge {
                edge,
                normalized_ratio,
                display_index,
            } => encode_edge_frame(FRAME_RETURN_EDGE, *edge, *normalized_ratio, *display_index),
            Self::ReleaseAll => vec![FRAME_RELEASE_ALL],

            Self::Keyboard(r) => {
                let mut out = Vec::with_capacity(9);
                out.push(FRAME_KEYBOARD_REPORT);
                out.extend_from_slice(&r.to_bytes());
                out
            }
            Self::Pointer(r) => {
                let mut out = Vec::with_capacity(6);
                out.push(FRAME_POINTER_REPORT);
                out.extend_from_slice(&r.to_bytes());
                out
            }
            Self::PointerHighRes(r) => {
                let mut out = Vec::with_capacity(11);
                out.push(FRAME_POINTER_HIGH_RES);
                out.extend_from_slice(&r.to_bytes());
                out
            }
            Self::Consumer(r) => {
                let mut out = Vec::with_capacity(3);
                out.push(FRAME_CONSUMER_REPORT);
                out.extend_from_slice(&r.to_bytes());
                out
            }

            Self::ClipboardTicket(payload) => encode_json_frame(FRAME_CLIPBOARD_TICKET, payload),
            Self::ClipboardPullRequest(payload) => {
                encode_json_frame(FRAME_CLIPBOARD_PULL_REQUEST, payload)
            }
            Self::ClipboardChunk {
                ticket_id,
                seq,
                is_final,
                data,
            } => encode_chunk_frame(FRAME_CLIPBOARD_CHUNK, ticket_id, *seq, *is_final, data),
            Self::ClipboardAck { ticket_id, status } => {
                encode_ack_frame(FRAME_CLIPBOARD_ACK, ticket_id, *status)
            }
            Self::FileOffer(payload) => encode_json_frame(FRAME_FILE_OFFER, payload),
            Self::FileChunk {
                transfer_id,
                seq,
                is_final,
                data,
            } => encode_chunk_frame(FRAME_FILE_CHUNK, transfer_id, *seq, *is_final, data),
            Self::FileAck {
                transfer_id,
                status,
            } => encode_ack_frame(FRAME_FILE_ACK, transfer_id, *status),
        }
    }

    /// Parses `[FrameType (1B) || Payload]` into a strongly typed `WireFrame`.
    pub fn decode(bytes: &[u8]) -> Result<Self> {
        let (&frame_type, payload) = bytes
            .split_first()
            .ok_or_else(|| anyhow!("cannot decode empty WireFrame"))?;

        match frame_type {
            FRAME_CLIENT_HELLO => Ok(Self::ClientHello(ClientHello::from_frame_bytes(bytes)?)),
            FRAME_SERVER_HELLO => Ok(Self::ServerHello(ServerHello::from_frame_bytes(bytes)?)),
            FRAME_CLIENT_AUTH => Ok(Self::ClientAuth(ClientAuth::from_frame_bytes(bytes)?)),

            FRAME_DEVICE_INFO => {
                let info: DeviceInfoPayload =
                    serde_json::from_slice(payload).context("decode DeviceInfo JSON")?;
                Ok(Self::DeviceInfo(info))
            }
            FRAME_HEARTBEAT_PING => {
                ensure!(
                    payload.len() == 8,
                    "HeartbeatPing payload must be 8 bytes, got {}",
                    payload.len()
                );
                let ts = u64::from_be_bytes(payload.try_into().expect("checked len 8"));
                Ok(Self::HeartbeatPing { timestamp_ms: ts })
            }
            FRAME_HEARTBEAT_PONG => {
                ensure!(
                    payload.len() == 8,
                    "HeartbeatPong payload must be 8 bytes, got {}",
                    payload.len()
                );
                let ts = u64::from_be_bytes(payload.try_into().expect("checked len 8"));
                Ok(Self::HeartbeatPong { timestamp_ms: ts })
            }
            FRAME_ENTER_EDGE => {
                let (edge, normalized_ratio, display_index) = decode_edge_payload(payload)?;
                Ok(Self::EnterEdge {
                    edge,
                    normalized_ratio,
                    display_index,
                })
            }
            FRAME_RETURN_EDGE => {
                let (edge, normalized_ratio, display_index) = decode_edge_payload(payload)?;
                Ok(Self::ReturnEdge {
                    edge,
                    normalized_ratio,
                    display_index,
                })
            }
            FRAME_RELEASE_ALL => {
                ensure!(
                    payload.is_empty(),
                    "ReleaseAll payload must be empty, got {} bytes",
                    payload.len()
                );
                Ok(Self::ReleaseAll)
            }

            FRAME_KEYBOARD_REPORT => Ok(Self::Keyboard(KeyboardReport::from_bytes(payload)?)),
            FRAME_POINTER_REPORT => Ok(Self::Pointer(PointerReport::from_bytes(payload)?)),
            FRAME_POINTER_HIGH_RES => {
                Ok(Self::PointerHighRes(PointerHighResReport::from_bytes(payload)?))
            }
            FRAME_CONSUMER_REPORT => Ok(Self::Consumer(ConsumerReport::from_bytes(payload)?)),

            FRAME_CLIPBOARD_TICKET => {
                let ticket: ClipboardTicketPayload =
                    serde_json::from_slice(payload).context("decode ClipboardTicket JSON")?;
                Ok(Self::ClipboardTicket(ticket))
            }
            FRAME_CLIPBOARD_PULL_REQUEST => {
                let req: ClipboardPullRequestPayload =
                    serde_json::from_slice(payload).context("decode ClipboardPullRequest JSON")?;
                Ok(Self::ClipboardPullRequest(req))
            }
            FRAME_CLIPBOARD_CHUNK => {
                let (ticket_id, seq, is_final, data) = decode_chunk_payload(payload)?;
                Ok(Self::ClipboardChunk {
                    ticket_id,
                    seq,
                    is_final,
                    data,
                })
            }
            FRAME_CLIPBOARD_ACK => {
                let (ticket_id, status) = decode_ack_payload(payload)?;
                Ok(Self::ClipboardAck { ticket_id, status })
            }
            FRAME_FILE_OFFER => {
                let offer: FileOfferPayload =
                    serde_json::from_slice(payload).context("decode FileOffer JSON")?;
                Ok(Self::FileOffer(offer))
            }
            FRAME_FILE_CHUNK => {
                let (transfer_id, seq, is_final, data) = decode_chunk_payload(payload)?;
                Ok(Self::FileChunk {
                    transfer_id,
                    seq,
                    is_final,
                    data,
                })
            }
            FRAME_FILE_ACK => {
                let (transfer_id, status) = decode_ack_payload(payload)?;
                Ok(Self::FileAck {
                    transfer_id,
                    status,
                })
            }
            other => bail!("unknown WireFrame type: 0x{other:02x}"),
        }
    }
}

fn encode_json_frame<T: Serialize>(frame_type: u8, payload: &T) -> Vec<u8> {
    let json = serde_json::to_vec(payload).expect("protocol JSON payload serialization failed");
    let mut out = Vec::with_capacity(1 + json.len());
    out.push(frame_type);
    out.extend_from_slice(&json);
    out
}

fn encode_edge_frame(
    frame_type: u8,
    edge: ScreenEdge,
    normalized_ratio: f32,
    display_index: u8,
) -> Vec<u8> {
    let mut out = Vec::with_capacity(7);
    out.push(frame_type);
    out.push(edge.to_u8());
    out.extend_from_slice(&normalized_ratio.to_be_bytes());
    out.push(display_index);
    out
}

fn decode_edge_payload(payload: &[u8]) -> Result<(ScreenEdge, f32, u8)> {
    ensure!(
        payload.len() == 6,
        "edge payload must be 6 bytes, got {}",
        payload.len()
    );
    let edge = ScreenEdge::from_u8(payload[0])?;
    let ratio = f32::from_be_bytes([payload[1], payload[2], payload[3], payload[4]]);
    ensure!(
        ratio.is_finite(),
        "edge normalized_ratio must be finite, got {ratio}"
    );
    let display_index = payload[5];
    Ok((edge, ratio, display_index))
}

fn encode_chunk_frame(
    frame_type: u8,
    id: &[u8; 16],
    seq: u32,
    is_final: bool,
    data: &[u8],
) -> Vec<u8> {
    let mut out = Vec::with_capacity(1 + 16 + 4 + 1 + data.len());
    out.push(frame_type);
    out.extend_from_slice(id);
    out.extend_from_slice(&seq.to_be_bytes());
    out.push(if is_final { CHUNK_FLAG_FINAL } else { 0x00 });
    out.extend_from_slice(data);
    out
}

fn decode_chunk_payload(payload: &[u8]) -> Result<([u8; 16], u32, bool, Vec<u8>)> {
    ensure!(
        payload.len() >= 21,
        "chunk payload must be at least 21 bytes, got {}",
        payload.len()
    );
    let mut id = [0u8; 16];
    id.copy_from_slice(&payload[0..16]);
    let seq = u32::from_be_bytes([payload[16], payload[17], payload[18], payload[19]]);
    let is_final = (payload[20] & CHUNK_FLAG_FINAL) != 0;
    let data = payload[21..].to_vec();
    Ok((id, seq, is_final, data))
}

fn encode_ack_frame(frame_type: u8, id: &[u8; 16], status: u8) -> Vec<u8> {
    let mut out = Vec::with_capacity(18);
    out.push(frame_type);
    out.extend_from_slice(id);
    out.push(status);
    out
}

fn decode_ack_payload(payload: &[u8]) -> Result<([u8; 16], u8)> {
    ensure!(
        payload.len() == 17,
        "ack payload must be 17 bytes, got {}",
        payload.len()
    );
    let mut id = [0u8; 16];
    id.copy_from_slice(&payload[0..16]);
    Ok((id, payload[16]))
}
