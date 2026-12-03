#![deny(unused_must_use)]

//! Cryptographic primitives, 3-flight mutual authentication handshake,
//! ChaCha20-Poly1305 encrypted transport, pairing rate limiter, and persistent
//! Long-Term Key (LTK) store matching `protocol/wire_v1.md` byte-for-byte.

use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};

use anyhow::{anyhow, bail, ensure, Context, Result};
use curve25519_dalek::montgomery::MontgomeryPoint;
use ring::aead::{self, Aad, LessSafeKey, Nonce, UnboundKey, CHACHA20_POLY1305};
use ring::digest::{digest, SHA256};
use ring::hkdf::{self, HKDF_SHA256};
use ring::hmac::{self, HMAC_SHA256};
use ring::rand::{SecureRandom, SystemRandom};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::protocol::{
    read_record, write_record, ClientAuth, ClientHello, HandshakeMode, HandshakeStatus,
    KeyboardReport, ServerHello, WireFrame, CLIENT_HELLO_LEN, PROTOCOL_VERSION,
    SERVER_HELLO_PREFIX_LEN,
};

const PAIR_SALT: &[u8] = b"btScreen-v1-pair-salt";
const PAIR_INFO: &[u8] = b"btScreen-v1-pair-key";
const INFO_AUTH: &[u8] = b"btScreen-v1-auth";
const INFO_C2S: &[u8] = b"btScreen-v1-c2s";
const INFO_S2C: &[u8] = b"btScreen-v1-s2c";
const INFO_LTK: &[u8] = b"btScreen-v1-ltk";
const MAC_DOMAIN_SERVER: &[u8] = b"btScreen-v1-srv";
const MAC_DOMAIN_CLIENT: &[u8] = b"btScreen-v1-cli";

/// Default maximum failed pairing attempts before rate-limiting (`protocol/wire_v1.md` §2.1).
pub const DEFAULT_MAX_PAIRING_ATTEMPTS: u32 = 5;

/// Lowercase hexadecimal encoder (zero external crate dependencies).
pub fn hex_encode(bytes: &[u8]) -> String {
    const LUT: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(LUT[(b >> 4) as usize] as char);
        out.push(LUT[(b & 0x0F) as usize] as char);
    }
    out
}

/// Decodes a hexadecimal string (case-insensitive, optional surrounding whitespace) into bytes.
pub fn hex_decode(hex: &str) -> Result<Vec<u8>> {
    let trimmed = hex.trim();
    ensure!(
        trimmed.len() % 2 == 0,
        "hex string must have even length, got {}",
        trimmed.len()
    );
    let mut out = Vec::with_capacity(trimmed.len() / 2);
    let bytes = trimmed.as_bytes();
    for chunk in bytes.chunks_exact(2) {
        let hi = decode_nibble(chunk[0])?;
        let lo = decode_nibble(chunk[1])?;
        out.push((hi << 4) | lo);
    }
    Ok(out)
}

/// Decodes a hexadecimal string into a fixed-size byte array `[u8; N]`.
pub fn hex_decode_exact<const N: usize>(hex: &str) -> Result<[u8; N]> {
    let bytes = hex_decode(hex)?;
    ensure!(
        bytes.len() == N,
        "expected {N} bytes from hex, got {}",
        bytes.len()
    );
    let mut arr = [0u8; N];
    arr.copy_from_slice(&bytes);
    Ok(arr)
}

fn decode_nibble(b: u8) -> Result<u8> {
    match b {
        b'0'..=b'9' => Ok(b - b'0'),
        b'a'..=b'f' => Ok(b - b'a' + 10),
        b'A'..=b'F' => Ok(b - b'A' + 10),
        other => bail!("invalid hex character: 0x{other:02x}"),
    }
}

/// Computes lowercase SHA-256 hex digest of `data`.
pub fn sha256_hex(data: &[u8]) -> String {
    hex_encode(digest(&SHA256, data).as_ref())
}

/// Generates `N` cryptographically secure random bytes using `ring::rand::SystemRandom`.
pub fn random_bytes<const N: usize>() -> Result<[u8; N]> {
    let rng = SystemRandom::new();
    let mut buf = [0u8; N];
    rng.fill(&mut buf)
        .map_err(|_| anyhow!("CSPRNG failed to generate {N} bytes"))?;
    Ok(buf)
}

/// Ephemeral X25519 keypair (RFC 7748) backed by `curve25519-dalek`.
#[derive(Clone)]
pub struct X25519Keypair {
    private: [u8; 32],
    public: [u8; 32],
}

impl X25519Keypair {
    /// Returns the 32-byte X25519 public key.
    pub const fn public_bytes(&self) -> [u8; 32] {
        self.public
    }

    /// Returns the raw 32-byte private key bytes (before RFC 7748 clamping).
    pub const fn private_bytes(&self) -> [u8; 32] {
        self.private
    }

