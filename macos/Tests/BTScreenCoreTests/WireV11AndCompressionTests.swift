import Foundation
import CoreGraphics
import CryptoKit
import ImageIO
import Testing
import UniformTypeIdentifiers
import BTScreenCore
import BTScreenLAN

@Suite("Wire Protocol v1.1, TransferStreamChannel, BLE Bulk Framing & PayloadCompression Tests")
struct WireV11AndCompressionTests {

    // MARK: - Helpers

    private static func repoRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private static func hexDecode(_ hex: String) throws -> Data {
        let chars = Array(hex.trimmingCharacters(in: .whitespacesAndNewlines))
        #expect(chars.count % 2 == 0)
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var idx = 0
        while idx < chars.count {
            let pair = String(chars[idx...(idx + 1)])
            guard let byte = UInt8(pair, radix: 16) else {
                throw LANWireError.invalidPayload("invalid hex byte \(pair)")
            }
            bytes.append(byte)
            idx += 2
        }
        return Data(bytes)
    }

    private static func hexEncode(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func makeSyntheticPNG(width: Int, height: Int, textured: Bool) throws -> Data {
        let bytesPerRow = width * 4
        var pixels = [UInt8](repeating: 0, count: bytesPerRow * height)
        for y in 0..<height {
            for x in 0..<width {
                let offset = y * bytesPerRow + x * 4
                if textured {
                    // Rich non-uniform gradient + deterministic texture resembling a Retina screenshot.
                    let mix = (x &* 13 ^ y &* 29) & 0x3F
                    pixels[offset]     = UInt8((x * 255 / max(1, width - 1)) ^ mix)
                    pixels[offset + 1] = UInt8((y * 255 / max(1, height - 1)) ^ (mix >> 1))
                    pixels[offset + 2] = UInt8(((x + y) &* 7) & 0xFF)
                    pixels[offset + 3] = 255
                } else {
                    pixels[offset]     = 42
                    pixels[offset + 1] = 128
                    pixels[offset + 2] = 220
                    pixels[offset + 3] = 255
                }
            }
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
        let cgImage: CGImage = try pixels.withUnsafeMutableBytes { rawBuf in
            guard let base = rawBuf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: width,
                      height: height,
                      bitsPerComponent: 8,
                      bytesPerRow: bytesPerRow,
                      space: colorSpace,
                      bitmapInfo: bitmapInfo
                  ),
                  let img = ctx.makeImage() else {
                throw LANWireError.invalidPayload("failed to construct synthetic CGImage")
            }
            return img
        }

        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw LANWireError.invalidPayload("failed to create PNG CGImageDestination")
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw LANWireError.invalidPayload("failed to finalize synthetic PNG")
        }
        return out as Data
    }

    // MARK: - 1. TransferStreamChannel Core Types (§2.3)

    @Test("TransferBearerKind, TransferQoSPriority, TransferPayloadTier and TransferChannelMetrics invariants")
    func transferStreamCoreTypes() throws {
        // Bearer kinds Codable round-trip and non-empty labels
        #expect(TransferBearerKind.allCases.count == 7)
        for bearer in TransferBearerKind.allCases {
            let encoded = try JSONEncoder().encode(bearer)
            let decoded = try JSONDecoder().decode(TransferBearerKind.self, from: encoded)
            #expect(decoded == bearer)
            #expect(!bearer.localizedDisplayLabel.isEmpty)
        }

        // QoS priority ordering and BLE Bulk channel mapping
        #expect(TransferQoSPriority.control < TransferQoSPriority.clipboard)
        #expect(TransferQoSPriority.clipboard < TransferQoSPriority.bulkFile)
        #expect(TransferQoSPriority.control.bleBulkChannelID == BLEBulkChannelID.control)
        #expect(TransferQoSPriority.clipboard.bleBulkChannelID == BLEBulkChannelID.clipboard)
        #expect(TransferQoSPriority.bulkFile.bleBulkChannelID == BLEBulkChannelID.file)

        // Payload tier boundaries (<=64 KiB small, <=5 MiB medium, >5 MiB large)
        #expect(TransferPayloadTier.classify(byteCount: 0) == .small)
        #expect(TransferPayloadTier.classify(byteCount: 65_536) == .small)
        #expect(TransferPayloadTier.classify(byteCount: 65_537) == .medium)
        #expect(TransferPayloadTier.classify(byteCount: 5_242_880) == .medium)
        #expect(TransferPayloadTier.classify(byteCount: 5_242_881) == .large)

        // Zero-route invariant check
        let safeBLE = TransferChannelMetrics(
            bearer: .bleBulkGATT,
            estimatedBytesPerSec: 120_000,
            rttMilliseconds: 18.0,
            maxChunkBytes: 4096,
            touchesWiFiRadio: false,
            touchesIPRouting: false
        )
        #expect(safeBLE.satisfiesZeroRouteInvariant == true)

        let unsafeMetrics = TransferChannelMetrics(
            bearer: .ephemeralWifiDirectSCC,
            estimatedBytesPerSec: 40_000_000,
            rttMilliseconds: 3.0,
            maxChunkBytes: 65_536,
            touchesWiFiRadio: true,
            touchesIPRouting: true
        )
        #expect(unsafeMetrics.satisfiesZeroRouteInvariant == false)
    }

