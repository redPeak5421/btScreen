use crate::protocol::ClipboardTicketPayload;
use anyhow::{anyhow, ensure, Context};
use arboard::{Clipboard, Error as ArboardError, ImageData};
use std::borrow::Cow;
use std::io::Cursor;
use uuid::Uuid;

/// Maximum UTF-8 byte length eligible for inline zero-roundtrip clipboard tickets.
pub const INLINE_TEXT_LIMIT_BYTES: usize = 16_384;

/// Supported cross-device clipboard content variants.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ClipboardContent {
    Text(String),
    Png(Vec<u8>),
}

/// Manages reading/writing OS clipboard contents (UTF-8 text & PNG images) and
/// generating btScreen Wire Protocol v1 `ClipboardTicketPayload`s.
#[derive(Debug, Default, Clone)]
pub struct ClipboardManager;

impl ClipboardManager {
    pub fn new() -> Self {
        Self
    }

    /// Reads the current Windows clipboard contents, checking UTF-8 text first and
    /// falling back to bitmap image data encoded as PNG.
    ///
    /// Returns `Ok(None)` when the clipboard is empty or contains an unsupported format.
    pub fn read_current(&self) -> anyhow::Result<Option<ClipboardContent>> {
        let mut clipboard = Clipboard::new().context("failed to open system clipboard")?;

        match clipboard.get_text() {
            Ok(text) => {
                if !text.is_empty() {
                    return Ok(Some(ClipboardContent::Text(text)));
                }
            }
            Err(ArboardError::ContentNotAvailable) => {}
            Err(err) => {
                // Fall through to image check in case text conversion failed on non-text content.
                tracing::debug!("clipboard get_text unavailable: {err}");
            }
        }

        match clipboard.get_image() {
            Ok(img) => {
                let width = u32::try_from(img.width)
                    .context("clipboard image width exceeds u32::MAX")?;
                let height = u32::try_from(img.height)
                    .context("clipboard image height exceeds u32::MAX")?;
                let png_bytes = encode_rgba_to_png(width, height, img.bytes.as_ref())?;
                Ok(Some(ClipboardContent::Png(png_bytes)))
            }
            Err(ArboardError::ContentNotAvailable) => Ok(None),
            Err(err) => Err(anyhow!("failed to read clipboard image: {err}")),
        }
    }

    /// Writes UTF-8 text or a decoded PNG image into the OS clipboard.
    pub fn write_content(&self, content: &ClipboardContent) -> anyhow::Result<()> {
        let mut clipboard = Clipboard::new().context("failed to open system clipboard")?;

        match content {
            ClipboardContent::Text(text) => {
                clipboard
                    .set_text(text.as_str())
                    .map_err(|e| anyhow!("failed to write clipboard text: {e}"))?;
            }
            ClipboardContent::Png(png_bytes) => {
                let (width, height, rgba) = decode_png_to_rgba(png_bytes)?;
                let image = ImageData {
                    width: width as usize,
                    height: height as usize,
                    bytes: Cow::Owned(rgba),
                };
                clipboard
                    .set_image(image)
                    .map_err(|e| anyhow!("failed to write clipboard image: {e}"))?;
            }
        }

        Ok(())
    }

    /// Builds a `ClipboardTicketPayload` and raw transferable payload bytes for `content`.
    ///
    /// Small UTF-8 strings (`<= 16_384` bytes) are embedded in `inline_utf8` for instant
    /// zero-roundtrip paste; larger text payloads and all PNG images leave `inline_utf8 = None`
    /// so the peer pulls them lazily on demand.
    pub fn make_ticket(&self, content: &ClipboardContent) -> (ClipboardTicketPayload, Vec<u8>) {
        let ticket_id = Uuid::new_v4().to_string();

        match content {
            ClipboardContent::Text(text) => {
                let raw = text.as_bytes().to_vec();
                let inline_utf8 = if raw.len() <= INLINE_TEXT_LIMIT_BYTES {
                    Some(text.clone())
                } else {
                    None
                };
                let payload = ClipboardTicketPayload {
                    ticket_id,
                    mime_types: vec!["text/plain".to_string()],
                    byte_length: raw.len() as u64,
                    inline_utf8,
                };
                (payload, raw)
            }
            ClipboardContent::Png(png_bytes) => {
                let payload = ClipboardTicketPayload {
                    ticket_id,
                    mime_types: vec!["image/png".to_string()],
                    byte_length: png_bytes.len() as u64,
                    inline_utf8: None,
                };
                (payload, png_bytes.clone())
            }
        }
    }
}