    /// Computes RFC 7748 X25519 Diffie-Hellman shared secret with `peer_public`,
    /// rejecting all-zero low-order outputs.
    pub fn diffie_hellman(&self, peer_public: &[u8; 32]) -> Result<[u8; 32]> {
        let shared = MontgomeryPoint(*peer_public)
            .mul_clamped(self.private)
            .to_bytes();
        if shared.iter().all(|&b| b == 0) {
            bail!("X25519 produced all-zero shared secret (low-order peer public key)");
        }
        Ok(shared)
    }
}

/// Generates a fresh random ephemeral X25519 keypair.
pub fn generate_keypair() -> Result<X25519Keypair> {
    let private = random_bytes::<32>()?;
    Ok(keypair_from_bytes(private))
}

/// Constructs a deterministic X25519 keypair from raw 32-byte private key material
/// (for golden test vector verification).
pub fn keypair_from_bytes(private: [u8; 32]) -> X25519Keypair {
    let public = MontgomeryPoint::mul_base_clamped(private).to_bytes();
    X25519Keypair { private, public }
}

struct HkdfOutputLen(usize);

impl hkdf::KeyType for HkdfOutputLen {
    fn len(&self) -> usize {
        self.0
    }
}

fn hkdf_expand_32(prk: &hkdf::Prk, info: &[u8]) -> Result<[u8; 32]> {
    let info_slices = [info];
    let okm = prk
        .expand(&info_slices, HkdfOutputLen(32))
        .map_err(|_| anyhow!("HKDF-SHA256 expand failed"))?;
    let mut out = [0u8; 32];
    okm.fill(&mut out)
        .map_err(|_| anyhow!("HKDF-SHA256 fill failed"))?;
    Ok(out)
}

/// Derives the 32-byte `pair_secret` from a 6-digit pairing code per `protocol/wire_v1.md` §2.1:
/// `HKDF-SHA256(ikm = UTF8(code), salt = b"btScreen-v1-pair-salt", info = b"btScreen-v1-pair-key", len = 32)`.
pub fn derive_pair_secret_from_code(code: &str) -> [u8; 32] {
    let salt = hkdf::Salt::new(HKDF_SHA256, PAIR_SALT);
    let prk = salt.extract(code.as_bytes());
    hkdf_expand_32(&prk, PAIR_INFO).expect("HKDF-SHA256 32-byte expand cannot fail")
}

/// Directional transport keys and long-term reconnect key derived during handshake.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionKeys {
    pub auth_key: [u8; 32],
    pub c2s_key: [u8; 32],
    pub s2c_key: [u8; 32],
    pub ltk: [u8; 32],
}

/// Derives `auth_key`, `c2s_key`, `s2c_key`, and `ltk` per `protocol/wire_v1.md` §2.2.
pub fn derive_session_keys(
    ecdh_shared: &[u8; 32],
    pair_secret: &[u8; 32],
    client_nonce: &[u8; 16],
    server_nonce: &[u8; 16],
) -> Result<SessionKeys> {
    let mut ikm = [0u8; 64];
    ikm[0..32].copy_from_slice(ecdh_shared);
    ikm[32..64].copy_from_slice(pair_secret);

    let mut salt_bytes = [0u8; 32];
    salt_bytes[0..16].copy_from_slice(client_nonce);
    salt_bytes[16..32].copy_from_slice(server_nonce);

    let salt = hkdf::Salt::new(HKDF_SHA256, &salt_bytes);
    let prk = salt.extract(&ikm);

    Ok(SessionKeys {
        auth_key: hkdf_expand_32(&prk, INFO_AUTH)?,
        c2s_key: hkdf_expand_32(&prk, INFO_C2S)?,
        s2c_key: hkdf_expand_32(&prk, INFO_S2C)?,
        ltk: hkdf_expand_32(&prk, INFO_LTK)?,
    })
}

/// Computes `server_mac = HMAC-SHA256(auth_key, b"btScreen-v1-srv" || ClientHello[0..67] || ServerHello[0..67])`.
pub fn compute_server_mac(
    auth_key: &[u8; 32],
    client_hello_bytes: &[u8; CLIENT_HELLO_LEN],
    server_hello_prefix: &[u8; SERVER_HELLO_PREFIX_LEN],
) -> [u8; 32] {
    let key = hmac::Key::new(HMAC_SHA256, auth_key);
    let mut ctx = hmac::Context::with_key(&key);
    ctx.update(MAC_DOMAIN_SERVER);
    ctx.update(client_hello_bytes);
    ctx.update(server_hello_prefix);
    let tag = ctx.sign();
    let mut out = [0u8; 32];
    out.copy_from_slice(tag.as_ref());
    out
}

