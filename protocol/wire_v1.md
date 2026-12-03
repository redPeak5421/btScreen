# btScreen Wire Protocol v1 Specification

> **Status**: Implemented (Shared single source of truth for `macos/Sources/BTScreenLAN` and `windows/src/protocol.rs` + `windows/src/crypto.rs`)
> **Transport**: TCP (`TCP_NODELAY = true`, TCP keepalive enabled), mDNS service type `_btscreen._tcp` (default port `58221`, configurable / dynamic fallback).

---

## 1. Record Framing

Every message on the TCP stream (both during the 3-flight handshake and throughout the encrypted session) is length-prefixed:

```text
+---------------------------+----------------------------------------+
|  Length (4 bytes, BE u32) |  Record Body (Length bytes)            |
+---------------------------+----------------------------------------+
```

- **Maximum Record Length**: `16_777_216` bytes (`16 MiB`). Any frame with `Length == 0` or `Length > 16 MiB` MUST immediately close the connection.
- **Plaintext Frame Format** (inside handshake records, or decrypted from encrypted records):

```text
+-------------------------+------------------------------------------+
| FrameType (1 byte, u8)  | Payload (0..N bytes)                     |
+-------------------------+------------------------------------------+
```

---

## 2. Pairing & Session Key Agreement (Zero-PKI, Pure CryptoKit ↔ Pure Rust)

All cryptographic primitives are standard RFC algorithms natively provided by Apple `CryptoKit` and Rust crates (`ring`, `curve25519-dalek`):

- **Key Exchange**: X25519 (RFC 7748, 32-byte public/private keys)
- **KDF**: HKDF-SHA256 (RFC 5869)
- **MAC**: HMAC-SHA256 (RFC 2104)
- **AEAD**: ChaCha20-Poly1305 (RFC 8439, 32-byte key, 12-byte nonce, 16-byte Poly1305 tag)

### 2.1 Shared Secret (`pair_secret`, 32 bytes)

- **Mode `0x00` (`PairWithCode`)**:
  - macOS displays a 6-digit numeric code (ASCII digits, e.g. `"482913"`).
  - `pair_secret = HKDF-SHA256(ikm = UTF8(code), salt = b"btScreen-v1-pair-salt", info = b"btScreen-v1-pair-key", len = 32)`
  - macOS enforces a strict rate limit (max 5 failed attempts per pairing code before rotating the code).
- **Mode `0x01` (`ReconnectWithLTK`)**:
  - `pair_secret = long_term_key` (the 32-byte `ltk` derived and stored on both peers during initial pairing).

### 2.2 Three-Flight Mutual Authentication Handshake

#### Flight 1: Client → Server (`0x01 ClientHello`, 67 bytes plaintext)
```text
[0]      0x01  (FrameType = ClientHello)
[1]      0x01  (Protocol Version = 1)
[2]      mode  (0x00 = PairWithCode, 0x01 = ReconnectWithLTK)
[3..35]  client_ephemeral_pub (32 bytes, X25519)
[35..51] client_nonce         (16 bytes, CSPRNG)
[51..67] client_device_id     (16 bytes, UUID raw bytes)
```

#### Flight 2: Server → Client (`0x02 ServerHello`, 99 bytes plaintext)
```text
[0]      0x02  (FrameType = ServerHello)
[1]      0x01  (Protocol Version = 1)
[2]      status (0x00 = OK, 0x01 = UnsupportedVersion, 0x02 = PairingNotActive, 0x03 = UnknownDevice, 0x04 = RateLimited)
[3..35]  server_ephemeral_pub (32 bytes, X25519)
[35..51] server_nonce         (16 bytes, CSPRNG)
[51..67] server_device_id     (16 bytes, UUID raw bytes)
[67..99] server_mac           (32 bytes, HMAC-SHA256; all-zero if status != 0x00)
```

If `status != 0x00`, the handshake aborts immediately and the socket closes.

#### Session Key Schedule (computed by both peers upon Flight 1 + Flight 2 prefix)
```text
ecdh_shared = X25519(local_ephemeral_priv, peer_ephemeral_pub)   // 32 bytes
ikm         = ecdh_shared || pair_secret                         // 64 bytes
salt        = client_nonce || server_nonce                       // 32 bytes

auth_key    = HKDF-SHA256(ikm, salt, info = b"btScreen-v1-auth", len = 32)
c2s_key     = HKDF-SHA256(ikm, salt, info = b"btScreen-v1-c2s",  len = 32)
s2c_key     = HKDF-SHA256(ikm, salt, info = b"btScreen-v1-s2c",  len = 32)
ltk         = HKDF-SHA256(ikm, salt, info = b"btScreen-v1-ltk",  len = 32)

transcript  = ClientHello[0..67] || ServerHello[0..67]           // 134 bytes
server_mac  = HMAC-SHA256(auth_key, b"btScreen-v1-srv" || transcript)
```

Client MUST verify `server_mac` in constant time before continuing.

#### Flight 3: Client → Server (`0x03 ClientAuth`, 33 bytes plaintext)
```text
[0]      0x03  (FrameType = ClientAuth)
[1..33]  client_mac (32 bytes)
         = HMAC-SHA256(auth_key, b"btScreen-v1-cli" || transcript || server_mac)
```

Server MUST verify `client_mac` in constant time. Upon success:
- If `mode == 0x00`, both peers persist `(peer_device_id -> ltk)` for future zero-prompt reconnects.
- Both peers immediately switch the TCP stream into **Encrypted Transport Mode** with directional counters `c2s_seq = 0`, `s2c_seq = 0`.

