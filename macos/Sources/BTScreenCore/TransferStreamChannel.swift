import Foundation

// MARK: - Multi-Path Transfer Bearer & QoS Contracts (§2.3)

/// Physical or OS-managed bearer carrying encrypted btScreen transfer traffic.
public enum TransferBearerKind: String, CaseIterable, Codable, Hashable, Sendable {
    /// BLE 5.x L2CAP Credit-Based Channel (zero network, zero Wi-Fi radio touch).
    case bleL2CAP
    /// BLE 5.x Custom Bulk GATT Service with 512B ATT MTU & credit flow control (zero network, Win zero-driver).
    case bleBulkGATT
    /// USB4 / Thunderbolt Bridge IPv6 Link-Local (`fe80::`) or APIPA (`169.254.x.x`) without gateway.
    case usbThunderboltBridge
    /// Same-LAN or cross-VLAN unicast TCP/QUIC discovered via BLE out-of-band candidate exchange.
    case lanDirectUnicast
    /// On-demand ephemeral Single-Channel Concurrent (SCC) Wi-Fi Direct (`Metric=9999`, no gateway, 5s teardown).
    case ephemeralWifiDirectSCC
    /// LocalTransferServer over LAN, USB charging-cable interface, or system P2P (`includePeerToPeer`).
    case iosLocalHTTP
    /// Native macOS AirDrop (`NSSharingService(.sendViaAirDrop)` over hardware time-sliced `awdl0`).
    case iosAirDropFallback

    /// Concise localized display badge label for UI status indicators.
    public var localizedDisplayLabel: String {
        switch self {
        case .bleL2CAP, .bleBulkGATT:
            return "蓝牙离线直传"
        case .usbThunderboltBridge:
            return "雷电直连"
        case .lanDirectUnicast:
            return "跨网直连"
        case .ephemeralWifiDirectSCC:
            return "同信道直连"
        case .iosLocalHTTP:
            return "USB / 点对点"
        case .iosAirDropFallback:
            return "隔空投送 AirDrop"
        }
    }
}

/// Scheduling priority class inside `TransferStreamChannel` implementations.
public enum TransferQoSPriority: Int, Comparable, Codable, Sendable {
    /// Control & negotiation frames (`0x10..0x17`): heartbeat, edge transitions, candidates, upgrade.
    case control = 0
    /// Clipboard tickets, pull requests, chunks & acks (`0x30..0x33`).
    case clipboard = 1
    /// Bulk file offers, chunks & acks (`0x34..0x36`), throttled under active HID traffic.
    case bulkFile = 2

    public static func < (lhs: TransferQoSPriority, rhs: TransferQoSPriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Corresponding §5.3 BLE Bulk logical channel identifier.
    public var bleBulkChannelID: UInt8 {
        switch self {
        case .control:   return BLEBulkChannelID.control
        case .clipboard: return BLEBulkChannelID.clipboard
        case .bulkFile:  return BLEBulkChannelID.file
        }
    }
}

/// Adaptive waterfall payload size classification (§2.4).
public enum TransferPayloadTier: String, Equatable, Hashable, Codable, Sendable {
    /// `<= 64 KiB` (plain text, snippets, URLs, short clipboard items).
    case small
    /// `64 KiB < size <= 5 MiB` (Retina screenshots, PDFs, Office docs, small archives).
    case medium
    /// `> 5 MiB` (videos, installers, multi-file archives, project folders).
    case large

    public static let smallMaxBytes: UInt64 = 64 * 1024       // 65,536 bytes (64 KiB)
    public static let mediumMaxBytes: UInt64 = 5 * 1024 * 1024 // 5,242,880 bytes (5 MiB)

    /// Classifies a payload byte count into `.small`, `.medium`, or `.large`.
    public static func classify(byteCount: UInt64) -> TransferPayloadTier {
        if byteCount <= smallMaxBytes {
            return .small
        }
        if byteCount <= mediumMaxBytes {
            return .medium
        }
        return .large
    }
}

/// Live capability and non-intrusiveness audit metrics for a `TransferStreamChannel`.
public struct TransferChannelMetrics: Equatable, Codable, Sendable {
    public let bearer: TransferBearerKind
    public let estimatedBytesPerSec: Int
    public let rttMilliseconds: Double
    /// Recommended single-chunk ceiling (`BLE`: 496B–4KB; `TCP/Bridge`: 64KB–256KB).
    public let maxChunkBytes: Int
    /// Whether this bearer touches the Wi-Fi radio at all (used by zero-contention guard).
    public let touchesWiFiRadio: Bool
    /// Whether this bearer mutates system IP routing / default gateway (hard invariant: MUST be `false`).
    public let touchesIPRouting: Bool