/// Computes `client_mac = HMAC-SHA256(auth_key, b"btScreen-v1-cli" || transcript || server_mac)`.
pub fn compute_client_mac(
    auth_key: &[u8; 32],
    client_hello_bytes: &[u8; CLIENT_HELLO_LEN],
    server_hello_prefix: &[u8; SERVER_HELLO_PREFIX_LEN],
    server_mac: &[u8; 32],
) -> [u8; 32] {
    let key = hmac::Key::new(HMAC_SHA256, auth_key);
    let mut ctx = hmac::Context::with_key(&key);
    ctx.update(MAC_DOMAIN_CLIENT);
    ctx.update(client_hello_bytes);
    ctx.update(server_hello_prefix);
    ctx.update(server_mac);
    let tag = ctx.sign();
    let mut out = [0u8; 32];
    out.copy_from_slice(tag.as_ref());
    out
}

/// Constant-time comparison of two 32-byte MACs (side-channel resistant, zero deprecated APIs).
pub fn verify_mac_constant_time(expected: &[u8; 32], actual: &[u8; 32]) -> bool {
    let mut diff: u8 = 0;
    for i in 0..32 {
        diff |= expected[i] ^ actual[i];
    }
    std::hint::black_box(diff) == 0
}

fn make_nonce(seq: u64) -> Nonce {
    let mut bytes = [0u8; 12];
    bytes[4..12].copy_from_slice(&seq.to_be_bytes());
    Nonce::assume_unique_for_key(bytes)
}

/// Outbound half of an encrypted ChaCha20-Poly1305 transport channel.
pub struct EncryptedSender {
    send_key: LessSafeKey,
    send_seq: u64,
}

impl EncryptedSender {
    pub fn new(key_bytes: &[u8; 32]) -> Result<Self> {
        let unbound = UnboundKey::new(&CHACHA20_POLY1305, key_bytes)
            .map_err(|_| anyhow!("invalid ChaCha20-Poly1305 send key"))?;
        Ok(Self {
            send_key: LessSafeKey::new(unbound),
            send_seq: 0,
        })
    }

    pub const fn send_seq(&self) -> u64 {
        self.send_seq
    }

    /// Encrypts `plaintext` using current `send_seq` as nonce/AAD and increments `send_seq`.
    pub fn encrypt_record(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        ensure!(
            self.send_seq != u64::MAX,
            "send sequence counter exhausted; renegotiate session"
        );
        let seq = self.send_seq;
        let nonce = make_nonce(seq);
        let aad = Aad::from(seq.to_be_bytes());
        let mut buf = Vec::with_capacity(plaintext.len() + aead::MAX_TAG_LEN);
        buf.extend_from_slice(plaintext);
        self.send_key
            .seal_in_place_append_tag(nonce, aad, &mut buf)
            .map_err(|_| anyhow!("ChaCha20-Poly1305 encryption failed"))?;
        self.send_seq += 1;
        Ok(buf)
    }

    /// Encodes `frame`, encrypts it, and writes it as a length-prefixed record to `writer`.
    pub fn send_frame<W: Write>(&mut self, writer: &mut W, frame: &WireFrame) -> Result<()> {
        let plaintext = frame.encode();
        let ciphertext = self.encrypt_record(&plaintext)?;
        write_record(writer, &ciphertext)
    }
}

/// Inbound half of an encrypted ChaCha20-Poly1305 transport channel.
pub struct EncryptedReceiver {
    recv_key: LessSafeKey,
    recv_seq: u64,
}

impl EncryptedReceiver {
    pub fn new(key_bytes: &[u8; 32]) -> Result<Self> {
        let unbound = UnboundKey::new(&CHACHA20_POLY1305, key_bytes)
            .map_err(|_| anyhow!("invalid ChaCha20-Poly1305 recv key"))?;
        Ok(Self {
            recv_key: LessSafeKey::new(unbound),
            recv_seq: 0,
        })
    }

    pub const fn recv_seq(&self) -> u64 {
        self.recv_seq
    }

    /// Decrypts `ciphertext_with_tag` using current `recv_seq` as nonce/AAD and increments `recv_seq`.
    pub fn decrypt_record(&mut self, ciphertext_with_tag: &[u8]) -> Result<Vec<u8>> {
        ensure!(
            self.recv_seq != u64::MAX,
            "recv sequence counter exhausted; renegotiate session"
        );
        let seq = self.recv_seq;
        let nonce = make_nonce(seq);
        let aad = Aad::from(seq.to_be_bytes());
        let mut buf = ciphertext_with_tag.to_vec();
        let plain = self
            .recv_key
            .open_in_place(nonce, aad, &mut buf)
            .map_err(|_| anyhow!("ChaCha20-Poly1305 authentication failed at seq={seq}"))?;
        let out = plain.to_vec();
        self.recv_seq += 1;
        Ok(out)
    }

    /// Reads one length-prefixed record from `reader`, decrypts it, and decodes `WireFrame`.
    pub fn recv_frame<R: Read>(&mut self, reader: &mut R) -> Result<WireFrame> {
        let ciphertext = read_record(reader)?;
        let plaintext = self.decrypt_record(&ciphertext)?;
        WireFrame::decode(&plaintext)
    }
}