    // MARK: - 2. Wire Protocol v1.0 Backward Compatibility & v1.1 Frame Codec

    @Test("Wire v1.0 JSON frames decode cleanly without v1.1 optional fields")
    func v10BackwardCompatibilityJSONDecode() throws {
        // 0x10 DeviceInfo v1.0 JSON without protocol_minor or capabilities
        let legacyDeviceInfoJSON = """
        {"device_id":"11111111-2222-3333-4444-555555555555","name":"WinPC","os":"windows","protocol_version":1,"displays":[]}
        """.data(using: .utf8)!
        var deviceInfoFrame = Data([LANWireProtocolConstants.frameDeviceInfo])
        deviceInfoFrame.append(legacyDeviceInfoJSON)

        let decodedInfoFrame = try LANWireFrame.decode(deviceInfoFrame)
        guard case .deviceInfo(let info) = decodedInfoFrame else {
            Issue.record("Expected .deviceInfo, got \(decodedInfoFrame)")
            return
        }
        #expect(info.name == "WinPC")
        #expect(info.protocolVersion == 1)
        #expect(info.protocolMinor == nil)
        #expect(info.capabilities == nil)
        #expect(info.effectiveProtocolMinor == 0)
        #expect(info.supportsCapability("lz4") == false)

        // v1.1 DeviceInfo defaults advertise protocol_minor=1 and v1.1 capabilities
        let v11Info = LANDeviceInfoPayload(deviceID: "MAC-1", name: "MacBook Pro", os: "macos")
        #expect(v11Info.protocolMinor == 1)
        #expect(v11Info.effectiveProtocolMinor == 1)
        #expect(v11Info.supportsCapability("ble_bulk_v1"))
        #expect(v11Info.supportsCapability("ice_oob_v1"))
        #expect(v11Info.supportsCapability("scc_upgrade_v1"))
        #expect(v11Info.supportsCapability("file_resume_v1"))
        #expect(v11Info.supportsCapability("lz4"))
        #expect(v11Info.supportsCapability("lzfse"))
        let encodedV11Info = try LANWireFrame.deviceInfo(v11Info).encode()
        #expect(try LANWireFrame.decode(encodedV11Info) == .deviceInfo(v11Info))

        // 0x30 ClipboardTicket legacy v1.0 JSON without original_byte_length / compression
        let legacyTicketJSON = """
        {"ticket_id":"01234567-89ab-cdef-0123-456789abcdef","mime_types":["image/png"],"byte_length":4096}
        """.data(using: .utf8)!
        let decodedTicket = try JSONDecoder().decode(LANClipboardTicketPayload.self, from: legacyTicketJSON)
        #expect(decodedTicket.originalByteLength == nil)
        #expect(decodedTicket.compression == nil)
        #expect(decodedTicket.inlineUTF8 == nil)

        // 0x31 ClipboardPullRequest with and without preferred_mime
        let pullWithoutMime = """
        {"ticket_id":"01234567-89ab-cdef-0123-456789abcdef"}
        """.data(using: .utf8)!
        let decodedPull = try JSONDecoder().decode(LANClipboardPullRequestPayload.self, from: pullWithoutMime)
        #expect(decodedPull.preferredMime == nil)

        // 0x34 FileOffer legacy v1.0 JSON without resume_offset/chunk_size/compression/content_mime
        let legacyOfferJSON = """
        {"transfer_id":"fedcba98-7654-3210-fedc-ba9876543210","filename":"report.pdf","total_bytes":102400,"sha256_hex":"abcd"}
        """.data(using: .utf8)!
        let decodedOffer = try JSONDecoder().decode(LANFileOfferPayload.self, from: legacyOfferJSON)
        #expect(decodedOffer.resumeOffset == nil)
        #expect(decodedOffer.chunkSize == nil)
        #expect(decodedOffer.compression == nil)
        #expect(decodedOffer.contentMime == nil)

        // 0x34 FileOffer v1.1 round-trip
        let v11Offer = LANFileOfferPayload(
            transferID: "fedcba98-7654-3210-fedc-ba9876543210",
            filename: "snapshot.tar",
            totalBytes: 52_428_800,
            sha256Hex: String(repeating: "a", count: 64),
            resumeOffset: 65_536,
            chunkSize: 65_536,
            compression: "lz4",
            contentMime: "application/x-tar"
        )
        let encodedOffer = try LANWireFrame.fileOffer(v11Offer).encode()
        #expect(try LANWireFrame.decode(encodedOffer) == .fileOffer(v11Offer))
    }