    /// Hard Invariant #1 audit check: zero default-route / IP routing mutation.
    public var satisfiesZeroRouteInvariant: Bool {
        !touchesIPRouting
    }

    public init(
        bearer: TransferBearerKind,
        estimatedBytesPerSec: Int,
        rttMilliseconds: Double,
        maxChunkBytes: Int,
        touchesWiFiRadio: Bool,
        touchesIPRouting: Bool = false
    ) {
        self.bearer = bearer
        self.estimatedBytesPerSec = estimatedBytesPerSec
        self.rttMilliseconds = rttMilliseconds
        self.maxChunkBytes = maxChunkBytes
        self.touchesWiFiRadio = touchesWiFiRadio
        self.touchesIPRouting = touchesIPRouting
    }
}

/// Transport-agnostic encrypted record channel decoupling Wire Protocol v1.1 from physical bearers.
public protocol TransferStreamChannel: AnyObject, Sendable {
    var peerID: String { get }
    var metrics: TransferChannelMetrics { get }
    var isConnected: Bool { get }

    /// Sends one complete AEAD-sealed Wire Protocol v1.1 record (transport handles bearer framing & flow control).
    func sendSealedRecord(_ sealedRecord: Data, priority: TransferQoSPriority) async throws

    /// Async stream emitting complete reassembled AEAD-sealed records for decryption by `LANCryptoSession.openFrame`.
    var inboundSealedRecords: AsyncThrowingStream<Data, Error> { get }

    /// Gracefully closes the channel and tears down any ephemeral bearer resources.
    func teardown(reason: String) async
}

// MARK: - BLE Bulk GATT Framing & Flow Control (§5.3)

/// Logical channel identifiers inside `BLEBulkFragmentHeader` and `BLEBulkFlowControlPDU`.
public enum BLEBulkChannelID {
    public static let control: UInt8   = 0x00 // 0x10..0x17
    public static let clipboard: UInt8 = 0x01 // 0x30..0x33
    public static let file: UInt8      = 0x02 // 0x34..0x36
}

/// 4-bit fragment flags encoded in the lower nibble of byte 0 of `BLEBulkFragmentHeader`.
public struct BLEBulkFragmentFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue & 0x0F
    }

    /// First fragment of a sealed record (`bit 0`).
    public static let start  = BLEBulkFragmentFlags(rawValue: 0x01)
    /// Final fragment of a sealed record (`bit 1`).
    public static let end    = BLEBulkFragmentFlags(rawValue: 0x02)
    /// Requests immediate flow-control acknowledgment (`bit 2`).
    public static let ackReq = BLEBulkFragmentFlags(rawValue: 0x04)
}

/// Errors thrown during BLE Bulk fragmentation, header/PDU decoding, or reassembly.
public enum BLEBulkFramingError: Error, Equatable, LocalizedError, Sendable {
    case emptyRecord
    case recordTooLarge(actual: Int, limit: Int)
    case invalidMaxPayload(Int)
    case tooManyFragments(Int)
    case truncatedHeader(expected: Int, actual: Int)
    case unsupportedVersion(UInt8)
    case invalidFragmentBounds(index: UInt16, total: UInt16)
    case inconsistentFragmentTotal(expected: UInt16, actual: UInt16)
    case invalidFlowControlLength(expected: Int, actual: Int)
    case unknownFlowControlOp(UInt8)

    public var errorDescription: String? {
        switch self {
        case .emptyRecord:
            return "Cannot fragment an empty sealed record"
        case .recordTooLarge(let actual, let limit):
            return "BLE bulk record size \(actual) exceeds limit \(limit)"
        case .invalidMaxPayload(let maxPayload):
            return "Invalid BLE bulk max payload per PDU: \(maxPayload)"
        case .tooManyFragments(let count):
            return "BLE bulk fragment count \(count) exceeds UInt16.max"
        case .truncatedHeader(let expected, let actual):
            return "Truncated BLE bulk header: expected >= \(expected) bytes, got \(actual)"
        case .unsupportedVersion(let version):
            return "Unsupported BLE bulk framing version: 0x\(String(format: "%X", version))"
        case .invalidFragmentBounds(let index, let total):
            return "Invalid BLE bulk fragment bounds: index=\(index), total=\(total)"
        case .inconsistentFragmentTotal(let expected, let actual):
            return "Inconsistent BLE bulk fragment total: expected \(expected), got \(actual)"
        case .invalidFlowControlLength(let expected, let actual):
            return "Invalid BLE bulk flow-control PDU length: expected \(expected), got \(actual)"
        case .unknownFlowControlOp(let op):
            return String(format: "Unknown BLE bulk flow-control op: 0x%02X", op)
        }
    }
}