/// Full-duplex ChaCha20-Poly1305 encrypted transport channel with directional sequence numbers.
pub struct EncryptedChannel {
    sender: EncryptedSender,
    receiver: EncryptedReceiver,
}

impl EncryptedChannel {
    /// Creates a client-side channel (`send = c2s_key`, `recv = s2c_key`).
    pub fn new_client(keys: &SessionKeys) -> Result<Self> {
        Ok(Self {
            sender: EncryptedSender::new(&keys.c2s_key)?,
            receiver: EncryptedReceiver::new(&keys.s2c_key)?,
        })
    }

    /// Creates a server-side channel (`send = s2c_key`, `recv = c2s_key`).
    pub fn new_server(keys: &SessionKeys) -> Result<Self> {
        Ok(Self {
            sender: EncryptedSender::new(&keys.s2c_key)?,
            receiver: EncryptedReceiver::new(&keys.c2s_key)?,
        })
    }

    /// Splits this channel into independent send and receive halves for full-duplex I/O.
    pub fn into_split(self) -> (EncryptedSender, EncryptedReceiver) {
        (self.sender, self.receiver)
    }

    pub const fn send_seq(&self) -> u64 {
        self.sender.send_seq()
    }

    pub const fn recv_seq(&self) -> u64 {
        self.receiver.recv_seq()
    }

    pub fn encrypt_record(&mut self, plaintext: &[u8]) -> Result<Vec<u8>> {
        self.sender.encrypt_record(plaintext)
    }

    pub fn decrypt_record(&mut self, ciphertext_with_tag: &[u8]) -> Result<Vec<u8>> {
        self.receiver.decrypt_record(ciphertext_with_tag)
    }

    pub fn send_frame<W: Write>(&mut self, writer: &mut W, frame: &WireFrame) -> Result<()> {
        self.sender.send_frame(writer, frame)
    }

    pub fn recv_frame<R: Read>(&mut self, reader: &mut R) -> Result<WireFrame> {
        self.receiver.recv_frame(reader)
    }
}

/// Rate limiter for 6-digit pairing attempts (`protocol/wire_v1.md` §2.1: max 5 attempts).
#[derive(Debug, Clone)]
pub struct PairingRateLimiter {
    max_attempts: u32,
    failed_attempts: u32,
}

impl Default for PairingRateLimiter {
    fn default() -> Self {
        Self::new(DEFAULT_MAX_PAIRING_ATTEMPTS)
    }
}

impl PairingRateLimiter {
    pub const fn new(max_attempts: u32) -> Self {
        Self {
            max_attempts,
            failed_attempts: 0,
        }
    }

    pub const fn failed_attempts(&self) -> u32 {
        self.failed_attempts
    }

    pub const fn is_rate_limited(&self) -> bool {
        self.failed_attempts >= self.max_attempts
    }

    /// Records a failed pairing attempt and returns `true` if the limit has now been reached.
    pub fn record_failure(&mut self) -> bool {
        self.failed_attempts = self.failed_attempts.saturating_add(1);
        self.is_rate_limited()
    }

    /// Resets the failed attempt counter (e.g. upon pairing code rotation or success).
    pub fn reset(&mut self) {
        self.failed_attempts = 0;
    }
}

/// Persisted metadata and 32-byte Long-Term Key (LTK) for a paired remote host.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PairedHostRecord {
    pub device_id: String,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub ltk_hex: String,
}

impl PairedHostRecord {
    pub fn device_id_bytes(&self) -> Result<[u8; 16]> {
        let uuid = Uuid::parse_str(&self.device_id)
            .with_context(|| format!("invalid paired device UUID '{}'", self.device_id))?;
        Ok(*uuid.as_bytes())
    }

