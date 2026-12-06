import Foundation
import Compression
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// MARK: - Chunk Compression Algorithm & Errors (§5.2.2–§5.2.3)

/// Per-chunk payload compression algorithm negotiated in Wire Protocol v1.1.
public enum ChunkCompressionAlgorithm: String, CaseIterable, Codable, Equatable, Sendable {
    case none  = "none"
    case lz4   = "lz4"
    case lzfse = "lzfse"

    fileprivate var appleCompressionAlgorithm: compression_algorithm? {
        switch self {
        case .none:  return nil
        case .lz4:   return COMPRESSION_LZ4_RAW
        case .lzfse: return COMPRESSION_LZFSE
        }
    }
}

/// Errors thrown while decompressing Wire Protocol v1.1 chunk payloads.
public enum PayloadCompressionError: Error, Equatable, LocalizedError, Sendable {
    case truncatedHeader(actual: Int)
    case outputExceedsLimit(declared: Int, limit: Int)
    case corruptedPayload
    case decompressionFailed
    case lengthMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .truncatedHeader(let actual):
            return "Compressed chunk missing 4-byte length prefix (actual: \(actual) bytes)"
        case .outputExceedsLimit(let declared, let limit):
            return "Declared uncompressed chunk length \(declared) exceeds safety limit \(limit)"
        case .corruptedPayload:
            return "Compressed chunk payload is empty or corrupted"
        case .decompressionFailed:
            return "Apple Compression decoder rejected compressed chunk payload"
        case .lengthMismatch(let expected, let actual):
            return "Decompressed chunk length mismatch: expected \(expected), got \(actual)"
        }
    }
}

// MARK: - Payload Compression & BLE Clipboard Image Optimization (§5.2.1–§5.2.3)

public enum PayloadCompression {
    /// Default 16 MiB decompressed chunk ceiling matching Wire Protocol v1 max record size.
    public static let defaultMaxOutputBytes: Int = 16_777_216

    /// Lowercase file extensions that are already entropy-compressed and should bypass LZ4/LZFSE.
    private static let incompressibleExtensions: Set<String> = [
        // Required per §5.2.2
        "zip", "png", "jpg", "jpeg", "webp", "heic", "mp4", "mov",
        "dmg", "pkg", "gz", "xz", "zst", "7z", "pdf",
        // Closely related already-compressed formats
        "heif", "avif", "gif", "m4v", "mkv", "webm", "mp3", "aac", "m4a", "flac", "ogg", "opus",
        "gzip", "tgz", "bz2", "zstd", "rar", "br", "lz4", "woff", "woff2",
        "docx", "xlsx", "pptx", "epub", "ipa", "apk", "jar"
    ]

    /// Compresses `data` with `algorithm` and prepends `[4B BE uncompressed_len]` per §5.2.3.
    /// Returns `nil` for `.none`, empty input, or whenever the framed compressed output is
    /// not strictly smaller than the raw input (incompressible bypass).
    public static func compressChunk(_ data: Data, algorithm: ChunkCompressionAlgorithm) -> Data? {
        guard let appleAlg = algorithm.appleCompressionAlgorithm else {
            return nil
        }
        guard !data.isEmpty, data.count <= Int(UInt32.max) else {
            return nil
        }
        // Framed output needs 4 bytes for the length prefix plus >=1 byte compressed body.
        guard data.count > 5 else {
            return nil
        }

        let destinationCapacity = data.count
        var dstBuffer = [UInt8](repeating: 0, count: destinationCapacity)

        let compressedSize: Int = data.withUnsafeBytes { srcRaw in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return dstBuffer.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstPtr = dstBuf.baseAddress else {
                    return 0
                }
                return compression_encode_buffer(
                    dstPtr,
                    destinationCapacity,
                    srcPtr,
                    data.count,
                    nil,
                    appleAlg
                )
            }
        }