/// Fixed 8-byte BLE Bulk fragment header per §5.3:
/// `[1B (ver<<4)|flags][1B channelID][2B BE recordSeq][2B BE fragIndex][2B BE fragTotal]`.
public struct BLEBulkFragmentHeader: Equatable, Hashable, Sendable {
    public static let encodedLength: Int = 8
    public static let currentVersion: UInt8 = 0x01

    public static let flagStart: UInt8 = BLEBulkFragmentFlags.start.rawValue
    public static let flagEnd: UInt8 = BLEBulkFragmentFlags.end.rawValue
    public static let flagAckReq: UInt8 = BLEBulkFragmentFlags.ackReq.rawValue

    public static let channelControl: UInt8 = BLEBulkChannelID.control
    public static let channelClipboard: UInt8 = BLEBulkChannelID.clipboard
    public static let channelFile: UInt8 = BLEBulkChannelID.file

    public var version: UInt8
    public var flags: BLEBulkFragmentFlags
    public var channelID: UInt8
    public var recordSeq: UInt16
    public var fragIndex: UInt16
    public var fragTotal: UInt16

    public init(
        version: UInt8 = BLEBulkFragmentHeader.currentVersion,
        flags: BLEBulkFragmentFlags,
        channelID: UInt8,
        recordSeq: UInt16,
        fragIndex: UInt16,
        fragTotal: UInt16
    ) {
        self.version = version & 0x0F
        self.flags = flags
        self.channelID = channelID
        self.recordSeq = recordSeq
        self.fragIndex = fragIndex
        self.fragTotal = fragTotal
    }

    /// Encodes the exact 8-byte big-endian fragment header.
    public func encode() -> Data {
        var out = Data(capacity: Self.encodedLength)
        let verAndFlags = ((version & 0x0F) << 4) | (flags.rawValue & 0x0F)
        out.append(verAndFlags)
        out.append(channelID)
        out.append(UInt8((recordSeq >> 8) & 0xFF))
        out.append(UInt8(recordSeq & 0xFF))
        out.append(UInt8((fragIndex >> 8) & 0xFF))
        out.append(UInt8(fragIndex & 0xFF))
        out.append(UInt8((fragTotal >> 8) & 0xFF))
        out.append(UInt8(fragTotal & 0xFF))
        return out
    }

    /// Decodes the 8-byte fragment header from the prefix of `data`.
    public static func decode(_ data: Data) throws -> BLEBulkFragmentHeader {
        guard data.count >= Self.encodedLength else {
            throw BLEBulkFramingError.truncatedHeader(expected: Self.encodedLength, actual: data.count)
        }
        let s = data.startIndex
        let ver = (data[s] >> 4) & 0x0F
        guard ver == Self.currentVersion else {
            throw BLEBulkFramingError.unsupportedVersion(ver)
        }
        let flags = BLEBulkFragmentFlags(rawValue: data[s] & 0x0F)
        let channelID = data[s + 1]
        let recordSeq = (UInt16(data[s + 2]) << 8) | UInt16(data[s + 3])
        let fragIndex = (UInt16(data[s + 4]) << 8) | UInt16(data[s + 5])
        let fragTotal = (UInt16(data[s + 6]) << 8) | UInt16(data[s + 7])

        guard fragTotal >= 1, fragIndex < fragTotal else {
            throw BLEBulkFramingError.invalidFragmentBounds(index: fragIndex, total: fragTotal)
        }

        return BLEBulkFragmentHeader(
            version: ver,
            flags: flags,
            channelID: channelID,
            recordSeq: recordSeq,
            fragIndex: fragIndex,
            fragTotal: fragTotal
        )
    }