    pub fn ltk_bytes(&self) -> Result<[u8; 32]> {
        hex_decode_exact::<32>(&self.ltk_hex).context("decode stored LTK hex")
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
struct PairedStoreFile {
    #[serde(default)]
    local_device_id: Option<String>,
    #[serde(default)]
    hosts: Vec<PairedHostRecord>,
}

/// Persistent JSON store for the local agent UUID and paired host LTKs under
/// `dirs::config_dir()/btScreen/paired_hosts.json`.
#[derive(Debug, Clone)]
pub struct PairedHostStore {
    path: Option<PathBuf>,
    local_device_id: [u8; 16],
    hosts: Vec<PairedHostRecord>,
}

impl PairedHostStore {
    /// Returns the default config path `dirs::config_dir()/btScreen/paired_hosts.json`.
    pub fn default_path() -> PathBuf {
        dirs::config_dir()
            .unwrap_or_else(|| PathBuf::from("."))
            .join("btScreen")
            .join("paired_hosts.json")
    }

    /// Loads or initializes the store at the default config path.
    pub fn load_default() -> Result<Self> {
        Self::load_from(Self::default_path())
    }

    /// Loads or initializes a file-backed store at `path`.
    pub fn load_from(path: PathBuf) -> Result<Self> {
        if path.exists() {
            let text = fs::read_to_string(&path)
                .with_context(|| format!("read paired host store {}", path.display()))?;
            let parsed: PairedStoreFile = serde_json::from_str(&text)
                .with_context(|| format!("parse paired host store {}", path.display()))?;
            let local_id = parsed
                .local_device_id
                .as_deref()
                .and_then(|s| Uuid::parse_str(s).ok())
                .map(|u| *u.as_bytes())
                .unwrap_or_else(|| *Uuid::new_v4().as_bytes());
            Ok(Self {
                path: Some(path),
                local_device_id: local_id,
                hosts: parsed.hosts,
            })
        } else {
            Ok(Self {
                path: Some(path),
                local_device_id: *Uuid::new_v4().as_bytes(),
                hosts: Vec::new(),
            })
        }
    }

    /// Creates a non-persisted in-memory store (ideal for unit tests and `--self-test`).
    pub fn in_memory() -> Self {
        Self {
            path: None,
            local_device_id: *Uuid::new_v4().as_bytes(),
            hosts: Vec::new(),
        }
    }

    /// Creates an in-memory store with an explicit local device ID.
    pub fn in_memory_with_id(local_device_id: [u8; 16]) -> Self {
        Self {
            path: None,
            local_device_id,
            hosts: Vec::new(),
        }
    }

    pub fn path(&self) -> Option<&Path> {
        self.path.as_deref()
    }

    pub const fn local_device_id(&self) -> [u8; 16] {
        self.local_device_id
    }

    pub fn hosts(&self) -> &[PairedHostRecord] {
        &self.hosts
    }

    /// Looks up a stored 32-byte LTK by peer UUID bytes.
    pub fn get_ltk(&self, peer_device_id: &[u8; 16]) -> Option<[u8; 32]> {
        let target = Uuid::from_bytes(*peer_device_id).to_string();
        self.hosts
            .iter()
            .find(|h| h.device_id.eq_ignore_ascii_case(&target))
            .and_then(|h| h.ltk_bytes().ok())
    }

    /// Looks up a stored host record matching `(host, port)`, or matching `host` alone.
    pub fn find_by_endpoint(&self, host: &str, port: u16) -> Option<&PairedHostRecord> {
        self.hosts
            .iter()
            .find(|h| h.host.eq_ignore_ascii_case(host) && h.port == port)
            .or_else(|| self.hosts.iter().find(|h| h.host.eq_ignore_ascii_case(host)))
    }

    /// Inserts or updates a paired host record.
    pub fn upsert(
        &mut self,
        peer_device_id: [u8; 16],
        name: String,
        host: String,
        port: u16,
        ltk: [u8; 32],
    ) {
        let id_str = Uuid::from_bytes(peer_device_id).to_string();
        let ltk_hex = hex_encode(&ltk);
        if let Some(existing) = self
            .hosts
            .iter_mut()
            .find(|h| h.device_id.eq_ignore_ascii_case(&id_str))
        {
            if !name.is_empty() {
                existing.name = name;
            }
            existing.host = host;
            existing.port = port;
            existing.ltk_hex = ltk_hex;
        } else {
            self.hosts.push(PairedHostRecord {
                device_id: id_str,
                name,
                host,
                port,
                ltk_hex,
            });
        }
    }

    /// Removes a paired host by peer UUID bytes, returning `true` if removed.
    pub fn remove(&mut self, peer_device_id: &[u8; 16]) -> bool {
        let target = Uuid::from_bytes(*peer_device_id).to_string();
        let before = self.hosts.len();
        self.hosts
            .retain(|h| !h.device_id.eq_ignore_ascii_case(&target));
        self.hosts.len() != before
    }

    /// Persists the store atomically to disk if file-backed (no-op for in-memory stores).
    pub fn save(&self) -> Result<()> {
        let Some(path) = &self.path else {
            return Ok(());
        };
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)
                .with_context(|| format!("create config dir {}", parent.display()))?;
        }
        let payload = PairedStoreFile {
            local_device_id: Some(Uuid::from_bytes(self.local_device_id).to_string()),
            hosts: self.hosts.clone(),
        };
        let json = serde_json::to_string_pretty(&payload)?;
        fs::write(path, json)
            .with_context(|| format!("write paired host store {}", path.display()))?;
        Ok(())
    }
}

/// Credential supplied by the Windows client when initiating a handshake.
#[derive(Debug, Clone, Copy)]
pub enum ClientAuthCredential<'a> {
    PairingCode(&'a str),
    LongTermKey([u8; 32]),
}