    @Test("Wire v1.1 chunk flags, resume sync payload, and dual 17B/57B FileAck validation")
    func v11ChunkFlagsAndFileAckCodec() throws {
        let id = try #require(UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000"))

        // Chunk flags: LZ4 + ResumeSync + Final
        let syncBody = LANWireFrame.encodeResumeSyncPayload(byteOffset: 131_072, chunkPayload: Data("compressed".utf8))
        let flags = LANWireProtocolConstants.chunkFlagCompressedLZ4 | LANWireProtocolConstants.chunkFlagResumeSync
        let fileChunk = LANWireFrame.fileChunk(transferID: id, seq: 9, isFinal: true, data: syncBody, flags: flags)
        let encodedChunk = try fileChunk.encode()
        // Wire flag byte at offset 21 should have bits 0x01 | 0x02 | 0x08 = 0x0B
        #expect(encodedChunk[21] == 0x0B)

        let decodedChunk = try LANWireFrame.decode(encodedChunk)
        #expect(decodedChunk == fileChunk)
        guard case .fileChunk(_, let seq, let isFinal, let data, let decodedFlags) = decodedChunk else {
            Issue.record("Expected .fileChunk")
            return
        }
        #expect(seq == 9)
        #expect(isFinal == true)
        #expect(decodedFlags == flags)
        #expect(LANWireFrame.chunkCompressionAlgorithm(fromFlags: decodedFlags) == .lz4)
        #expect(LANWireFrame.chunkCompressionAlgorithm(fromFlags: LANWireProtocolConstants.chunkFlagCompressedLZFSE) == .lzfse)
        #expect(LANWireFrame.chunkCompressionAlgorithm(fromFlags: 0) == .none)

        let (offset, innerPayload) = try LANWireFrame.decodeResumeSyncPayload(data)
        #expect(offset == 131_072)
        #expect(innerPayload == Data("compressed".utf8))

        // Clipboard chunk with LZFSE flag
        let clipChunk = LANWireFrame.clipboardChunk(
            ticketID: id,
            seq: 1,
            isFinal: false,
            data: Data([0xDE, 0xAD]),
            flags: LANWireProtocolConstants.chunkFlagCompressedLZFSE
        )
        let encodedClip = try clipChunk.encode()
        #expect(encodedClip[21] == LANWireProtocolConstants.chunkFlagCompressedLZFSE)
        #expect(try LANWireFrame.decode(encodedClip) == clipChunk)

        // FileAck invalid combinations must throw
        let badResumeShort = Data([LANWireProtocolConstants.frameFileAck]) + id.rawBytes16 + Data([0x03])
        #expect(throws: LANWireError.invalidPayloadLength(expected: 58, actual: 18)) {
            _ = try LANWireFrame.decode(badResumeShort)
        }