    /// Decodes a full BLE Bulk PDU into `(header, payload)`.
    public static func decodePDU(_ pdu: Data) throws -> (header: BLEBulkFragmentHeader, payload: Data) {
        let header = try decode(pdu)
        let payloadStart = pdu.index(pdu.startIndex, offsetBy: Self.encodedLength)
        let payload = Data(pdu[payloadStart..<pdu.endIndex])
        return (header: header, payload: payload)
    }
}

/// Flow-control opcodes carried over the `FLOW_CONTROL` characteristic (§5.3).
public enum BLEBulkFlowControlOp: UInt8, Equatable, Hashable, Sendable {
    /// `ValueA = credits granted`, `ValueB = 0`.
    case grantCredits = 0x01
    /// `ValueA = missing recordSeq`, `ValueB = starting missing fragIndex`.
    case nackFrag     = 0x02
    /// `ValueA = pause duration in ms`, `ValueB = 0`.
    case pauseForHID  = 0x03
}

/// Fixed 6-byte `FLOW_CONTROL` PDU per §5.3:
/// `[1B op][1B channelID][2B BE valueA][2B BE valueB]`.
public struct BLEBulkFlowControlPDU: Equatable, Hashable, Sendable {
    public static let encodedLength: Int = 6

    public var op: BLEBulkFlowControlOp
    public var channelID: UInt8
    public var valueA: UInt16
    public var valueB: UInt16

    public init(op: BLEBulkFlowControlOp, channelID: UInt8, valueA: UInt16, valueB: UInt16 = 0) {
        self.op = op
        self.channelID = channelID
        self.valueA = valueA
        self.valueB = valueB
    }

    public static func grantCredits(channelID: UInt8, credits: UInt16) -> BLEBulkFlowControlPDU {
        BLEBulkFlowControlPDU(op: .grantCredits, channelID: channelID, valueA: credits, valueB: 0)
    }

    public static func nackFrag(channelID: UInt8, recordSeq: UInt16, missingFragIndex: UInt16) -> BLEBulkFlowControlPDU {
        BLEBulkFlowControlPDU(op: .nackFrag, channelID: channelID, valueA: recordSeq, valueB: missingFragIndex)
    }

    public static func pauseForHID(channelID: UInt8 = BLEBulkChannelID.file, durationMs: UInt16) -> BLEBulkFlowControlPDU {
        BLEBulkFlowControlPDU(op: .pauseForHID, channelID: channelID, valueA: durationMs, valueB: 0)
    }

    /// Encodes the exact 6-byte flow-control PDU.
    public func encode() -> Data {
        var out = Data(capacity: Self.encodedLength)
        out.append(op.rawValue)
        out.append(channelID)
        out.append(UInt8((valueA >> 8) & 0xFF))
        out.append(UInt8(valueA & 0xFF))
        out.append(UInt8((valueB >> 8) & 0xFF))
        out.append(UInt8(valueB & 0xFF))
        return out
    }

    /// Decodes an exact 6-byte flow-control PDU.
    public static func decode(_ data: Data) throws -> BLEBulkFlowControlPDU {
        guard data.count == Self.encodedLength else {
            throw BLEBulkFramingError.invalidFlowControlLength(expected: Self.encodedLength, actual: data.count)
        }
        let s = data.startIndex
        guard let op = BLEBulkFlowControlOp(rawValue: data[s]) else {
            throw BLEBulkFramingError.unknownFlowControlOp(data[s])
        }
        let channelID = data[s + 1]
        let valueA = (UInt16(data[s + 2]) << 8) | UInt16(data[s + 3])
        let valueB = (UInt16(data[s + 4]) << 8) | UInt16(data[s + 5])
        return BLEBulkFlowControlPDU(op: op, channelID: channelID, valueA: valueA, valueB: valueB)
    }
}

/// Splits an AEAD-sealed Wire Protocol v1.1 record into 8-byte-headed BLE Bulk PDUs.
public struct BLEBulkFragmenter: Sendable {
    public static let maxRecordBytes: Int = 16_777_216 // 16 MiB protocol safety ceiling
    public static let attOverheadBytes: Int = 3
    public static let maxGATTValueBytes: Int = 509

    public init() {}

    /// Computes maximum fragment payload bytes (`MTU - 3 - 8`, optionally capped by GATT ATT value ceiling).
    public static func maxFragmentPayload(forATTMTU attMTU: Int, gattValueCap: Int = maxGATTValueBytes) -> Int {
        let usableATTValue = min(max(0, attMTU - attOverheadBytes), gattValueCap)
        return max(0, usableATTValue - BLEBulkFragmentHeader.encodedLength)
    }