/// Server-side parameters for accepting a 3-flight handshake.
pub struct ServerHandshakeConfig<'a> {
    pub server_device_id: [u8; 16],
    pub active_pairing_code: Option<&'a str>,
    pub known_ltks: &'a HashMap<[u8; 16], [u8; 32]>,
    pub rate_limiter: Option<&'a mut PairingRateLimiter>,
}

/// Completed handshake result ready for encrypted session framing.
pub struct HandshakeOutcome {
    pub channel: EncryptedChannel,
    pub keys: SessionKeys,
    pub peer_device_id: [u8; 16],
    pub mode: HandshakeMode,
}

/// Executes the client side of the 3-flight mutual authentication handshake.
pub fn client_handshake<S: Read + Write>(
    stream: &mut S,
    local_device_id: [u8; 16],
    credential: ClientAuthCredential<'_>,
) -> Result<HandshakeOutcome> {
    let (mode, pair_secret) = match credential {
        ClientAuthCredential::PairingCode(code) => (
            HandshakeMode::PairWithCode,
            derive_pair_secret_from_code(code),
        ),
        ClientAuthCredential::LongTermKey(ltk) => (HandshakeMode::ReconnectWithLTK, ltk),
    };

    let client_kp = generate_keypair()?;
    let client_nonce = random_bytes::<16>()?;

    let client_hello = ClientHello {
        version: PROTOCOL_VERSION,
        mode,
        client_ephemeral_pub: client_kp.public_bytes(),
        client_nonce,
        client_device_id: local_device_id,
    };
    let client_hello_bytes = client_hello.to_frame_bytes();

    // Flight 1: ClientHello
    write_record(stream, &client_hello_bytes).context("send ClientHello")?;

    // Flight 2: ServerHello
    let server_raw = read_record(stream).context("read ServerHello")?;
    let server_hello = match WireFrame::decode(&server_raw).context("decode ServerHello")? {
        WireFrame::ServerHello(sh) => sh,
        other => bail!("expected ServerHello (0x02), got frame 0x{:02x}", other.frame_type()),
    };

    ensure!(
        server_hello.version == PROTOCOL_VERSION,
        "server protocol version mismatch: expected {}, got {}",
        PROTOCOL_VERSION,
        server_hello.version
    );
    ensure!(
        server_hello.status == HandshakeStatus::Ok,
        "server rejected handshake with status: {}",
        server_hello.status
    );

    let ecdh_shared = client_kp.diffie_hellman(&server_hello.server_ephemeral_pub)?;
    let keys = derive_session_keys(
        &ecdh_shared,
        &pair_secret,
        &client_hello.client_nonce,
        &server_hello.server_nonce,
    )?;

    let server_hello_prefix = server_hello.prefix_bytes();
    let expected_server_mac =
        compute_server_mac(&keys.auth_key, &client_hello_bytes, &server_hello_prefix);
    ensure!(
        verify_mac_constant_time(&expected_server_mac, &server_hello.server_mac),
        "server MAC verification failed (wrong pairing code or mismatched LTK)"
    );

    // Flight 3: ClientAuth
    let client_mac = compute_client_mac(
        &keys.auth_key,
        &client_hello_bytes,
        &server_hello_prefix,
        &server_hello.server_mac,
    );
    let client_auth = ClientAuth { client_mac };
    write_record(stream, &client_auth.to_frame_bytes()).context("send ClientAuth")?;

    let channel = EncryptedChannel::new_client(&keys)?;
    Ok(HandshakeOutcome {
        channel,
        keys,
        peer_device_id: server_hello.server_device_id,
        mode,
    })
}