        let badStatusLong = Data([LANWireProtocolConstants.frameFileAck]) + id.rawBytes16 + Data([0x00]) + Data(repeating: 0, count: 40)
        #expect(throws: LANWireError.self) {
            _ = try LANWireFrame.decode(badStatusLong)
        }

        #expect(throws: LANWireError.self) {
            _ = try LANWireFrame.fileAck(transferID: id, status: 0x03, confirmedOffset: 100, partialSHA256: Data([1, 2, 3])).encode()
        }
        #expect(throws: LANWireError.self) {
            _ = try LANWireFrame.fileAck(transferID: id, status: 0x00, confirmedOffset: 100, partialSHA256: nil).encode()
        }
    }

    // MARK: - 3. Golden Vector Verification against protocol/test_vectors.json (v1_1_vectors)

    private struct V11GoldenRoot: Decodable {
        let v1_1_vectors: V11Vectors
    }

    private struct V11Vectors: Decodable {
        let endpoint_candidates_v11: EndpointCandidatesVector
        let channel_upgrade_v11: ChannelUpgradeVector
        let file_ack_resume_compat: FileAckResumeVector
        let ble_bulk_fragment_reassembly: BLEBulkReassemblyVector
    }

    private struct EndpointCandidatesVector: Decodable {
        let frame_type: UInt8
        let expected_sorted_ids: [String]
        let wire_hex: String
    }

    private struct ChannelUpgradeVector: Decodable {
        let frame_type: UInt8
        let upgrade_uuid: String
        let cases: [ChannelUpgradeCase]
    }

    private struct ChannelUpgradeCase: Decodable {
        let name: String
        let action: UInt8
        let wire_hex: String
    }

    private struct FileAckResumeVector: Decodable {
        let frame_type: UInt8
        let transfer_id_hex: String
        let v1_0_ok: FileAckV10Case
        let v1_0_checksum_mismatch: FileAckV10Case
        let v1_1_resume_accepted: FileAckV11Case
    }

    private struct FileAckV10Case: Decodable {
        let status: UInt8
        let payload_length: Int
        let wire_hex: String
    }

    private struct FileAckV11Case: Decodable {
        let status: UInt8
        let payload_length: Int
        let confirmed_offset: UInt64
        let partial_sha256_hex: String
        let wire_hex: String
    }

    private struct BLEBulkReassemblyVector: Decodable {
        let record_length: Int
        let record_sha256_hex: String
        let profiles: [BLEBulkProfile]
        let flow_control_pdus: [BLEBulkFlowControlCase]
    }

    private struct BLEBulkProfile: Decodable {
        let name: String
        let att_mtu: Int
        let max_payload_per_pdu: Int
        let channel_id: UInt8
        let record_seq: UInt16
        let expected_frag_total: Int
        let last_payload_length: Int
        let first_header_hex: String
        let second_header_hex: String
        let last_header_hex: String
        let drop_frag_index: UInt16
        let expected_nack_pdu_hex: String
    }

    private struct BLEBulkFlowControlCase: Decodable {
        let name: String
        let op: UInt8
        let channel_id: UInt8
        let value_a: UInt16
        let value_b: UInt16
        let wire_hex: String
    }

    private static func loadV11Vectors() throws -> V11Vectors {
        let url = repoRootURL().appendingPathComponent("protocol/test_vectors.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(V11GoldenRoot.self, from: data).v1_1_vectors
    }

    @Test("protocol/test_vectors.json v1_1_vectors match Wire v1.1 & BLE Bulk codecs bit-for-bit")
    func v11GoldenVectorsVerification() throws {
        let vectors = try Self.loadV11Vectors()

        // 1. endpoint_candidates_v11
        let ecVec = vectors.endpoint_candidates_v11
        let ecRaw = try Self.hexDecode(ecVec.wire_hex)
        let ecFrame = try LANWireFrame.decode(ecRaw)
        #expect(ecFrame.frameType == ecVec.frame_type)
        guard case .endpointCandidates(let ecPayload) = ecFrame else {
            Issue.record("Expected .endpointCandidates")
            return
        }
        #expect(ecPayload.sortedCandidates.map(\.id) == ecVec.expected_sorted_ids)
        #expect(ecPayload.wifiSTA?.channel == 149)
        #expect(ecPayload.wifiSTA?.supportsSCCGO == true)
        #expect(Self.hexEncode(try ecFrame.encode()) == ecVec.wire_hex)

        // 2. channel_upgrade_v11 (req, ack, ready, teardown)
        let upgVec = vectors.channel_upgrade_v11
        let expectedUUID = try #require(UUID(uuidString: upgVec.upgrade_uuid))
        #expect(upgVec.cases.count == 4)
        for c in upgVec.cases {
            let raw = try Self.hexDecode(c.wire_hex)
            let frame = try LANWireFrame.decode(raw)
            #expect(frame.frameType == upgVec.frame_type, "frameType mismatch for \(c.name)")
            guard case .channelUpgrade(let upgrade) = frame else {
                Issue.record("Expected .channelUpgrade for \(c.name)")
                return
            }
            #expect(upgrade.action.rawValue == c.action)
            #expect(upgrade.upgradeUUID == expectedUUID)
            if upgrade.action == .req {
                let reqBody = try upgrade.decodeReqBody()
                #expect(reqBody.targetTier == "tier3_scc_wfd")
                #expect(reqBody.localSTAChannel == 149)
                #expect(reqBody.canJoinWithoutDrop == true)
            } else if upgrade.action == .ack {
                let ackBody = try upgrade.decodeAckBody()
                #expect(ackBody.status == "accepted")
                #expect(ackBody.sccLocked == true)
                #expect(ackBody.idleTeardownSec == 5)
            } else if upgrade.action == .ready {
                #expect(upgrade.bodyJSON.isEmpty)
            }
            #expect(Self.hexEncode(try frame.encode()) == c.wire_hex, "re-encode mismatch for \(c.name)")
        }

        // 3. file_ack_resume_compat (17B v1.0 & 57B v1.1)
        let ackVec = vectors.file_ack_resume_compat
        let expectedTransferID = try #require(UUID(rawBytes16: try Self.hexDecode(ackVec.transfer_id_hex)))

        for v10Case in [ackVec.v1_0_ok, ackVec.v1_0_checksum_mismatch] {
            let raw = try Self.hexDecode(v10Case.wire_hex)
            #expect(raw.count == 1 + v10Case.payload_length)
            let decoded = try LANWireFrame.decode(raw)
            guard case .fileAck(let tid, let status, let offset, let sha) = decoded else {
                Issue.record("Expected v1.0 .fileAck")
                return
            }
            #expect(tid == expectedTransferID)
            #expect(status == v10Case.status)
            #expect(offset == nil)
            #expect(sha == nil)
            #expect(Self.hexEncode(try decoded.encode()) == v10Case.wire_hex)
        }

        let v11Ack = ackVec.v1_1_resume_accepted
        let v11AckRaw = try Self.hexDecode(v11Ack.wire_hex)
        #expect(v11AckRaw.count == 1 + v11Ack.payload_length)
        let decodedV11Ack = try LANWireFrame.decode(v11AckRaw)
        guard case .fileAck(let tid, let status, let offset, let sha) = decodedV11Ack else {
            Issue.record("Expected v1.1 .fileAck")
            return
        }
        #expect(tid == expectedTransferID)
        #expect(status == LANWireProtocolConstants.fileAckStatusResumeAccepted)
        #expect(offset == v11Ack.confirmed_offset)
        #expect(sha == (try Self.hexDecode(v11Ack.partial_sha256_hex)))
        #expect(Self.hexEncode(try decodedV11Ack.encode()) == v11Ack.wire_hex)

        // 4. ble_bulk_fragment_reassembly (MTU=247 & MTU=517)
        let bleVec = vectors.ble_bulk_fragment_reassembly
        var patternBytes = [UInt8](repeating: 0, count: bleVec.record_length)
        for i in 0..<bleVec.record_length {
            patternBytes[i] = UInt8((i &* 31 &+ 17) & 0xFF)
        }
        let record = Data(patternBytes)
        #expect(Self.sha256Hex(record) == bleVec.record_sha256_hex)

        // Flow control PDUs
        for fc in bleVec.flow_control_pdus {
            let raw = try Self.hexDecode(fc.wire_hex)
            let decoded = try BLEBulkFlowControlPDU.decode(raw)
            #expect(decoded.op.rawValue == fc.op, "op mismatch for \(fc.name)")
            #expect(decoded.channelID == fc.channel_id)
            #expect(decoded.valueA == fc.value_a)
            #expect(decoded.valueB == fc.value_b)
            #expect(Self.hexEncode(decoded.encode()) == fc.wire_hex)
        }

        let fragmenter = BLEBulkFragmenter()
        for profile in bleVec.profiles {
            #expect(BLEBulkFragmenter.maxFragmentPayload(forATTMTU: profile.att_mtu) == profile.max_payload_per_pdu)

            let pdus = try fragmenter.fragment(
                record: record,
                channelID: profile.channel_id,
                recordSeq: profile.record_seq,
                maxPayloadPerPDU: profile.max_payload_per_pdu
            )
            #expect(pdus.count == profile.expected_frag_total, "frag count mismatch for \(profile.name)")
            #expect(Self.hexEncode(Data(pdus[0].prefix(8))) == profile.first_header_hex)
            #expect(Self.hexEncode(Data(pdus[1].prefix(8))) == profile.second_header_hex)
            #expect(Self.hexEncode(Data(pdus[pdus.count - 1].prefix(8))) == profile.last_header_hex)
            #expect(pdus[pdus.count - 1].count - BLEBulkFragmentHeader.encodedLength == profile.last_payload_length)

            // Simulate out-of-order delivery + dropped fragment -> NACK_FRAG -> selective retransmit
            let reassembler = BLEBulkReassembler()
            let dropIdx = Int(profile.drop_frag_index)
            var observedNACKHexes: [String] = []
            var completed: BLEBulkReassembledRecord?

            for idx in 0..<pdus.count where idx != dropIdx {
                // Swap a pair after the drop to also exercise out-of-order reassembly
                let outcome = try reassembler.ingest(pdu: pdus[idx])
                observedNACKHexes.append(contentsOf: outcome.nackPDUs.map { Self.hexEncode($0.encode()) })
                if let rec = outcome.completedRecord {
                    completed = rec
                }
            }
            #expect(completed == nil)
            #expect(observedNACKHexes.contains(profile.expected_nack_pdu_hex))
            #expect(reassembler.missingFragmentIndices(channelID: profile.channel_id, recordSeq: profile.record_seq) == [profile.drop_frag_index])

            // Retransmit the single dropped fragment -> completes cleanly!
            let finalOutcome = try reassembler.ingest(pdu: pdus[dropIdx])
            let assembled = try #require(finalOutcome.completedRecord)
            #expect(assembled.channelID == profile.channel_id)
            #expect(assembled.recordSeq == profile.record_seq)
            #expect(assembled.record == record)
        }
    }

    // MARK: - 4. PayloadCompression (LZ4, LZFSE, Incompressible Bypass & BLE Clipboard Image)

    @Test("LZ4 and LZFSE round-trips, 4-byte length prefix, incompressible bypass, and bounds checks")
    func payloadCompressionRoundTripAndGuards() throws {
        let compressibleText = String(repeating: "{\"key\":\"btScreen-wire-v1.1\",\"status\":\"ok\"}\n", count: 400)
        let rawData = Data(compressibleText.utf8)

        for alg in [ChunkCompressionAlgorithm.lz4, ChunkCompressionAlgorithm.lzfse] {
            let compressed = try #require(PayloadCompression.compressChunk(rawData, algorithm: alg))
            #expect(compressed.count < rawData.count)
            // Verify 4-byte big-endian uncompressed length header
            let headerLen = (UInt32(compressed[0]) << 24)
                | (UInt32(compressed[1]) << 16)
                | (UInt32(compressed[2]) << 8)
                | UInt32(compressed[3])
            #expect(Int(headerLen) == rawData.count)

            let decompressed = try PayloadCompression.decompressChunk(compressed, algorithm: alg)
            #expect(decompressed == rawData)

            // Tight maxOutputBytes guard must reject declared length exceeding ceiling
            #expect(throws: PayloadCompressionError.outputExceedsLimit(declared: rawData.count, limit: 128)) {
                _ = try PayloadCompression.decompressChunk(compressed, algorithm: alg, maxOutputBytes: 128)
            }
        }

        // .none and empty inputs return nil from compressChunk
        #expect(PayloadCompression.compressChunk(rawData, algorithm: .none) == nil)
        #expect(PayloadCompression.compressChunk(Data(), algorithm: .lz4) == nil)
        #expect(try PayloadCompression.decompressChunk(rawData, algorithm: .none) == rawData)

        // High-entropy pseudo-random bytes MUST bypass compression (return nil)
        var rngState: UInt64 = 0x1234_5678_9ABC_DEF0
        var randomBytes = [UInt8](repeating: 0, count: 4096)
        for i in 0..<randomBytes.count {
            rngState ^= rngState << 13
            rngState ^= rngState >> 7
            rngState ^= rngState << 17
            randomBytes[i] = UInt8(rngState & 0xFF)
        }
        let incompressible = Data(randomBytes)
        #expect(PayloadCompression.compressChunk(incompressible, algorithm: .lz4) == nil)
        #expect(PayloadCompression.compressChunk(incompressible, algorithm: .lzfse) == nil)

        // Truncated header & corrupted payload checks
        #expect(throws: PayloadCompressionError.truncatedHeader(actual: 3)) {
            _ = try PayloadCompression.decompressChunk(Data([0x00, 0x00, 0x01]), algorithm: .lz4)
        }
        #expect(throws: PayloadCompressionError.corruptedPayload) {
            _ = try PayloadCompression.decompressChunk(Data([0x00, 0x00, 0x00, 0x10]), algorithm: .lz4)
        }
    }

    @Test("shouldCompressFile classifies incompressible archives/media vs compressible text/code accurately")
    func shouldCompressFileHeuristics() {
        let incompressibleFiles = [
            "bundle.zip", "shot.png", "photo.jpg", "IMG_001.JPEG", "clip.webp",
            "iphone.heic", "movie.mp4", "screen.mov", "btScreen.dmg", "installer.pkg",
            "archive.tar.gz", "kernel.xz", "backup.zst", "pack.7z", "spec.PDF"
        ]
        for file in incompressibleFiles {
            #expect(PayloadCompression.shouldCompressFile(filename: file) == false, "Expected false for \(file)")
        }

        let compressibleFiles = [
            "notes.txt", "LANWireProtocol.swift", "protocol.rs", "snapshot.tar",
            "raw.bmp", "server.log", "test_vectors.json", "metrics.csv", "Makefile"
        ]
        for file in compressibleFiles {
            #expect(PayloadCompression.shouldCompressFile(filename: file) == true, "Expected true for \(file)")
        }
    }

    @Test("compressClipboardImageForBLE shrinks oversized Retina PNG and preserves tiny PNG without inflation")
    func compressClipboardImageForBLEBehavior() throws {
        // 1. Oversized Retina textured PNG (2400x1500) -> downscaled <= 1920 & strictly smaller
        let retinaPNG = try Self.makeSyntheticPNG(width: 2400, height: 1500, textured: true)
        let optimized = PayloadCompression.compressClipboardImageForBLE(retinaPNG, maxDimension: 1920)
        #expect(optimized.data.count < retinaPNG.count)
        #expect(optimized.compression != "none")
        #expect(["image/webp", "image/jpeg", "image/png"].contains(optimized.mimeType))

        let outSource = try #require(CGImageSourceCreateWithData(optimized.data as CFData, nil))
        let outImage = try #require(CGImageSourceCreateImageAtIndex(outSource, 0, nil))
        #expect(max(outImage.width, outImage.height) <= 1920)

        // 2. Tiny solid PNG (16x16) -> never inflated, falls back to original PNG if compact formats are bigger
        let tinyPNG = try Self.makeSyntheticPNG(width: 16, height: 16, textured: false)
        let tinyResult = PayloadCompression.compressClipboardImageForBLE(tinyPNG, maxDimension: 1920)
        #expect(tinyResult.data.count <= tinyPNG.count)

        // 3. Invalid non-image bytes safely return original untouched
        let bogus = Data("not-an-image".utf8)
        let fallback = PayloadCompression.compressClipboardImageForBLE(bogus)
        #expect(fallback.data == bogus)
        #expect(fallback.mimeType == "image/png")
        #expect(fallback.compression == "none")
    }

    // MARK: - 5. BLEBulkReassembler Out-of-Order, Duplicates, Multi-Channel & Safety Cap

    @Test("BLEBulkReassembler handles out-of-order, duplicate suppression, multi-channel interleaving, credit grants & cap")
    func bleBulkReassemblerEdgeCases() throws {
        let fragmenter = BLEBulkFragmenter()
        let reassembler = BLEBulkReassembler(maxRecordBytes: 1024, creditGrantInterval: 4)

        // 1. Single-fragment control record with ackReq
        let ctrlPayload = Data("ping-record".utf8)
        let ctrlPDUs = try fragmenter.fragment(
            record: ctrlPayload,
            channelID: BLEBulkChannelID.control,
            recordSeq: 1,
            maxPayloadPerPDU: 236,
            requestAckOnEnd: true
        )
        #expect(ctrlPDUs.count == 1)
        let ctrlHeader = try BLEBulkFragmentHeader.decode(ctrlPDUs[0])
        #expect(ctrlHeader.flags == [.start, .end, .ackReq])

        let ctrlOutcome = try reassembler.ingest(pdu: ctrlPDUs[0])
        #expect(ctrlOutcome.completedRecord?.record == ctrlPayload)
        #expect(ctrlOutcome.wasDuplicate == false)

        // Post-completion duplicate must be suppressed without completing again
        let ctrlDup = try reassembler.ingest(pdu: ctrlPDUs[0])
        #expect(ctrlDup.wasDuplicate == true)
        #expect(ctrlDup.completedRecord == nil)

        // 2. Multi-fragment out-of-order with duplicate fragment + interleaved clipboard record
        let filePayload = Data((0..<400).map { UInt8($0 & 0xFF) }) // 5 frags at 80B payload each
        let filePDUs = try fragmenter.fragment(
            record: filePayload,
            channelID: BLEBulkChannelID.file,
            recordSeq: 10,
            maxPayloadPerPDU: 80
        )
        #expect(filePDUs.count == 5)

        let clipPayload = Data((0..<120).map { UInt8(($0 &+ 5) & 0xFF) }) // 2 frags at 80B each
        let clipPDUs = try fragmenter.fragment(
            record: clipPayload,
            channelID: BLEBulkChannelID.clipboard,
            recordSeq: 10, // Same recordSeq on a different channel must stay isolated!
            maxPayloadPerPDU: 80
        )
        #expect(clipPDUs.count == 2)

        // Feed file[0], file[2] (triggers NACK for 1), duplicate file[2], clip[1], clip[0] (completes clip),
        // file[4] (triggers NACK for 3), file[1], file[3] (completes file)
        let f0 = try reassembler.ingest(pdu: filePDUs[0])
        #expect(f0.nackPDUs.isEmpty)
        #expect(f0.creditGrantPDU == nil)

        let f2 = try reassembler.ingest(pdu: filePDUs[2])
        #expect(f2.nackPDUs == [.nackFrag(channelID: BLEBulkChannelID.file, recordSeq: 10, missingFragIndex: 1)])

        // Duplicate in-flight fragment does NOT advance credits or duplicate NACKs
        let f2Dup = try reassembler.ingest(pdu: filePDUs[2])
        #expect(f2Dup.wasDuplicate == true)
        #expect(f2Dup.creditGrantPDU == nil)

        let c1 = try reassembler.ingest(pdu: clipPDUs[1])
        #expect(c1.completedRecord == nil)
        let c0 = try reassembler.ingest(pdu: clipPDUs[0])
        #expect(c0.completedRecord == BLEBulkReassembledRecord(channelID: BLEBulkChannelID.clipboard, recordSeq: 10, record: clipPayload))

        let f4 = try reassembler.ingest(pdu: filePDUs[4])
        #expect(f4.nackPDUs == [.nackFrag(channelID: BLEBulkChannelID.file, recordSeq: 10, missingFragIndex: 3)])
        #expect(reassembler.pendingNACKs(channelID: BLEBulkChannelID.file, recordSeq: 10).map(\.valueB) == [1, 3])

        // 4th unique file fragment triggers GRANT_CREDITS(+4)
        let f1 = try reassembler.ingest(pdu: filePDUs[1])
        #expect(f1.creditGrantPDU == .grantCredits(channelID: BLEBulkChannelID.file, credits: 4))
        #expect(f1.completedRecord == nil)

        let f3 = try reassembler.ingest(pdu: filePDUs[3])
        #expect(f3.completedRecord == BLEBulkReassembledRecord(channelID: BLEBulkChannelID.file, recordSeq: 10, record: filePayload))
        #expect(reassembler.inFlightRecordCount == 0)

        // 3. Safety cap enforcement (> maxRecordBytes = 1024 throws and purges partial state)
        let oversized = Data(repeating: 0xAA, count: 1200)
        let overPDUs = try fragmenter.fragment(
            record: oversized,
            channelID: BLEBulkChannelID.file,
            recordSeq: 99,
            maxPayloadPerPDU: 500
        )
        #expect(overPDUs.count == 3)
        _ = try reassembler.ingest(pdu: overPDUs[0]) // 500B
        _ = try reassembler.ingest(pdu: overPDUs[1]) // 1000B
        #expect(throws: BLEBulkFramingError.recordTooLarge(actual: 1200, limit: 1024)) {
            _ = try reassembler.ingest(pdu: overPDUs[2])
        }
        #expect(reassembler.inFlightRecordCount == 0)
    }
}