    /// Fragments `record` into PDUs where each PDU carries `[8B BLEBulkFragmentHeader || 1..maxPayloadPerPDU bytes]`.
    public func fragment(
        record: Data,
        channelID: UInt8,
        recordSeq: UInt16,
        maxPayloadPerPDU: Int,
        requestAckOnEnd: Bool = false
    ) throws -> [Data] {
        try Self.fragment(
            record: record,
            channelID: channelID,
            recordSeq: recordSeq,
            maxPayloadPerPDU: maxPayloadPerPDU,
            requestAckOnEnd: requestAckOnEnd
        )
    }

    /// Static overload splitting `record` into `[8B header || payload]` PDUs with up to `maxPayloadPerPDU` payload bytes each.
    public static func fragment(
        record: Data,
        channelID: UInt8,
        recordSeq: UInt16,
        maxPayloadPerPDU: Int,
        requestAckOnEnd: Bool = false
    ) throws -> [Data] {
        guard !record.isEmpty else {
            throw BLEBulkFramingError.emptyRecord
        }
        guard record.count <= maxRecordBytes else {
            throw BLEBulkFramingError.recordTooLarge(actual: record.count, limit: maxRecordBytes)
        }
        guard maxPayloadPerPDU >= 1 else {
            throw BLEBulkFramingError.invalidMaxPayload(maxPayloadPerPDU)
        }

        let fragTotalInt = (record.count + maxPayloadPerPDU - 1) / maxPayloadPerPDU
        guard fragTotalInt <= Int(UInt16.max) else {
            throw BLEBulkFramingError.tooManyFragments(fragTotalInt)
        }

        let fragTotal = UInt16(fragTotalInt)
        var pdus: [Data] = []
        pdus.reserveCapacity(fragTotalInt)

        var offset = 0
        for idx in 0..<fragTotalInt {
            let chunkLen = min(maxPayloadPerPDU, record.count - offset)
            let sliceStart = record.index(record.startIndex, offsetBy: offset)
            let sliceEnd = record.index(sliceStart, offsetBy: chunkLen)

            var flags: BLEBulkFragmentFlags = []
            if idx == 0 {
                flags.insert(.start)
            }
            if idx == fragTotalInt - 1 {
                flags.insert(.end)
                if requestAckOnEnd {
                    flags.insert(.ackReq)
                }
            }

            let header = BLEBulkFragmentHeader(
                flags: flags,
                channelID: channelID,
                recordSeq: recordSeq,
                fragIndex: UInt16(idx),
                fragTotal: fragTotal
            )

            var pdu = Data(capacity: BLEBulkFragmentHeader.encodedLength + chunkLen)
            pdu.append(header.encode())
            pdu.append(record[sliceStart..<sliceEnd])
            pdus.append(pdu)

            offset += chunkLen
        }

        return pdus
    }
}

/// Completed sealed record produced by `BLEBulkReassembler`.
public struct BLEBulkReassembledRecord: Equatable, Sendable {
    public let channelID: UInt8
    public let recordSeq: UInt16
    public let record: Data

    public init(channelID: UInt8, recordSeq: UInt16, record: Data) {
        self.channelID = channelID
        self.recordSeq = recordSeq
        self.record = record
    }
}

/// Outcome returned for each PDU ingested into `BLEBulkReassembler`.
public struct BLEBulkIngestOutcome: Equatable, Sendable {
    /// Non-nil once every fragment `0..<fragTotal` for `(channelID, recordSeq)` has arrived.
    public let completedRecord: BLEBulkReassembledRecord?
    /// True if this fragment (or its already-completed record) was a duplicate and ignored.
    public let wasDuplicate: Bool
    /// Selective `NACK_FRAG` PDUs emitted when missing fragment gaps are detected.
    public let nackPDUs: [BLEBulkFlowControlPDU]
    /// Periodic `GRANT_CREDITS` PDU emitted every `creditGrantInterval` unique fragments on this channel.
    public let creditGrantPDU: BLEBulkFlowControlPDU?

    public init(
        completedRecord: BLEBulkReassembledRecord?,
        wasDuplicate: Bool,
        nackPDUs: [BLEBulkFlowControlPDU],
        creditGrantPDU: BLEBulkFlowControlPDU?
    ) {
        self.completedRecord = completedRecord
        self.wasDuplicate = wasDuplicate
        self.nackPDUs = nackPDUs
        self.creditGrantPDU = creditGrantPDU
    }
}