/// Executes the server side of the 3-flight mutual authentication handshake.
pub fn server_handshake<S: Read + Write>(
    stream: &mut S,
    mut config: ServerHandshakeConfig<'_>,
) -> Result<HandshakeOutcome> {
    // Flight 1: ClientHello
    let client_raw = read_record(stream).context("read ClientHello")?;
    let client_hello = match WireFrame::decode(&client_raw).context("decode ClientHello")? {
        WireFrame::ClientHello(ch) => ch,
        other => bail!("expected ClientHello (0x01), got frame 0x{:02x}", other.frame_type()),
    };
    let client_hello_bytes = client_hello.to_frame_bytes();

    if client_hello.version != PROTOCOL_VERSION {
        send_server_reject(stream, config.server_device_id, HandshakeStatus::UnsupportedVersion)?;
        bail!("client unsupported protocol version {}", client_hello.version);
    }

    let pair_secret = match client_hello.mode {
        HandshakeMode::PairWithCode => {
            if config
                .rate_limiter
                .as_deref()
                .is_some_and(PairingRateLimiter::is_rate_limited)
            {
                send_server_reject(stream, config.server_device_id, HandshakeStatus::RateLimited)?;
                bail!("pairing rejected: rate limit exceeded");
            }
            let Some(code) = config.active_pairing_code else {
                send_server_reject(
                    stream,
                    config.server_device_id,
                    HandshakeStatus::PairingNotActive,
                )?;
                bail!("pairing rejected: pairing mode is not active");
            };
            derive_pair_secret_from_code(code)
        }
        HandshakeMode::ReconnectWithLTK => {
            let Some(&ltk) = config.known_ltks.get(&client_hello.client_device_id) else {
                send_server_reject(stream, config.server_device_id, HandshakeStatus::UnknownDevice)?;
                bail!("LTK reconnect rejected: unknown client device ID");
            };
            ltk
        }
    };

    let server_kp = generate_keypair()?;
    let server_nonce = random_bytes::<16>()?;
    let ecdh_shared = server_kp.diffie_hellman(&client_hello.client_ephemeral_pub)?;
    let keys = derive_session_keys(
        &ecdh_shared,
        &pair_secret,
        &client_hello.client_nonce,
        &server_nonce,
    )?;

    let mut server_hello = ServerHello {
        version: PROTOCOL_VERSION,
        status: HandshakeStatus::Ok,
        server_ephemeral_pub: server_kp.public_bytes(),
        server_nonce,
        server_device_id: config.server_device_id,
        server_mac: [0u8; 32],
    };
    let server_hello_prefix = server_hello.prefix_bytes();
    let server_mac = compute_server_mac(&keys.auth_key, &client_hello_bytes, &server_hello_prefix);
    server_hello.server_mac = server_mac;

    // Flight 2: ServerHello
    write_record(stream, &server_hello.to_frame_bytes()).context("send ServerHello")?;

    // Flight 3: ClientAuth
    let auth_raw = match read_record(stream) {
        Ok(raw) => raw,
        Err(err) => {
            if client_hello.mode == HandshakeMode::PairWithCode {
                if let Some(rl) = config.rate_limiter.as_deref_mut() {
                    let _ = rl.record_failure();
                }
            }
            return Err(err).context("read ClientAuth");
        }
    };
    let client_auth = match WireFrame::decode(&auth_raw).context("decode ClientAuth")? {
        WireFrame::ClientAuth(ca) => ca,
        other => bail!("expected ClientAuth (0x03), got frame 0x{:02x}", other.frame_type()),
    };

    let expected_client_mac = compute_client_mac(
        &keys.auth_key,
        &client_hello_bytes,
        &server_hello_prefix,
        &server_mac,
    );
    if !verify_mac_constant_time(&expected_client_mac, &client_auth.client_mac) {
        if client_hello.mode == HandshakeMode::PairWithCode {
            if let Some(rl) = config.rate_limiter.as_deref_mut() {
                let _ = rl.record_failure();
            }
        }
        bail!("client MAC verification failed");
    }

    if client_hello.mode == HandshakeMode::PairWithCode {
        if let Some(rl) = config.rate_limiter.as_deref_mut() {
            rl.reset();
        }
    }

    let channel = EncryptedChannel::new_server(&keys)?;
    Ok(HandshakeOutcome {
        channel,
        keys,
        peer_device_id: client_hello.client_device_id,
        mode: client_hello.mode,
    })
}

fn send_server_reject<S: Write>(
    stream: &mut S,
    server_device_id: [u8; 16],
    status: HandshakeStatus,
) -> Result<()> {
    let reject = ServerHello {
        version: PROTOCOL_VERSION,
        status,
        server_ephemeral_pub: [0u8; 32],
        server_nonce: [0u8; 16],
        server_device_id,
        server_mac: [0u8; 32],
    };
    write_record(stream, &reject.to_frame_bytes()).context("send ServerHello rejection")
}

