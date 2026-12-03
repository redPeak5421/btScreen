use crate::protocol::FileOfferPayload;
use anyhow::{anyhow, bail, ensure, Context};
use ring::digest::{Context as DigestContext, SHA256};
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::Write;
use std::path::{Path, PathBuf};
use uuid::Uuid;

/// Default fallback filename when an offered filename is empty or fully stripped by sanitization.
const FALLBACK_FILENAME: &str = "btscreen_file.bin";

/// Windows reserved DOS device names (case-insensitive) that cannot be used as file stems.
const WINDOWS_RESERVED_STEMS: &[&str] = &[
    "CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8",
    "COM9", "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9",
];

struct ActiveTransfer {
    sanitized_filename: String,
    part_path: PathBuf,
    file: File,
    expected_total_bytes: u64,
    received_bytes: u64,
    expected_sha256_hex: String,
    expected_seq: u32,
    hasher: DigestContext,
}

/// Streaming verified file receiver for cross-device drag-and-drop / file offers.
///
/// Streams incoming `FileChunk` frames to `<download_dir>/.part-<uuid>`, incrementally
/// computes SHA-256 via `ring::digest::SHA256`, verifies byte length & digest on the final
/// chunk, handles duplicate filename disambiguation (`name (1).ext`), and atomically renames
/// into `download_dir` (deleting `.part` on any error or checksum mismatch).
pub struct FileReceiver {
    download_dir: PathBuf,
    active: HashMap<[u8; 16], ActiveTransfer>,
}

impl FileReceiver {
    pub fn new(download_dir: PathBuf) -> Self {
        Self {
            download_dir,
            active: HashMap::new(),
        }
    }

    /// Returns the default btScreen Downloads directory (`<Downloads>/btScreen`).
    pub fn default_download_dir() -> PathBuf {
        dirs::download_dir()
            .unwrap_or_else(std::env::temp_dir)
            .join("btScreen")
    }

    /// Returns the configured destination directory.
    pub fn download_dir(&self) -> &Path {
        &self.download_dir
    }

    /// Starts receiving a new file transfer described by `offer`.
    pub fn begin_offer(&mut self, offer: FileOfferPayload) -> anyhow::Result<()> {
        let transfer_uuid = Uuid::parse_str(offer.transfer_id.trim())
            .with_context(|| format!("invalid transfer_id UUID '{}'", offer.transfer_id))?;
        let transfer_id = *transfer_uuid.as_bytes();

        let expected_sha256_hex = offer.sha256_hex.trim().to_ascii_lowercase();
        ensure!(
            expected_sha256_hex.len() == 64
                && expected_sha256_hex.bytes().all(|b| b.is_ascii_hexdigit()),
            "invalid sha256_hex in FileOfferPayload"
        );

        let sanitized_filename = sanitize_filename(&offer.filename);

        fs::create_dir_all(&self.download_dir).with_context(|| {
            format!(
                "failed to create download directory '{}'",
                self.download_dir.display()
            )
        })?;

        // Clean up any pre-existing partial transfer with the same UUID.
        if let Some(old) = self.active.remove(&transfer_id) {
            drop(old.file);
            let _ = fs::remove_file(&old.part_path);
        }

        let part_path = self
            .download_dir
            .join(format!(".part-{}", transfer_uuid.hyphenated()));
        let file = File::create(&part_path).with_context(|| {
            format!("failed to create partial file '{}'", part_path.display())
        })?;

        self.active.insert(
            transfer_id,
            ActiveTransfer {
                sanitized_filename,
                part_path,
                file,
                expected_total_bytes: offer.total_bytes,
                received_bytes: 0,
                expected_sha256_hex,
                expected_seq: 0,
                hasher: DigestContext::new(&SHA256),
            },
        );

        Ok(())
    }