/// Thread-safe BLE Bulk fragment reassembler supporting in-order, out-of-order,
/// duplicate suppression, selective `NACK_FRAG` gap detection, and a 16 MiB safety cap.
public final class BLEBulkReassembler: @unchecked Sendable {
    private struct RecordKey: Hashable {
        let channelID: UInt8
        let recordSeq: UInt16
    }

    private struct PartialRecord {
        let fragTotal: UInt16
        var fragments: [UInt16: Data]
        var accumulatedBytes: Int
        var highestReceivedIndex: UInt16
        var endSeen: Bool
        var nackedIndices: Set<UInt16>
    }

    public let maxRecordBytes: Int
    public let creditGrantInterval: Int
    private let completedHistoryLimit: Int

    private let lock = NSLock()
    private var partials: [RecordKey: PartialRecord] = [:]
    private var completedSet: Set<RecordKey> = []
    private var completedOrder: [RecordKey] = []
    private var consumedSinceGrantByChannel: [UInt8: Int] = [:]

    public init(
        maxRecordBytes: Int = BLEBulkFragmenter.maxRecordBytes,
        creditGrantInterval: Int = 4,
        completedHistoryLimit: Int = 128
    ) {
        self.maxRecordBytes = max(1, maxRecordBytes)
        self.creditGrantInterval = max(1, creditGrantInterval)
        self.completedHistoryLimit = max(1, completedHistoryLimit)
    }

    /// Ingests one BLE Bulk PDU (`[8B BLEBulkFragmentHeader || payload]`).
    public func ingest(pdu: Data) throws -> BLEBulkIngestOutcome {
        let (header, payload) = try BLEBulkFragmentHeader.decodePDU(pdu)

        lock.lock()
        defer { lock.unlock() }

        let key = RecordKey(channelID: header.channelID, recordSeq: header.recordSeq)

        // Suppress duplicates for recently completed records.
        if completedSet.contains(key) {
            return BLEBulkIngestOutcome(
                completedRecord: nil,
                wasDuplicate: true,
                nackPDUs: [],
                creditGrantPDU: nil
            )
        }

        // Fast-path for single-fragment records.
        if header.fragTotal == 1 {
            guard payload.count <= maxRecordBytes else {
                throw BLEBulkFramingError.recordTooLarge(actual: payload.count, limit: maxRecordBytes)
            }
            markCompletedLocked(key)
            let grant = recordUniqueFragmentConsumedLocked(channelID: header.channelID)
            return BLEBulkIngestOutcome(
                completedRecord: BLEBulkReassembledRecord(
                    channelID: header.channelID,
                    recordSeq: header.recordSeq,
                    record: payload
                ),
                wasDuplicate: false,
                nackPDUs: [],
                creditGrantPDU: grant
            )
        }

        var partial = partials[key] ?? PartialRecord(
            fragTotal: header.fragTotal,
            fragments: Dictionary(minimumCapacity: min(Int(header.fragTotal), 64)),
            accumulatedBytes: 0,
            highestReceivedIndex: 0,
            endSeen: false,
            nackedIndices: []
        )

        guard partial.fragTotal == header.fragTotal else {
            partials.removeValue(forKey: key)
            throw BLEBulkFramingError.inconsistentFragmentTotal(
                expected: partial.fragTotal,
                actual: header.fragTotal
            )
        }

        // Duplicate fragment within an in-flight record.
        if partial.fragments[header.fragIndex] != nil {
            return BLEBulkIngestOutcome(
                completedRecord: nil,
                wasDuplicate: true,
                nackPDUs: [],
                creditGrantPDU: nil
            )
        }

        // Enforce 16 MiB (or configured) safety cap before retaining bytes.
        let projectedBytes = partial.accumulatedBytes + payload.count
        guard projectedBytes <= maxRecordBytes else {
            partials.removeValue(forKey: key)
            throw BLEBulkFramingError.recordTooLarge(actual: projectedBytes, limit: maxRecordBytes)
        }

        partial.fragments[header.fragIndex] = payload
        partial.accumulatedBytes = projectedBytes
        if header.fragIndex > partial.highestReceivedIndex {
            partial.highestReceivedIndex = header.fragIndex
        }
        if header.flags.contains(.end) || header.fragIndex == header.fragTotal - 1 {
            partial.endSeen = true
        }
        partial.nackedIndices.remove(header.fragIndex)

        let grant = recordUniqueFragmentConsumedLocked(channelID: header.channelID)

        // Check if record is now complete.
        if partial.fragments.count == Int(partial.fragTotal) {
            partials.removeValue(forKey: key)
            var assembled = Data(capacity: partial.accumulatedBytes)
            for idx in 0..<partial.fragTotal {
                if let frag = partial.fragments[idx] {
                    assembled.append(frag)
                }
            }
            markCompletedLocked(key)
            return BLEBulkIngestOutcome(
                completedRecord: BLEBulkReassembledRecord(
                    channelID: header.channelID,
                    recordSeq: header.recordSeq,
                    record: assembled
                ),
                wasDuplicate: false,
                nackPDUs: [],
                creditGrantPDU: grant
            )
        }

        // Detect missing fragments up to highestReceivedIndex (or fragTotal if .end seen).
        let scanUpperBound = partial.endSeen ? Int(partial.fragTotal) : Int(partial.highestReceivedIndex)
        var nacks: [BLEBulkFlowControlPDU] = []
        if scanUpperBound > 0 {
            for rawIdx in 0..<scanUpperBound {
                let idx = UInt16(rawIdx)
                if partial.fragments[idx] == nil && !partial.nackedIndices.contains(idx) {
                    partial.nackedIndices.insert(idx)
                    nacks.append(
                        BLEBulkFlowControlPDU.nackFrag(
                            channelID: header.channelID,
                            recordSeq: header.recordSeq,
                            missingFragIndex: idx
                        )
                    )
                    // Emit starting missing fragment index per §5.3 on this arrival.
                    break
                }
            }
        }

        partials[key] = partial
        return BLEBulkIngestOutcome(
            completedRecord: nil,
            wasDuplicate: false,
            nackPDUs: nacks,
            creditGrantPDU: grant
        )
    }

