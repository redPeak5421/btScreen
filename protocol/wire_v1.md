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

---

## 5. Wire Protocol v1.1 Backward-Compatible Extensions

Wire Protocol v1.1 extends v1.0 for non-intrusive multi-path transfers (BLE 5.x Bulk GATT / L2CAP, BLE out-of-band direct-connect candidate exchange, ephemeral SCC Wi-Fi Direct negotiation, LZ4/LZFSE chunk compression, and resumable file transfers) while maintaining **100% wire compatibility** with v1.0 peers:

1. **Zero Handshake / Record Framing Changes**: `0x01 ClientHello`, `0x02 ServerHello`, `0x03 ClientAuth`, `protocol_version = 0x01`, and the `[4B BE Length][ChaCha20-Poly1305 Ciphertext || 16B Tag]` record layout are unchanged.
2. **Optional Capability Discovery (`0x10 DeviceInfo`)**: v1.1 peers add optional JSON keys `"protocol_minor": 1` and `"capabilities": ["ble_bulk_v1", "ice_oob_v1", "scc_upgrade_v1", "file_resume_v1", "lz4", "lzfse"]`. Legacy v1.0 decoders ignore unknown keys and omit these fields cleanly.
3. **Encrypted-Only Extensions**: All v1.1 frames (`0x16`, `0x17`, extended `0x30..0x36`) MUST only be transmitted inside an authenticated ChaCha20-Poly1305 session.

### 5.1 Multi-Path Control & Negotiation Frames (`0x16..0x17`)

| Type | Name | Payload Format |
| :--- | :--- | :--- |
| `0x16` | `EndpointCandidates` | UTF-8 JSON containing `generation_id`, `ttl_ms`, optional `wifi_sta` (`connected`, `band`, `channel`, `bandwidth_mhz`, `supports_scc_go`), prioritized `candidates[]` (`id`, `kind`, `ip`, `port`, `transport`, optional `scope_hint`, `priority`, optional `mtu`), optional `ltk_fingerprint_sha256_prefix`, and optional single-use `oob_bootstrap_token_b64`. |
| `0x17` | `ChannelUpgrade` | `[1B action][16B upgrade_uuid (RFC4122 BE)][0..N bytes UTF-8 JSON body]` |

`0x17 ChannelUpgrade` `action` values:
- `0x01 = Req`: JSON body `{ "target_tier", "transfer_id", "payload_bytes", "local_sta_channel"?, "local_sta_band"?, "can_join_without_drop" }`. On single-radio macOS with an active Wi-Fi STA association, `can_join_without_drop` MUST be `false`.
- `0x02 = Ack`: JSON body `{ "status", "operating_channel"?, "scc_locked"?, "ephemeral_ssid"?, "ephemeral_psk"?, "link_local_ipv6"?, "apipa_ipv4"?, "port"?, "idle_teardown_sec"? }`. Rejection statuses include `"rejected_mcc_risk"`, `"rejected_single_radio_drop"`, and `"unsupported"`. Ephemeral credentials MUST NEVER be persisted or logged.
- `0x03 = Ready`: Signals that the upgraded bearer passed handshake & heartbeat checks and is ready to carry or resume `transfer_id`.
- `0x04 = Teardown`: Signals immediate release of ephemeral interface credentials (e.g. after 5s idle timeout).

### 5.2 Clipboard & File Transfer v1.1 Extensions (`0x30..0x36`)

- **`0x30 ClipboardTicket`**: Optional JSON keys `"original_byte_length"` (`u64`) and `"compression"` (`"none" | "webp" | "jpeg" | "png_resized" | "lz4" | "lzfse"`).
- **`0x31 ClipboardPullRequest`**: `"preferred_mime"` is optional when the receiver accepts the sender's default representation.
- **`0x34 FileOffer`**: Optional JSON keys `"resume_offset"` (`u64`), `"chunk_size"` (`u32`), `"compression"` (`"none" | "lz4" | "lzfse"`), and `"content_mime"` (`string`). `sha256_hex` ALWAYS remains the SHA-256 of the complete uncompressed original file.
- **`0x32 ClipboardChunk` / `0x35 FileChunk` `flags` Bitfield**:
  - `0x01` (`CHUNK_FLAG_FINAL`): Final chunk (identical to v1.0).
  - `0x02` (`CHUNK_FLAG_COMPRESSED_LZ4`): Chunk payload is `[4B BE u32 uncompressed_len][LZ4 raw block]`.
  - `0x04` (`CHUNK_FLAG_COMPRESSED_LZFSE`): Chunk payload is `[4B BE u32 uncompressed_len][LZFSE payload]`.
  - `0x08` (`CHUNK_FLAG_RESUME_SYNC`): Chunk payload is prefixed with `[8B BE u64 byte_offset]` before the (optionally compressed) chunk body to align cross-bearer resume.
- **`0x36 FileAck` Dual-Length Resume Format**:
  - **v1.0 (17-byte payload / 18-byte wire frame)**: `[0x36][16B transfer_uuid][1B status (0=ok, 1=rejected, 2=checksum_mismatch)]`.
  - **v1.1 Resume Accepted (57-byte payload / 58-byte wire frame, `status == 0x03`)**:
    ```text
    [0]      0x36             (FrameType = FileAck)
    [1..17]  transfer_uuid    (16B RFC4122 BE)
    [17]     0x03             (status = ResumeAccepted)
    [18..26] confirmed_offset (8B BE u64: contiguous verified bytes in receiver .part file)
    [26..58] partial_sha256   (32B raw SHA-256 of bytes [0..confirmed_offset))
    ```

### 5.3 BLE Bulk GATT Framing & Flow Control

When encrypted Wire Protocol records traverse the Custom BLE Bulk GATT Service (`B75C0001-4E54-4B31-9A20-0000B75C0001`), each ATT notification / write-without-response carries an **8-byte `BLEBulkFragmentHeader`** followed by `1 .. (MTU - 3 - 8)` payload bytes:

```text
[0]     (ver << 4) | flags   (ver = 0x1; flags: 0x01=START, 0x02=END, 0x04=ACK_REQ)
[1]     channel_id           (0x00=Control, 0x01=Clipboard, 0x02=File)
[2..4]  record_seq           (2B BE u16)
[4..6]  frag_index           (2B BE u16)
[6..8]  frag_total           (2B BE u16, >= 1)
[8..N]  fragment_payload
```

The `FLOW_CONTROL` characteristic uses fixed **6-byte `BLEBulkFlowControlPDU`** messages:

```text
[0]     op         (0x01=GRANT_CREDITS, 0x02=NACK_FRAG, 0x03=PAUSE_FOR_HID)
[1]     channel_id
[2..4]  value_a    (2B BE u16: credits | missing record_seq | pause_ms)
[4..6]  value_b    (2B BE u16: 0       | starting missing frag_index | 0)
```

### 5.4 v1.1 Golden Test Vectors

`protocol/test_vectors.json` appends a top-level `"v1_1_vectors"` section (without altering any v1.0 `binary_frames`, `crypto_handshake`, or `scancode_mappings` entries) covering:
1. `endpoint_candidates_v11` (`0x16` JSON encoding + deterministic priority sorting)
2. `channel_upgrade_v11` (`0x17` `Req`, `Ack`, `Ready`, and `Teardown` binary+JSON frames)
3. `file_ack_resume_compat` (`0x36` 17-byte v1.0 & 57-byte v1.1 `status=0x03` resume acks)
4. `ble_bulk_fragment_reassembly` (`MTU=247` & `MTU=517` 65,574-byte fragmentation, out-of-order reassembly, and `NACK_FRAG` recovery)