### 2.3 Encrypted Transport Records

For each direction (Client → Server uses `c2s_key` & `c2s_seq`; Server → Client uses `s2c_key` & `s2c_seq`):

- **Nonce (12 bytes)**: `[0x00, 0x00, 0x00, 0x00] || seq.to_be_bytes()`
- **AAD (8 bytes)**: `seq.to_be_bytes()`
- **Record Body**: `ChaCha20Poly1305.encrypt(key, nonce, plaintext = [FrameType || Payload], aad)` → `ciphertext || tag(16B)`
- `seq` increments by `1` per record. If `seq == u64::MAX`, close and renegotiate session.

---

## 3. Encrypted Frame Types

### 3.1 Control & Topology (`0x10..0x1F`)

| Type | Name | Payload Format |
| :--- | :--- | :--- |
| `0x10` | `DeviceInfo` | UTF-8 JSON: `{"device_id":"...","name":"...","os":"macos"\|"windows","protocol_version":1,"displays":[...]}` |
| `0x11` | `HeartbeatPing` | `[8B BE u64 timestamp_ms]` |
| `0x12` | `HeartbeatPong` | `[8B BE u64 timestamp_ms]` |
| `0x13` | `EnterEdge` | `[1B edge][4B BE f32 normalized_ratio][1B display_index]` (`edge`: `0=left, 1=right, 2=top, 3=bottom`) |
| `0x14` | `ReturnEdge` | `[1B edge][4B BE f32 normalized_ratio][1B display_index]` |
| `0x15` | `ReleaseAll` | Empty (0 bytes). Immediately releases all held keys & mouse buttons. |

`DisplayDescriptor` JSON fields inside `DeviceInfo.displays`:
```json
{
  "id": "DISPLAY1",
  "name": "Dell U2723QE",
  "x": 0,
  "y": 0,
  "width": 2560,
  "height": 1440,
  "width_mm": 597.0,
  "height_mm": 336.0,
  "dpi_scale": 1.5,
  "is_primary": true
}
```

### 3.2 High-Frequency HID Data Plane (`0x20..0x2F`)

| Type | Name | Exact Byte Layout |
| :--- | :--- | :--- |
| `0x20` | `KeyboardReport` | `8 bytes`: `[modifiers: u8, reserved: u8, k0: u8, k1: u8, k2: u8, k3: u8, k4: u8, k5: u8]` (USB HID Usage Page `0x07`) |
| `0x21` | `PointerReport` | `5 bytes`: `[buttons: u8, dx: i8, dy: i8, wheel_v: i8, wheel_h: i8]` |
| `0x22` | `PointerHighRes` | `10 bytes`: `[buttons: u8, dx: i16 BE, dy: i16 BE, wheel_v: i16 BE, wheel_h: i16 BE, flags: u8]` |
| `0x23` | `ConsumerReport` | `2 bytes`: `[bitmask_lo: u8, bitmask_hi: u8]` (little-endian `u16` matching `ConsumerReport.payloadBytes`) |

Modifier bitmask (`HIDModifiers`):
- bit 0 (`0x01`): Left Control · bit 1 (`0x02`): Left Shift · bit 2 (`0x04`): Left Alt · bit 3 (`0x08`): Left GUI (`Win`/`⌘`)
- bit 4 (`0x10`): Right Control · bit 5 (`0x20`): Right Shift · bit 6 (`0x40`): Right Alt · bit 7 (`0x80`): Right GUI

Mouse button bitmask (`HIDMouseButtons`):
- bit 0 (`0x01`): Left · bit 1 (`0x02`): Right · bit 2 (`0x04`): Middle · bit 3 (`0x08`): XButton1 · bit 4 (`0x10`): XButton2

### 3.3 Clipboard & File Transfer (`0x30..0x3F`)

| Type | Name | Payload Format |
| :--- | :--- | :--- |
| `0x30` | `ClipboardTicket` | UTF-8 JSON: `{"ticket_id":"<uuid>","mime_types":["text/plain"],"byte_length":42,"inline_utf8":"..."}` |
| `0x31` | `ClipboardPullRequest` | UTF-8 JSON: `{"ticket_id":"<uuid>","preferred_mime":"image/png"}` |
| `0x32` | `ClipboardChunk` | `[16B ticket_uuid][4B BE u32 seq][1B flags (0x01=final)][raw payload bytes]` |
| `0x33` | `ClipboardAck` | `[16B ticket_uuid][1B status (0=ok, 1=error)]` |
| `0x34` | `FileOffer` | UTF-8 JSON: `{"transfer_id":"<uuid>","filename":"report.pdf","total_bytes":102400,"sha256_hex":"..."}` |
| `0x35` | `FileChunk` | `[16B transfer_uuid][4B BE u32 seq][1B flags (0x01=final)][raw file bytes]` |
| `0x36` | `FileAck` | `[16B transfer_uuid][1B status (0=ok, 1=rejected, 2=checksum_mismatch)]` |

---

## 4. Shared Golden Vectors

`protocol/test_vectors.json` contains deterministic test vectors covering:
1. Frame serialization/deserialization for every binary frame type (`0x01..0x03`, `0x11..0x15`, `0x20..0x23`, `0x32..0x36`).
2. End-to-end deterministic X25519 + HKDF-SHA256 + HMAC-SHA256 + ChaCha20-Poly1305 handshake & encrypted record vectors.
3. USB HID Usage Page `0x07` ↔ Windows PS/2 Set-1 Scancode (+ `extended` flag) verification cases.

Both `macos` (`swift test`) and `windows` (`cargo test`) MUST pass against `protocol/test_vectors.json`.