    /// Appends a sequenced chunk to an active transfer.
    ///
    /// Returns `Ok(None)` for intermediate chunks, or `Ok(Some(final_path))` when `is_final`
    /// succeeds byte-length & SHA-256 verification and atomic rename. Any mismatch or I/O error
    /// closes and deletes the temporary `.part` file.
    pub fn push_chunk(
        &mut self,
        transfer_id: [u8; 16],
        seq: u32,
        is_final: bool,
        data: &[u8],
    ) -> anyhow::Result<Option<PathBuf>> {
        let Some(mut transfer) = self.active.remove(&transfer_id) else {
            bail!("unknown transfer_id {}", Uuid::from_bytes(transfer_id));
        };

        let cleanup_part = |t: ActiveTransfer| {
            let part = t.part_path;
            drop(t.file);
            let _ = fs::remove_file(&part);
        };

        if seq != transfer.expected_seq {
            let expected = transfer.expected_seq;
            cleanup_part(transfer);
            bail!("out-of-order file chunk: got seq {seq}, expected {expected}");
        }
        transfer.expected_seq = transfer.expected_seq.saturating_add(1);

        let Some(next_total) = transfer.received_bytes.checked_add(data.len() as u64) else {
            cleanup_part(transfer);
            return Err(anyhow!("file transfer byte count overflow"));
        };
        if next_total > transfer.expected_total_bytes {
            let expected = transfer.expected_total_bytes;
            cleanup_part(transfer);
            bail!(
                "file transfer exceeded offered size: received {next_total} > expected {expected}"
            );
        }

        if let Err(err) = transfer.file.write_all(data) {
            cleanup_part(transfer);
            return Err(err).context("failed to write file chunk to partial file");
        }
        transfer.hasher.update(data);
        transfer.received_bytes = next_total;

        if !is_final {
            self.active.insert(transfer_id, transfer);
            return Ok(None);
        }

        // Finalize: flush and drop file handle before rename/delete (required on Windows).
        let flush_res = transfer.file.flush();
        let ActiveTransfer {
            sanitized_filename,
            part_path,
            file,
            expected_total_bytes,
            received_bytes,
            expected_sha256_hex,
            hasher,
            ..
        } = transfer;
        drop(file);

        if let Err(err) = flush_res {
            let _ = fs::remove_file(&part_path);
            return Err(err).context("failed to flush partial file");
        }

        if received_bytes != expected_total_bytes {
            let _ = fs::remove_file(&part_path);
            bail!(
                "file size mismatch: received {received_bytes} bytes, expected {expected_total_bytes}"
            );
        }

        let digest = hasher.finish();
        let actual_hex = encode_hex_lower(digest.as_ref());
        if actual_hex != expected_sha256_hex {
            let _ = fs::remove_file(&part_path);
            bail!(
                "SHA-256 checksum mismatch: actual {actual_hex}, expected {expected_sha256_hex}"
            );
        }

        let final_path = resolve_unique_path(&self.download_dir, &sanitized_filename);
        if let Err(err) = fs::rename(&part_path, &final_path) {
            let _ = fs::remove_file(&part_path);
            return Err(err).with_context(|| {
                format!(
                    "failed to move verified file '{}' to '{}'",
                    part_path.display(),
                    final_path.display()
                )
            });
        }

        Ok(Some(final_path))
    }

    /// Cancels an in-progress transfer and deletes its partial file.
    pub fn cancel_transfer(&mut self, transfer_id: [u8; 16]) {
        if let Some(transfer) = self.active.remove(&transfer_id) {
            drop(transfer.file);
            let _ = fs::remove_file(&transfer.part_path);
        }
    }
}

impl Drop for FileReceiver {
    fn drop(&mut self) {
        for (_, transfer) in self.active.drain() {
            drop(transfer.file);
            let _ = fs::remove_file(&transfer.part_path);
        }
    }
}