        // Bypass compression if encoding failed or framed size >= raw size.
        guard compressedSize > 0, (4 + compressedSize) < data.count else {
            return nil
        }

        let rawLen = UInt32(data.count)
        var framed = Data(capacity: 4 + compressedSize)
        framed.append(UInt8((rawLen >> 24) & 0xFF))
        framed.append(UInt8((rawLen >> 16) & 0xFF))
        framed.append(UInt8((rawLen >> 8) & 0xFF))
        framed.append(UInt8(rawLen & 0xFF))
        framed.append(contentsOf: dstBuffer.prefix(compressedSize))
        return framed
    }

    /// Decompresses a chunk formatted as `[4B BE uncompressed_len][compressed_bytes]` per §5.2.3.
    public static func decompressChunk(
        _ framed: Data,
        algorithm: ChunkCompressionAlgorithm,
        maxOutputBytes: Int = defaultMaxOutputBytes
    ) throws -> Data {
        guard let appleAlg = algorithm.appleCompressionAlgorithm else {
            guard framed.count <= maxOutputBytes else {
                throw PayloadCompressionError.outputExceedsLimit(declared: framed.count, limit: maxOutputBytes)
            }
            return framed
        }

        guard framed.count >= 4 else {
            throw PayloadCompressionError.truncatedHeader(actual: framed.count)
        }

        let s = framed.startIndex
        let declaredLenU32 = (UInt32(framed[s]) << 24)
            | (UInt32(framed[s + 1]) << 16)
            | (UInt32(framed[s + 2]) << 8)
            | UInt32(framed[s + 3])
        let declaredLen = Int(declaredLenU32)

        guard declaredLen <= maxOutputBytes else {
            throw PayloadCompressionError.outputExceedsLimit(declared: declaredLen, limit: maxOutputBytes)
        }

        let payloadStart = framed.index(s, offsetBy: 4)
        let compressedSlice = framed[payloadStart..<framed.endIndex]

        if declaredLen == 0 {
            guard compressedSlice.isEmpty else {
                throw PayloadCompressionError.corruptedPayload
            }
            return Data()
        }

        guard !compressedSlice.isEmpty else {
            throw PayloadCompressionError.corruptedPayload
        }

        // Allocate 1 extra sentinel byte so over-expanding streams don't silently match `declaredLen`.
        let dstCapacity = declaredLen + 1
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)

        let decodedSize: Int = compressedSlice.withUnsafeBytes { srcRaw in
            guard let srcPtr = srcRaw.bindMemory(to: UInt8.self).baseAddress else {
                return 0
            }
            return dstBuffer.withUnsafeMutableBufferPointer { dstBuf in
                guard let dstPtr = dstBuf.baseAddress else {
                    return 0
                }
                return compression_decode_buffer(
                    dstPtr,
                    dstCapacity,
                    srcPtr,
                    compressedSlice.count,
                    nil,
                    appleAlg
                )
            }
        }

        guard decodedSize > 0 else {
            throw PayloadCompressionError.decompressionFailed
        }
        guard decodedSize == declaredLen else {
            throw PayloadCompressionError.lengthMismatch(expected: declaredLen, actual: decodedSize)
        }

        return Data(dstBuffer.prefix(decodedSize))
    }

    /// Smart file compression heuristic (§5.2.2): returns `false` for already-compressed
    /// media/archive/package formats and `true` for compressible text/code/tar/bmp/log/json/csv.
    public static func shouldCompressFile(filename: String) -> Bool {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let ext = URL(fileURLWithPath: trimmed).pathExtension.lowercased()
        if ext.isEmpty {
            return true
        }
        return !incompressibleExtensions.contains(ext)
    }

    /// Optimizes a clipboard image for low-bandwidth BLE transmission (§3.1.3 & §5.2.1):
    /// downscales oversized Retina images to `maxDimension` when needed and selects the smallest
    /// supported compact representation (WebP if encoder available, JPEG for opaque screenshots,
    /// resized PNG, or original PNG if already smallest).
    public static func compressClipboardImageForBLE(
        _ imageData: Data,
        maxDimension: Int = 1920
    ) -> (data: Data, mimeType: String, compression: String) {
        guard !imageData.isEmpty,
              let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let originalImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return (data: imageData, mimeType: "image/png", compression: "none")
        }

        let origWidth = originalImage.width
        let origHeight = originalImage.height
        let longestEdge = max(origWidth, origHeight)
        let shouldResize = maxDimension > 0 && longestEdge > maxDimension

        let workingImage: CGImage
        if shouldResize, let scaled = downscaleImage(source: source, maxDimension: maxDimension) {
            workingImage = scaled
        } else {
            workingImage = originalImage
        }

        let isOpaque = !imageHasNonOpaqueAlpha(workingImage)
        var best: (data: Data, mimeType: String, compression: String) = (
            data: imageData,
            mimeType: "image/png",
            compression: "none"
        )

        // If the image was downscaled, prefer resized representations first so huge Retina
        // screenshots are bounded to `maxDimension` even if the source PNG was very flat.
        var candidates: [(data: Data, mimeType: String, compression: String)] = []

        // 1. WebP if ImageIO exposes a WebP destination encoder on this macOS version.
        if let webpData = encodeCGImage(
            workingImage,
            typeIdentifier: UTType.webP.identifier,
            lossyQuality: 0.88
        ) {
            candidates.append((data: webpData, mimeType: "image/webp", compression: "webp"))
        }

        // 2. High-quality JPEG for opaque images (typical macOS screenshots).
        if isOpaque,
           let jpegData = encodeCGImage(
               workingImage,
               typeIdentifier: UTType.jpeg.identifier,
               lossyQuality: 0.85
           ) {
            candidates.append((data: jpegData, mimeType: "image/jpeg", compression: "jpeg"))
        }

        // 3. Resized PNG fallback (preserves alpha and enforces maxDimension bound).
        if shouldResize,
           let resizedPNG = encodeCGImage(
               workingImage,
               typeIdentifier: UTType.png.identifier,
               lossyQuality: nil
           ) {
            candidates.append((data: resizedPNG, mimeType: "image/png", compression: "png_resized"))
        }

        // Pick the smallest candidate strictly smaller than the original PNG (never inflate).
        for candidate in candidates where candidate.data.count < best.data.count {
            best = candidate
        }

        return best
    }

    // MARK: - Private ImageIO Helpers

    private static func downscaleImage(source: CGImageSource, maxDimension: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func encodeCGImage(
        _ image: CGImage,
        typeIdentifier: String,
        lossyQuality: Double?
    ) -> Data? {
        let supported = (CGImageDestinationCopyTypeIdentifiers() as? [String]) ?? []
        guard supported.contains(typeIdentifier) else {
            return nil
        }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData,
            typeIdentifier as CFString,
            1,
            nil
        ) else {
            return nil
        }

        var props: [CFString: Any] = [:]
        if let q = lossyQuality {
            props[kCGImageDestinationLossyCompressionQuality] = q
        }
        CGImageDestinationAddImage(dest, image, props.isEmpty ? nil : props as CFDictionary)
        guard CGImageDestinationFinalize(dest), mutableData.length > 0 else {
            return nil
        }
        return mutableData as Data
    }

    private static func imageHasNonOpaqueAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast:
            return false
        default:
            break
        }
        // Sample-check an RGBA render only if alpha channel exists; keep bounded for speed.
        let width = min(image.width, 64)
        let height = min(image.height, 64)
        guard width > 0, height > 0 else { return false }

        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 255, count: bytesPerRow * height)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let drawn: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return true }

        // Check every alpha byte; if any pixel has alpha < 255, treat image as transparent.
        var idx = 3
        while idx < pixels.count {
            if pixels[idx] < 255 {
                return true
            }
            idx += 4
        }
        return false
    }
}