/// Encodes row-major 8-bit RGBA pixels into a PNG byte buffer.
pub fn encode_rgba_to_png(width: u32, height: u32, rgba: &[u8]) -> anyhow::Result<Vec<u8>> {
    ensure!(width > 0 && height > 0, "PNG dimensions must be non-zero");
    let expected_len = (width as usize)
        .checked_mul(height as usize)
        .and_then(|px| px.checked_mul(4))
        .ok_or_else(|| anyhow!("PNG image dimensions overflow"))?;
    ensure!(
        rgba.len() == expected_len,
        "RGBA buffer length mismatch: got {}, expected {}",
        rgba.len(),
        expected_len
    );

    let mut out = Vec::new();
    {
        let mut encoder = png::Encoder::new(&mut out, width, height);
        encoder.set_color(png::ColorType::Rgba);
        encoder.set_depth(png::BitDepth::Eight);
        let mut writer = encoder
            .write_header()
            .context("failed to write PNG header")?;
        writer
            .write_image_data(rgba)
            .context("failed to encode RGBA pixels to PNG")?;
    }
    Ok(out)
}

/// Decodes a PNG byte slice (supporting RGB, RGBA, Grayscale, GrayscaleAlpha, Indexed, and
/// 16-bit variants) into row-major 8-bit RGBA pixels `(width, height, rgba_bytes)`.
pub fn decode_png_to_rgba(png_bytes: &[u8]) -> anyhow::Result<(u32, u32, Vec<u8>)> {
    let mut decoder = png::Decoder::new(Cursor::new(png_bytes));
    decoder.set_transformations(
        png::Transformations::EXPAND | png::Transformations::STRIP_16 | png::Transformations::ALPHA,
    );

    let mut reader = decoder
        .read_info()
        .context("failed to parse PNG header")?;
    let mut buf = vec![0u8; reader.output_buffer_size()];
    let info = reader
        .next_frame(&mut buf)
        .context("failed to decode PNG frame")?;
    let frame = &buf[..info.buffer_size()];

    let pixel_count = (info.width as usize)
        .checked_mul(info.height as usize)
        .ok_or_else(|| anyhow!("decoded PNG dimensions overflow"))?;

    let rgba = match info.color_type {
        png::ColorType::Rgba => frame.to_vec(),
        png::ColorType::Rgb => {
            let mut out = Vec::with_capacity(pixel_count * 4);
            for chunk in frame.chunks_exact(3) {
                out.extend_from_slice(&[chunk[0], chunk[1], chunk[2], 255]);
            }
            out
        }
        png::ColorType::GrayscaleAlpha => {
            let mut out = Vec::with_capacity(pixel_count * 4);
            for chunk in frame.chunks_exact(2) {
                out.extend_from_slice(&[chunk[0], chunk[0], chunk[0], chunk[1]]);
            }
            out
        }
        png::ColorType::Grayscale => {
            let mut out = Vec::with_capacity(pixel_count * 4);
            for &g in frame {
                out.extend_from_slice(&[g, g, g, 255]);
            }
            out
        }
        png::ColorType::Indexed => {
            return Err(anyhow!(
                "unexpected Indexed PNG color type after EXPAND transformation"
            ));
        }
    };

    Ok((info.width, info.height, rgba))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn make_ticket_inlines_small_utf8_text() {
        let mgr = ClipboardManager::new();
        let text = "Hello from btScreen Windows Agent! 你好".to_string();
        let (ticket, bytes) = mgr.make_ticket(&ClipboardContent::Text(text.clone()));

        assert!(Uuid::parse_str(&ticket.ticket_id).is_ok());
        assert_eq!(ticket.mime_types, vec!["text/plain".to_string()]);
        assert_eq!(ticket.byte_length, text.len() as u64);
        assert_eq!(ticket.inline_utf8.as_deref(), Some(text.as_str()));
        assert_eq!(bytes, text.as_bytes());
    }

    #[test]
    fn make_ticket_boundary_at_16384_bytes_inline_vs_lazy() {
        let mgr = ClipboardManager::new();

        let exact = "a".repeat(INLINE_TEXT_LIMIT_BYTES);
        let (ticket_exact, bytes_exact) = mgr.make_ticket(&ClipboardContent::Text(exact.clone()));
        assert_eq!(ticket_exact.inline_utf8.as_deref(), Some(exact.as_str()));
        assert_eq!(ticket_exact.byte_length, INLINE_TEXT_LIMIT_BYTES as u64);
        assert_eq!(bytes_exact.len(), INLINE_TEXT_LIMIT_BYTES);

        let large = "b".repeat(INLINE_TEXT_LIMIT_BYTES + 1);
        let (ticket_large, bytes_large) = mgr.make_ticket(&ClipboardContent::Text(large.clone()));
        assert_eq!(ticket_large.inline_utf8, None);
        assert_eq!(ticket_large.mime_types, vec!["text/plain".to_string()]);
        assert_eq!(
            ticket_large.byte_length,
            (INLINE_TEXT_LIMIT_BYTES + 1) as u64
        );
        assert_eq!(bytes_large, large.as_bytes());
    }

    #[test]
    fn make_ticket_png_is_always_lazy() {
        let mgr = ClipboardManager::new();
        let rgba = [255u8, 0, 0, 255, 0, 255, 0, 255];
        let png_bytes = encode_rgba_to_png(2, 1, &rgba).expect("encode png");

        let (ticket, raw) = mgr.make_ticket(&ClipboardContent::Png(png_bytes.clone()));
        assert!(Uuid::parse_str(&ticket.ticket_id).is_ok());
        assert_eq!(ticket.mime_types, vec!["image/png".to_string()]);
        assert_eq!(ticket.byte_length, png_bytes.len() as u64);
        assert_eq!(ticket.inline_utf8, None);
        assert_eq!(raw, png_bytes);
    }

    #[test]
    fn png_encode_decode_roundtrip_rgba_and_rgb() {
        let rgba = vec![
            255, 0, 0, 255, // red
            0, 255, 0, 128, // translucent green
            0, 0, 255, 255, // blue
            255, 255, 255, 0, // transparent white
        ];
        let encoded = encode_rgba_to_png(2, 2, &rgba).expect("encode rgba");
        let (w, h, decoded) = decode_png_to_rgba(&encoded).expect("decode rgba");
        assert_eq!((w, h), (2, 2));
        assert_eq!(decoded, rgba);

        // Also test decoding an RGB (3-channel) PNG into 4-channel RGBA
        let mut rgb_png = Vec::new();
        {
            let mut enc = png::Encoder::new(&mut rgb_png, 2, 1);
            enc.set_color(png::ColorType::Rgb);
            enc.set_depth(png::BitDepth::Eight);
            let mut w = enc.write_header().expect("rgb header");
            w.write_image_data(&[10, 20, 30, 40, 50, 60])
                .expect("rgb data");
        }
        let (rw, rh, decoded_rgb) = decode_png_to_rgba(&rgb_png).expect("decode rgb");
        assert_eq!((rw, rh), (2, 1));
        assert_eq!(decoded_rgb, vec![10, 20, 30, 255, 40, 50, 60, 255]);
    }
}