/// Strictly sanitizes an untrusted filename from a remote peer for safe Windows storage.
///
/// Strips directory components (`/` and `\`), neutralizes `..` traversal, replaces or removes
/// Windows reserved characters (`<>:"/\|?*`) and control bytes, protects against Windows DOS
/// device names (`CON`, `NUL`, `COM1`, ...), and falls back to `"btscreen_file.bin"`.
pub fn sanitize_filename(raw: &str) -> String {
    // Take only the last non-empty path component across both Unix and Windows separators.
    let leaf = raw
        .rsplit(['/', '\\'])
        .find(|seg| !seg.trim().is_empty())
        .unwrap_or("");

    let mut cleaned = String::with_capacity(leaf.len());
    for ch in leaf.chars() {
        let is_forbidden = matches!(ch, '<' | '>' | ':' | '"' | '/' | '\\' | '|' | '?' | '*')
            || ch.is_control();
        if !is_forbidden {
            cleaned.push(ch);
        }
    }

    // Windows forbids trailing spaces and trailing dots in filenames; also strip leading dots/spaces
    // BEFORE neutralizing interior `..` so dot-only names like `"..."` fall back cleanly.
    let pre_trimmed = cleaned.trim_matches(|c: char| c.is_whitespace() || c == '.');
    if pre_trimmed.is_empty() {
        return FALLBACK_FILENAME.to_string();
    }
    let mut cleaned = pre_trimmed.to_string();

    // Neutralize any remaining interior parent-directory sequences.
    while cleaned.contains("..") {
        cleaned = cleaned.replace("..", "_");
    }

    let trimmed = cleaned.trim_matches(|c: char| c.is_whitespace() || c == '.');
    if trimmed.is_empty() {
        return FALLBACK_FILENAME.to_string();
    }

    let mut result = trimmed.to_string();

    // Guard against Windows reserved device names (e.g., "CON", "NUL.txt", "COM1.bin").
    let stem_upper = result
        .split('.')
        .next()
        .unwrap_or("")
        .to_ascii_uppercase();
    if WINDOWS_RESERVED_STEMS.contains(&stem_upper.as_str()) {
        result.insert(0, '_');
    }

    // Cap overly long filenames safely while preserving extension if present.
    if result.len() > 200 {
        result = truncate_preserving_ext(&result, 200);
    }

    if result.is_empty() {
        FALLBACK_FILENAME.to_string()
    } else {
        result
    }
}

fn truncate_preserving_ext(name: &str, max_bytes: usize) -> String {
    if let Some((stem, ext)) = split_stem_ext(name) {
        if !ext.is_empty() && ext.len() + 2 < max_bytes {
            let budget = max_bytes - ext.len() - 1;
            let mut cut = 0;
            for (idx, ch) in stem.char_indices() {
                if idx + ch.len_utf8() > budget {
                    break;
                }
                cut = idx + ch.len_utf8();
            }
            if cut > 0 {
                return format!("{}.{ext}", &stem[..cut]);
            }
        }
    }

    let mut cut = 0;
    for (idx, ch) in name.char_indices() {
        if idx + ch.len_utf8() > max_bytes {
            break;
        }
        cut = idx + ch.len_utf8();
    }
    name[..cut].to_string()
}

fn split_stem_ext(filename: &str) -> Option<(&str, &str)> {
    let dot = filename.rfind('.')?;
    if dot == 0 || dot + 1 >= filename.len() {
        None
    } else {
        Some((&filename[..dot], &filename[dot + 1..]))
    }
}

fn resolve_unique_path(dir: &Path, filename: &str) -> PathBuf {
    let initial = dir.join(filename);
    if !initial.exists() {
        return initial;
    }

    let (stem, ext_opt) = match split_stem_ext(filename) {
        Some((s, e)) => (s, Some(e)),
        None => (filename, None),
    };

    for counter in 1u32..=10_000 {
        let candidate_name = match ext_opt {
            Some(ext) => format!("{stem} ({counter}).{ext}"),
            None => format!("{stem} ({counter})"),
        };
        let candidate = dir.join(candidate_name);
        if !candidate.exists() {
            return candidate;
        }
    }

    dir.join(format!("{}-{filename}", Uuid::new_v4().simple()))
}