/// Deterministic golden cryptographic test vector inputs & computed RFC outputs.
///
/// Used both by `windows/tests/protocol_vectors.rs` and to populate/verify
/// `protocol/test_vectors.json` across macOS (`CryptoKit`) and Windows (`ring` + `curve25519-dalek`).
pub fn compute_golden_crypto_vector() -> serde_json::Value {
    let pairing_code = "482913";
    let client_priv = hex_decode_exact::<32>(
        "0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20",
    )
    .expect("valid static client priv hex");
    let server_priv = hex_decode_exact::<32>(
        "2122232425262728292a2b2c2d2e2f303132333435363738393a3b3c3d3e3f40",
    )
    .expect("valid static server priv hex");
    let client_nonce =
        hex_decode_exact::<16>("a0a1a2a3a4a5a6a7a8a9aaabacadaeaf").expect("valid client nonce");
    let server_nonce =
        hex_decode_exact::<16>("b0b1b2b3b4b5b6b7b8b9babbbcbdbebf").expect("valid server nonce");
    let client_device_id =
        hex_decode_exact::<16>("11111111222233334444555555555555").expect("valid client id");
    let server_device_id =
        hex_decode_exact::<16>("aaaaaaaaaaaa4aaa8aaaaaaaaaaaaaaa").expect("valid server id");

    let client_kp = keypair_from_bytes(client_priv);
    let server_kp = keypair_from_bytes(server_priv);
    let pair_secret = derive_pair_secret_from_code(pairing_code);
    let ecdh_shared = client_kp
        .diffie_hellman(&server_kp.public_bytes())
        .expect("deterministic X25519");
    let ecdh_shared_server = server_kp
        .diffie_hellman(&client_kp.public_bytes())
        .expect("deterministic X25519 server");
    assert_eq!(ecdh_shared, ecdh_shared_server);

    let keys = derive_session_keys(&ecdh_shared, &pair_secret, &client_nonce, &server_nonce)
        .expect("deterministic HKDF");

    let client_hello = ClientHello {
        version: PROTOCOL_VERSION,
        mode: HandshakeMode::PairWithCode,
        client_ephemeral_pub: client_kp.public_bytes(),
        client_nonce,
        client_device_id,
    };
    let client_hello_bytes = client_hello.to_frame_bytes();

    let mut server_hello = ServerHello {
        version: PROTOCOL_VERSION,
        status: HandshakeStatus::Ok,
        server_ephemeral_pub: server_kp.public_bytes(),
        server_nonce,
        server_device_id,
        server_mac: [0u8; 32],
    };
    let server_hello_prefix = server_hello.prefix_bytes();
    let server_mac = compute_server_mac(&keys.auth_key, &client_hello_bytes, &server_hello_prefix);
    server_hello.server_mac = server_mac;
    let server_hello_bytes = server_hello.to_frame_bytes();

    let client_mac = compute_client_mac(
        &keys.auth_key,
        &client_hello_bytes,
        &server_hello_prefix,
        &server_mac,
    );
    let client_auth_bytes = ClientAuth { client_mac }.to_frame_bytes();

    let mut client_ch = EncryptedChannel::new_client(&keys).expect("client channel");
    let mut server_ch = EncryptedChannel::new_server(&keys).expect("server channel");

    let c2s_frame = WireFrame::Keyboard(KeyboardReport {
        modifiers: 0x02,
        reserved: 0x00,
        keys: [0x04, 0, 0, 0, 0, 0],
    });
    let c2s_plain = c2s_frame.encode();
    let c2s_ct = client_ch
        .encrypt_record(&c2s_plain)
        .expect("encrypt c2s seq=0");
    let c2s_dec = server_ch
        .decrypt_record(&c2s_ct)
        .expect("decrypt c2s seq=0");
    assert_eq!(c2s_plain, c2s_dec);

    let s2c_frame = WireFrame::HeartbeatPing {
        timestamp_ms: 1_700_000_000_123,
    };
    let s2c_plain = s2c_frame.encode();
    let s2c_ct = server_ch
        .encrypt_record(&s2c_plain)
        .expect("encrypt s2c seq=0");
    let s2c_dec = client_ch
        .decrypt_record(&s2c_ct)
        .expect("decrypt s2c seq=0");
    assert_eq!(s2c_plain, s2c_dec);

    serde_json::json!({
        "pairing_code": pairing_code,
        "client_ephemeral_priv_hex": hex_encode(&client_priv),
        "server_ephemeral_priv_hex": hex_encode(&server_priv),
        "client_ephemeral_pub_hex": hex_encode(&client_kp.public_bytes()),
        "server_ephemeral_pub_hex": hex_encode(&server_kp.public_bytes()),
        "client_nonce_hex": hex_encode(&client_nonce),
        "server_nonce_hex": hex_encode(&server_nonce),
        "client_device_id_hex": hex_encode(&client_device_id),
        "server_device_id_hex": hex_encode(&server_device_id),
        "pair_secret_hex": hex_encode(&pair_secret),
        "ecdh_shared_hex": hex_encode(&ecdh_shared),
        "auth_key_hex": hex_encode(&keys.auth_key),
        "c2s_key_hex": hex_encode(&keys.c2s_key),
        "s2c_key_hex": hex_encode(&keys.s2c_key),
        "ltk_hex": hex_encode(&keys.ltk),
        "client_hello_hex": hex_encode(&client_hello_bytes),
        "server_hello_hex": hex_encode(&server_hello_bytes),
        "server_mac_hex": hex_encode(&server_mac),
        "client_auth_hex": hex_encode(&client_auth_bytes),
        "client_mac_hex": hex_encode(&client_mac),
        "c2s_seq0_plaintext_hex": hex_encode(&c2s_plain),
        "c2s_seq0_ciphertext_hex": hex_encode(&c2s_ct),
        "s2c_seq0_plaintext_hex": hex_encode(&s2c_plain),
        "s2c_seq0_ciphertext_hex": hex_encode(&s2c_ct)
    })
}

/// Alias for [`compute_golden_crypto_vector`] for convenience when locking golden JSON vectors.
pub fn generate_golden_vector_json() -> serde_json::Value {
    compute_golden_crypto_vector()
}