    /// Returns all currently missing fragment indices for an in-flight record, sorted ascending.
    public func missingFragmentIndices(channelID: UInt8, recordSeq: UInt16) -> [UInt16] {
        lock.lock()
        defer { lock.unlock() }

        let key = RecordKey(channelID: channelID, recordSeq: recordSeq)
        guard let partial = partials[key] else { return [] }
        var missing: [UInt16] = []
        for rawIdx in 0..<Int(partial.fragTotal) {
            let idx = UInt16(rawIdx)
            if partial.fragments[idx] == nil {
                missing.append(idx)
            }
        }
        return missing
    }

    /// Generates `NACK_FRAG` PDUs for all currently missing fragments of an in-flight record (e.g. on stall timer).
    public func pendingNACKs(channelID: UInt8, recordSeq: UInt16) -> [BLEBulkFlowControlPDU] {
        missingFragmentIndices(channelID: channelID, recordSeq: recordSeq).map {
            BLEBulkFlowControlPDU.nackFrag(
                channelID: channelID,
                recordSeq: recordSeq,
                missingFragIndex: $0
            )
        }
    }

    /// Number of currently incomplete in-flight records retained in memory.
    public var inFlightRecordCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return partials.count
    }

    /// Clears all in-flight reassembly buffers, completed history, and credit counters.
    public func reset() {
        lock.lock()
        defer { lock.unlock() }
        partials.removeAll()
        completedSet.removeAll()
        completedOrder.removeAll()
        consumedSinceGrantByChannel.removeAll()
    }

    private func markCompletedLocked(_ key: RecordKey) {
        if completedSet.insert(key).inserted {
            completedOrder.append(key)
            if completedOrder.count > completedHistoryLimit {
                let evicted = completedOrder.removeFirst()
                completedSet.remove(evicted)
            }
        }
    }

    private func recordUniqueFragmentConsumedLocked(channelID: UInt8) -> BLEBulkFlowControlPDU? {
        let count = (consumedSinceGrantByChannel[channelID] ?? 0) + 1
        if count >= creditGrantInterval {
            consumedSinceGrantByChannel[channelID] = 0
            return BLEBulkFlowControlPDU.grantCredits(
                channelID: channelID,
                credits: UInt16(clamping: creditGrantInterval)
            )
        }
        consumedSinceGrantByChannel[channelID] = count
        return nil
    }
}