fn encode_hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_test_dir(label: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "btscreen_drag_drop_test_{label}_{}",
            Uuid::new_v4().simple()
        ));
        fs::create_dir_all(&dir).expect("create temp test dir");
        dir
    }

    fn sha256_hex(data: &[u8]) -> String {
        let digest = ring::digest::digest(&SHA256, data);
        encode_hex_lower(digest.as_ref())
    }

    #[test]
    fn valid_multi_chunk_transfer_verifies_sha256_and_writes_file() {
        let dir = temp_test_dir("valid");
        let mut rx = FileReceiver::new(dir.clone());

        let payload = b"btScreen multi-chunk streaming payload with integrity check!".to_vec();
        let tid = Uuid::new_v4();
        let offer = FileOfferPayload {
            transfer_id: tid.to_string(),
            filename: "report.pdf".to_string(),
            total_bytes: payload.len() as u64,
            // Verify case-insensitive hex matching (uppercase)
            sha256_hex: sha256_hex(&payload).to_ascii_uppercase(),
        };

        rx.begin_offer(offer).expect("begin_offer");
        assert_eq!(
            rx.push_chunk(*tid.as_bytes(), 0, false, &payload[..20])
                .expect("chunk 0"),
            None
        );
        assert_eq!(
            rx.push_chunk(*tid.as_bytes(), 1, false, &payload[20..40])
                .expect("chunk 1"),
            None
        );
        let saved = rx
            .push_chunk(*tid.as_bytes(), 2, true, &payload[40..])
            .expect("chunk 2")
            .expect("final path");

        assert_eq!(saved, dir.join("report.pdf"));
        assert_eq!(fs::read(&saved).expect("read saved"), payload);
        // No leftover .part file
        assert!(!dir.join(format!(".part-{}", tid.hyphenated())).exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn checksum_mismatch_cleans_up_partial_file() {
        let dir = temp_test_dir("mismatch");
        let mut rx = FileReceiver::new(dir.clone());

        let payload = b"corrupted payload bytes";
        let tid = Uuid::new_v4();
        let offer = FileOfferPayload {
            transfer_id: tid.to_string(),
            filename: "bad.bin".to_string(),
            total_bytes: payload.len() as u64,
            sha256_hex: "0".repeat(64),
        };

        rx.begin_offer(offer).expect("begin_offer");
        let err = rx
            .push_chunk(*tid.as_bytes(), 0, true, payload)
            .expect_err("checksum mismatch must fail");
        assert!(err.to_string().contains("SHA-256"));

        assert!(!dir.join("bad.bin").exists());
        assert!(!dir.join(format!(".part-{}", tid.hyphenated())).exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn sanitize_filename_blocks_path_traversal_and_reserved_chars() {
        assert_eq!(
            sanitize_filename("../../Windows/System32/evil.exe"),
            "evil.exe"
        );
        assert_eq!(
            sanitize_filename(r"C:\Users\victim\..\secret:file*?.txt"),
            "secretfile.txt"
        );
        assert_eq!(sanitize_filename("..."), "btscreen_file.bin");
        assert_eq!(sanitize_filename("   "), "btscreen_file.bin");
        assert_eq!(sanitize_filename("<>:\"|?*"), "btscreen_file.bin");
        assert_eq!(sanitize_filename("CON.txt"), "_CON.txt");
        assert_eq!(sanitize_filename("nul"), "_nul");
        assert_eq!(sanitize_filename("a..b.tar.gz"), "a_b.tar.gz");
    }

    #[test]
    fn duplicate_filenames_disambiguate_with_numbered_suffixes() {
        let dir = temp_test_dir("dup");
        let mut rx = FileReceiver::new(dir.clone());

        let data = b"hello duplicate";
        let hash = sha256_hex(data);

        let mut saved_paths = Vec::new();
        for _ in 0..3 {
            let tid = Uuid::new_v4();
            rx.begin_offer(FileOfferPayload {
                transfer_id: tid.to_string(),
                filename: "notes.txt".to_string(),
                total_bytes: data.len() as u64,
                sha256_hex: hash.clone(),
            })
            .expect("begin");
            let path = rx
                .push_chunk(*tid.as_bytes(), 0, true, data)
                .expect("push")
                .expect("final");
            saved_paths.push(path);
        }

        assert_eq!(saved_paths[0], dir.join("notes.txt"));
        assert_eq!(saved_paths[1], dir.join("notes (1).txt"));
        assert_eq!(saved_paths[2], dir.join("notes (2).txt"));

        // Also test extensionless duplicate
        for expected in ["README", "README (1)"] {
            let tid = Uuid::new_v4();
            rx.begin_offer(FileOfferPayload {
                transfer_id: tid.to_string(),
                filename: "README".to_string(),
                total_bytes: data.len() as u64,
                sha256_hex: hash.clone(),
            })
            .expect("begin");
            let path = rx
                .push_chunk(*tid.as_bytes(), 0, true, data)
                .expect("push")
                .expect("final");
            assert_eq!(path, dir.join(expected));
        }

        let _ = fs::remove_dir_all(&dir);
    }
}
