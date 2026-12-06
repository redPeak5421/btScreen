import Foundation
import CoreBluetooth
import os

// MARK: - Custom Bulk Transfer GATT Service UUIDs (§3.1.1–§3.1.2)

/// 128-bit GATT UUIDs for the `btScreen Bulk Transfer Service`.
///
/// Important: `service` is registered as a primary GATT service AFTER `0x1812` HID,
/// and MUST NEVER be added to `CBAdvertisementDataServiceUUIDsKey` so the advertising
/// packet remains compact (`0x1812` only) and never disturbs Windows `HidBthLE.sys` PnP.
public enum BLEBulkServiceUUIDs {
    public static let serviceString        = "B75C0001-4E54-4B31-9A20-0000B75C0001"
    public static let capabilityPSMString  = "B75C0002-4E54-4B31-9A20-0000B75C0001"
    public static let bulkDownlinkString   = "B75C0003-4E54-4B31-9A20-0000B75C0001"
    public static let bulkUplinkString     = "B75C0004-4E54-4B31-9A20-0000B75C0001"
    public static let flowControlString    = "B75C0005-4E54-4B31-9A20-0000B75C0001"

    public static let service        = CBUUID(string: serviceString)
    public static let capabilityPSM  = CBUUID(string: capabilityPSMString)
    public static let bulkDownlink   = CBUUID(string: bulkDownlinkString)
    public static let bulkUplink     = CBUUID(string: bulkUplinkString)
    public static let flowControl    = CBUUID(string: flowControlString)
}

// MARK: - CAPABILITY_PSM 21-Byte Payload (§3.1.2)

/// Fixed 21-byte read payload served by `CAPABILITY_PSM` (`B75C0002-...`):
/// `[1B ver=1][2B BE maxPayload=509][2B BE l2capPSM][16B hostDeviceID]`
public struct BLEBulkCapabilityPayload: Equatable, Sendable {
    public static let byteSize = 21
    public static let currentVersion: UInt8 = 1
    public static let defaultMaxPayload: UInt16 = 509

    public let version: UInt8
    public let maxPayload: UInt16
    public let l2capPSM: UInt16
    public let hostDeviceID: UUID

    public init(
        version: UInt8 = Self.currentVersion,
        maxPayload: UInt16 = Self.defaultMaxPayload,
        l2capPSM: UInt16 = 0,
        hostDeviceID: UUID
    ) {
        self.version = version
        self.maxPayload = maxPayload
        self.l2capPSM = l2capPSM
        self.hostDeviceID = hostDeviceID
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteSize)
        data.append(version)
        data.append(UInt8((maxPayload >> 8) & 0xFF))
        data.append(UInt8(maxPayload & 0xFF))
        data.append(UInt8((l2capPSM >> 8) & 0xFF))
        data.append(UInt8(l2capPSM & 0xFF))
        var rawUUID = hostDeviceID.uuid
        withUnsafeBytes(of: &rawUUID) { bytes in
            data.append(contentsOf: bytes)
        }
        return data
    }

    public static func decode(_ data: Data) -> BLEBulkCapabilityPayload? {
        guard data.count == Self.byteSize else { return nil }
        let s = data.startIndex
        let version = data[s]
        guard version == Self.currentVersion else { return nil }
        let maxPayload = (UInt16(data[s + 1]) << 8) | UInt16(data[s + 2])
        let l2capPSM = (UInt16(data[s + 3]) << 8) | UInt16(data[s + 4])
        var uuidBytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        _ = withUnsafeMutableBytes(of: &uuidBytes) { dst in
            data.copyBytes(to: dst, from: (s + 5)..<(s + 21))
        }
        return BLEBulkCapabilityPayload(
            version: version,
            maxPayload: maxPayload,
            l2capPSM: l2capPSM,
            hostDeviceID: UUID(uuid: uuidBytes)
        )
    }
}

// MARK: - §5.3 BLE Bulk Wire Framing (Self-Contained in BTScreenBluetooth)

/// Logical bulk stream channels defined in §5.3 so control frames are never blocked by bulk files.
public enum BLEBulkLogicalChannel: UInt8, CaseIterable, Sendable {
    case control   = 0x00 // 0x10..0x17
    case clipboard = 0x01 // 0x30..0x33
    case file      = 0x02 // 0x34..0x36
}

/// 8-byte BLE Bulk GATT fragment header (§5.3 exact wire layout):
/// `[1B (ver<<4)|flags][1B channelID][2B BE recordSeq][2B BE fragIndex][2B BE fragTotal]`
public struct BLEBulkGATTFragmentHeader: Equatable, Hashable, Sendable {
    public static let byteSize = 8
    public static let protocolVersion: UInt8 = 0x01

    public struct Flags: OptionSet, Hashable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue & 0x0F }

        public static let start  = Flags(rawValue: 1 << 0) // 0x01
        public static let end    = Flags(rawValue: 1 << 1) // 0x02
        public static let ackReq = Flags(rawValue: 1 << 2) // 0x04
    }

    public let version: UInt8
    public let flags: Flags
    public let channelID: UInt8
    public let recordSeq: UInt16
    public let fragIndex: UInt16
    public let fragTotal: UInt16

    public init(
        version: UInt8 = Self.protocolVersion,
        flags: Flags,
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

    public func encode() -> Data {
        var data = Data(capacity: Self.byteSize)
        data.append(((version & 0x0F) << 4) | (flags.rawValue & 0x0F))
        data.append(channelID)
        data.append(UInt8((recordSeq >> 8) & 0xFF))
        data.append(UInt8(recordSeq & 0xFF))
        data.append(UInt8((fragIndex >> 8) & 0xFF))
        data.append(UInt8(fragIndex & 0xFF))
        data.append(UInt8((fragTotal >> 8) & 0xFF))
        data.append(UInt8(fragTotal & 0xFF))
        return data
    }

    public static func decode(_ data: Data) -> BLEBulkGATTFragmentHeader? {
        guard data.count >= Self.byteSize else { return nil }
        let s = data.startIndex
        let verFlags = data[s]
        let version = (verFlags >> 4) & 0x0F
        guard version == Self.protocolVersion else { return nil }
        let flags = Flags(rawValue: verFlags & 0x0F)
        let channelID = data[s + 1]
        let recordSeq = (UInt16(data[s + 2]) << 8) | UInt16(data[s + 3])
        let fragIndex = (UInt16(data[s + 4]) << 8) | UInt16(data[s + 5])
        let fragTotal = (UInt16(data[s + 6]) << 8) | UInt16(data[s + 7])
        guard fragTotal >= 1, fragIndex < fragTotal else { return nil }
        return BLEBulkGATTFragmentHeader(
            version: version,
            flags: flags,
            channelID: channelID,
            recordSeq: recordSeq,
            fragIndex: fragIndex,
            fragTotal: fragTotal
        )
    }
}

/// Fixed 6-byte `FLOW_CONTROL` PDU (§5.3 exact wire layout):
/// `[1B op][1B channelID][2B BE valueA][2B BE valueB]`
public struct BLEBulkGATTFlowControlPDU: Equatable, Hashable, Sendable {
    public static let byteSize = 6

    public enum Op: UInt8, Equatable, Hashable, Sendable {
        case grantCredits = 0x01
        case nackFrag     = 0x02
        case pauseForHID  = 0x03
    }

    public let op: Op
    public let channelID: UInt8
    public let valueA: UInt16
    public let valueB: UInt16

    public init(op: Op, channelID: UInt8, valueA: UInt16, valueB: UInt16 = 0) {
        self.op = op
        self.channelID = channelID
        self.valueA = valueA
        self.valueB = valueB
    }

    public static func grantCredits(channelID: UInt8, credits: UInt16) -> BLEBulkGATTFlowControlPDU {
        BLEBulkGATTFlowControlPDU(op: .grantCredits, channelID: channelID, valueA: credits, valueB: 0)
    }

    public static func nackFrag(channelID: UInt8, recordSeq: UInt16, missingFragIndex: UInt16) -> BLEBulkGATTFlowControlPDU {
        BLEBulkGATTFlowControlPDU(op: .nackFrag, channelID: channelID, valueA: recordSeq, valueB: missingFragIndex)
    }

    public static func pauseForHID(channelID: UInt8 = 0x00, durationMs: UInt16) -> BLEBulkGATTFlowControlPDU {
        BLEBulkGATTFlowControlPDU(op: .pauseForHID, channelID: channelID, valueA: durationMs, valueB: 0)
    }

    public func encode() -> Data {
        var data = Data(capacity: Self.byteSize)
        data.append(op.rawValue)
        data.append(channelID)
        data.append(UInt8((valueA >> 8) & 0xFF))
        data.append(UInt8(valueA & 0xFF))
        data.append(UInt8((valueB >> 8) & 0xFF))
        data.append(UInt8(valueB & 0xFF))
        return data
    }

    public static func decode(_ data: Data) -> BLEBulkGATTFlowControlPDU? {
        guard data.count == Self.byteSize else { return nil }
        let s = data.startIndex
        guard let op = Op(rawValue: data[s]) else { return nil }
        let channelID = data[s + 1]
        let valueA = (UInt16(data[s + 2]) << 8) | UInt16(data[s + 3])
        let valueB = (UInt16(data[s + 4]) << 8) | UInt16(data[s + 5])
        return BLEBulkGATTFlowControlPDU(op: op, channelID: channelID, valueA: valueA, valueB: valueB)
    }
}

// MARK: - BLEBulkSessionEngine (Thread-Safe Fragmentation, Credit Flow Control & Reassembly)

/// Thread-safe, CoreBluetooth-independent engine managing:
/// - Outbound fragmentation (`maxPayload = min(central.maximumUpdateValueLength, 509)`)
/// - Per-channel sliding-window credit flow control (`initialCredits = 16`)
/// - Bounded replay window for selective `NACK_FRAG` retransmission from `(recordSeq, missingFragIndex)`
/// - `PAUSE_FOR_HID` pause timer enforcement
/// - Inbound reassembly per `(centralID, channelID)` with `+4` credit grants every 4 consumed fragments,
///   duplicate suppression, gap-triggered `NACK_FRAG`, and a strict 16 MiB record cap.
public final class BLEBulkSessionEngine: @unchecked Sendable {

    public static let defaultMaxATTValueLength = 509
    public static let minATTValueLength = 20
    public static let defaultInitialCredits = 16
    public static let defaultCreditGrantBatchSize = 4
    public static let defaultReplayWindowCapacity = 256
    public static let maxRecordBytes = 16 * 1024 * 1024 // 16 MiB
    public static let maxCreditsCap = 1024
    private static let maxCompletedSeqHistory = 32
    private static let maxConcurrentInboundAssembliesPerChannel = 4

    public struct OutboundFragment: Equatable, Sendable {
        public let centralID: String
        public let channelID: UInt8
        public let recordSeq: UInt16
        public let fragIndex: UInt16
        public let fragTotal: UInt16
        public let wireData: Data
        public let isRetransmit: Bool

        public init(
            centralID: String,
            channelID: UInt8,
            recordSeq: UInt16,
            fragIndex: UInt16,
            fragTotal: UInt16,
            wireData: Data,
            isRetransmit: Bool
        ) {
            self.centralID = centralID
            self.channelID = channelID
            self.recordSeq = recordSeq
            self.fragIndex = fragIndex
            self.fragTotal = fragTotal
            self.wireData = wireData
            self.isRetransmit = isRetransmit
        }
    }

    public struct OutboundFlowControlPacket: Equatable, Sendable {
        public let centralID: String
        public let pdu: BLEBulkGATTFlowControlPDU
        public let wireData: Data

        public init(centralID: String, pdu: BLEBulkGATTFlowControlPDU) {
            self.centralID = centralID
            self.pdu = pdu
            self.wireData = pdu.encode()
        }
    }

    public struct ReassembledRecord: Equatable, Sendable {
        public let centralID: String
        public let channelID: UInt8
        public let recordSeq: UInt16
        public let data: Data

        public init(centralID: String, channelID: UInt8, recordSeq: UInt16, data: Data) {
            self.centralID = centralID
            self.channelID = channelID
            self.recordSeq = recordSeq
            self.data = data
        }
    }

    public struct InboundFragmentResult: Equatable, Sendable {
        public let completedRecord: ReassembledRecord?
        public let flowControlPDUs: [BLEBulkGATTFlowControlPDU]
        public let wasDuplicate: Bool
        public let rejectedReason: String?

        public init(
            completedRecord: ReassembledRecord? = nil,
            flowControlPDUs: [BLEBulkGATTFlowControlPDU] = [],
            wasDuplicate: Bool = false,
            rejectedReason: String? = nil
        ) {
            self.completedRecord = completedRecord
            self.flowControlPDUs = flowControlPDUs
            self.wasDuplicate = wasDuplicate
            self.rejectedReason = rejectedReason
        }
    }

    public struct FlowControlIngestResult: Equatable, Sendable {
        public let accepted: Bool
        public let op: BLEBulkGATTFlowControlPDU.Op?
        public let channelID: UInt8?
        public let retransmittedCount: Int
        public let pauseDurationMs: UInt16

        public init(
            accepted: Bool,
            op: BLEBulkGATTFlowControlPDU.Op? = nil,
            channelID: UInt8? = nil,
            retransmittedCount: Int = 0,
            pauseDurationMs: UInt16 = 0
        ) {
            self.accepted = accepted
            self.op = op
            self.channelID = channelID
            self.retransmittedCount = retransmittedCount
            self.pauseDurationMs = pauseDurationMs
        }
    }

    // MARK: - Internal State Types

    private struct ReplayKey: Hashable {
        let recordSeq: UInt16
        let fragIndex: UInt16
    }

    private struct FragmentQueue {
        private var storage: [OutboundFragment] = []
        private var head: Int = 0

        var isEmpty: Bool { head >= storage.count }
        var count: Int { storage.count - head }
        var first: OutboundFragment? { head < storage.count ? storage[head] : nil }

        mutating func append(_ element: OutboundFragment) {
            storage.append(element)
        }

        mutating func append(contentsOf elements: [OutboundFragment]) {
            storage.append(contentsOf: elements)
        }

        @discardableResult
        mutating func popFirst() -> OutboundFragment? {
            guard head < storage.count else { return nil }
            let item = storage[head]
            head += 1
            if head >= 64 && head * 2 >= storage.count {
                storage.removeFirst(head)
                head = 0
            }
            return item
        }

        func contains(recordSeq: UInt16, fragIndex: UInt16) -> Bool {
            guard head < storage.count else { return false }
            for i in head..<storage.count {
                if storage[i].recordSeq == recordSeq && storage[i].fragIndex == fragIndex {
                    return true
                }
            }
            return false
        }
    }

    private struct ChannelOutboundState {
        var nextRecordSeq: UInt16 = 0
        var credits: Int
        var pendingQueue = FragmentQueue()
        var retransmitQueue = FragmentQueue()
        var replayWindow: [ReplayKey: OutboundFragment] = [:]
        var replayOrder: [ReplayKey] = []
        var replayOrderHead: Int = 0

        init(initialCredits: Int) {
            self.credits = initialCredits
        }

        mutating func recordSentForReplay(_ fragment: OutboundFragment, capacity: Int) {
            let key = ReplayKey(recordSeq: fragment.recordSeq, fragIndex: fragment.fragIndex)
            let isNew = (replayWindow[key] == nil)
            replayWindow[key] = fragment
            if isNew {
                replayOrder.append(key)
                while (replayOrder.count - replayOrderHead) > capacity {
                    let evicted = replayOrder[replayOrderHead]
                    replayOrderHead += 1
                    replayWindow.removeValue(forKey: evicted)
                }
                if replayOrderHead >= 64 && replayOrderHead * 2 >= replayOrder.count {
                    replayOrder.removeFirst(replayOrderHead)
                    replayOrderHead = 0
                }
            }
        }
    }

    private struct InboundAssembly {
        let recordSeq: UInt16
        let fragTotal: UInt16
        var fragments: [UInt16: Data] = [:]
        var totalPayloadBytes: Int = 0
        var highestReceivedIndex: UInt16 = 0
        var nackedIndices: Set<UInt16> = []
        var createdOrder: UInt64
    }

    private struct ChannelInboundState {
        var assemblies: [UInt16: InboundAssembly] = [:]
        var assemblyOrderCounter: UInt64 = 0
        var completedSeqOrder: [UInt16] = []
        var completedSeqSet: Set<UInt16> = []
        var consumedSinceLastGrant: Int = 0

        mutating func markCompleted(_ seq: UInt16) {
            if completedSeqSet.insert(seq).inserted {
                completedSeqOrder.append(seq)
                if completedSeqOrder.count > BLEBulkSessionEngine.maxCompletedSeqHistory {
                    let removed = completedSeqOrder.removeFirst()
                    completedSeqSet.remove(removed)
                }
            }
        }
    }

    private struct PeerState {
        let canonicalID: String
        var maxPayloadLength: Int
        var isDownlinkSubscribed: Bool = false
        var isFlowControlSubscribed: Bool = false
        var pauseUntilUptime: TimeInterval = 0
        var outboundChannels: [UInt8: ChannelOutboundState] = [:]
        var inboundChannels: [UInt8: ChannelInboundState] = [:]
        var pendingFlowControl: [OutboundFlowControlPacket] = []
        var pendingFlowControlHead: Int = 0

        var hasPendingFlowControl: Bool { pendingFlowControlHead < pendingFlowControl.count }

        mutating func enqueueFlowControl(_ packet: OutboundFlowControlPacket) {
            pendingFlowControl.append(packet)
        }

        func peekFlowControl() -> OutboundFlowControlPacket? {
            pendingFlowControlHead < pendingFlowControl.count ? pendingFlowControl[pendingFlowControlHead] : nil
        }

        mutating func popFlowControl() {
            guard pendingFlowControlHead < pendingFlowControl.count else { return }
            pendingFlowControlHead += 1
            if pendingFlowControlHead >= 32 && pendingFlowControlHead * 2 >= pendingFlowControl.count {
                pendingFlowControl.removeFirst(pendingFlowControlHead)
                pendingFlowControlHead = 0
            }
        }
    }

    // MARK: - Stored Properties

    public let initialCredits: Int
    public let creditGrantBatchSize: Int
    public let replayWindowCapacity: Int
    public let maxRecordBytes: Int

    private let lock = NSLock()
    private let nowProvider: () -> TimeInterval
    private var peers: [String: PeerState] = [:] // keyed by uppercased centralID
    private var peerOrder: [String] = []         // uppercased keys in registration order

    // MARK: - Init

    public init(
        initialCredits: Int = BLEBulkSessionEngine.defaultInitialCredits,
        creditGrantBatchSize: Int = BLEBulkSessionEngine.defaultCreditGrantBatchSize,
        replayWindowCapacity: Int = BLEBulkSessionEngine.defaultReplayWindowCapacity,
        maxRecordBytes: Int = BLEBulkSessionEngine.maxRecordBytes,
        nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.initialCredits = max(1, initialCredits)
        self.creditGrantBatchSize = max(1, creditGrantBatchSize)
        self.replayWindowCapacity = max(16, replayWindowCapacity)
        self.maxRecordBytes = max(1024, maxRecordBytes)
        self.nowProvider = nowProvider
    }

    // MARK: - Peer Registration & Subscriptions

    public static func effectiveMaxPayloadLength(_ centralMaxUpdateValueLength: Int) -> Int {
        min(max(centralMaxUpdateValueLength, minATTValueLength), defaultMaxATTValueLength)
    }

    public func registerCentral(
        _ centralID: String,
        maxUpdateValueLength: Int = BLEBulkSessionEngine.defaultMaxATTValueLength
    ) {
        let key = centralID.uppercased()
        let clamped = Self.effectiveMaxPayloadLength(maxUpdateValueLength)
        withLock {
            if var existing = peers[key] {
                existing.maxPayloadLength = clamped
                peers[key] = existing
            } else {
                peers[key] = PeerState(canonicalID: centralID, maxPayloadLength: clamped)
                peerOrder.append(key)
            }
        }
    }

    public func updateMaxPayload(for centralID: String, maxUpdateValueLength: Int) {
        let key = centralID.uppercased()
        let clamped = Self.effectiveMaxPayloadLength(maxUpdateValueLength)
        withLock {
            if var existing = peers[key] {
                existing.maxPayloadLength = clamped
                peers[key] = existing
            } else {
                peers[key] = PeerState(canonicalID: centralID, maxPayloadLength: clamped)
                peerOrder.append(key)
            }
        }
    }

    public func setDownlinkSubscribed(
        _ subscribed: Bool,
        for centralID: String,
        maxUpdateValueLength: Int? = nil
    ) {
        let key = centralID.uppercased()
        withLock {
            if subscribed {
                var peer = peers[key] ?? PeerState(
                    canonicalID: centralID,
                    maxPayloadLength: Self.effectiveMaxPayloadLength(maxUpdateValueLength ?? Self.defaultMaxATTValueLength)
                )
                if let maxUpdateValueLength {
                    peer.maxPayloadLength = Self.effectiveMaxPayloadLength(maxUpdateValueLength)
                }
                peer.isDownlinkSubscribed = true
                if peers[key] == nil {
                    peerOrder.append(key)
                }
                peers[key] = peer
            } else if var peer = peers[key] {
                peer.isDownlinkSubscribed = false
                if !peer.isFlowControlSubscribed {
                    peers.removeValue(forKey: key)
                    peerOrder.removeAll { $0 == key }
                } else {
                    peers[key] = peer
                }
            }
        }
    }

    public func setFlowControlSubscribed(_ subscribed: Bool, for centralID: String) {
        let key = centralID.uppercased()
        withLock {
            if subscribed {
                var peer = peers[key] ?? PeerState(
                    canonicalID: centralID,
                    maxPayloadLength: Self.defaultMaxATTValueLength
                )
                peer.isFlowControlSubscribed = true
                if peers[key] == nil {
                    peerOrder.append(key)
                }
                peers[key] = peer
            } else if var peer = peers[key] {
                peer.isFlowControlSubscribed = false
                if !peer.isDownlinkSubscribed {
                    peers.removeValue(forKey: key)
                    peerOrder.removeAll { $0 == key }
                } else {
                    peers[key] = peer
                }
            }
        }
    }

    public func removeCentral(_ centralID: String) {
        let key = centralID.uppercased()
        withLock {
            peers.removeValue(forKey: key)
            peerOrder.removeAll { $0 == key }
        }
    }

    public func removeAllCentrals() {
        withLock {
            peers.removeAll()
            peerOrder.removeAll()
        }
    }

    public func isDownlinkSubscribed(for centralID: String) -> Bool {
        let key = centralID.uppercased()
        return withLock { peers[key]?.isDownlinkSubscribed ?? false }
    }

    public func isFlowControlSubscribed(for centralID: String) -> Bool {
        let key = centralID.uppercased()
        return withLock { peers[key]?.isFlowControlSubscribed ?? false }
    }

    public var subscribedDownlinkCentralIDs: [String] {
        withLock {
            peerOrder.compactMap { key in
                guard let peer = peers[key], peer.isDownlinkSubscribed else { return nil }
                return peer.canonicalID
            }
        }
    }

    public var hasSubscribedDownlinkPeer: Bool {
        withLock {
            peers.values.contains { $0.isDownlinkSubscribed }
        }
    }

    // MARK: - Outbound Fragmentation & Credit Window

    /// Fragments `sealedRecord` using `min(central.maximumUpdateValueLength, 509)` and queues it
    /// on `(centralID, channelID)` with per-channel `recordSeq` numbering.
    ///
    /// Returns the number of queued fragments, or `nil` if the peer is not registered/subscribed,
    /// the record is empty, exceeds `maxRecordBytes`, or exceeds the 16-bit fragment count limit.
    @discardableResult
    public func enqueueOutboundRecord(
        _ sealedRecord: Data,
        channelID: UInt8,
        for centralID: String,
        requireSubscribed: Bool = true
    ) -> Int? {
        guard !sealedRecord.isEmpty, sealedRecord.count <= maxRecordBytes else { return nil }
        let key = centralID.uppercased()

        return withLock {
            guard var peer = peers[key] else { return nil }
            if requireSubscribed && !peer.isDownlinkSubscribed {
                return nil
            }

            let bodyCapacity = max(1, peer.maxPayloadLength - BLEBulkGATTFragmentHeader.byteSize)
            let fragTotalInt = (sealedRecord.count + bodyCapacity - 1) / bodyCapacity
            guard fragTotalInt >= 1, fragTotalInt <= Int(UInt16.max) else { return nil }

            var channel = peer.outboundChannels[channelID] ?? ChannelOutboundState(initialCredits: initialCredits)
            let recordSeq = channel.nextRecordSeq
            channel.nextRecordSeq &+= 1

            let fragTotal = UInt16(fragTotalInt)
            var fragments: [OutboundFragment] = []
            fragments.reserveCapacity(fragTotalInt)

            let startIndex = sealedRecord.startIndex
            for idx in 0..<fragTotalInt {
                let offset = idx * bodyCapacity
                let chunkLen = min(bodyCapacity, sealedRecord.count - offset)
                var flags: BLEBulkGATTFragmentHeader.Flags = []
                if idx == 0 { flags.insert(.start) }
                if idx == fragTotalInt - 1 { flags.insert(.end) }

                let header = BLEBulkGATTFragmentHeader(
                    flags: flags,
                    channelID: channelID,
                    recordSeq: recordSeq,
                    fragIndex: UInt16(idx),
                    fragTotal: fragTotal
                )
                var wireData = Data(capacity: BLEBulkGATTFragmentHeader.byteSize + chunkLen)
                wireData.append(header.encode())
                wireData.append(sealedRecord[(startIndex + offset)..<(startIndex + offset + chunkLen)])

                fragments.append(
                    OutboundFragment(
                        centralID: peer.canonicalID,
                        channelID: channelID,
                        recordSeq: recordSeq,
                        fragIndex: UInt16(idx),
                        fragTotal: fragTotal,
                        wireData: wireData,
                        isRetransmit: false
                    )
                )
            }

            channel.pendingQueue.append(contentsOf: fragments)
            peer.outboundChannels[channelID] = channel
            peers[key] = peer
            return fragments.count
        }
    }

    /// Peeks the highest-priority eligible outbound fragment for `centralID` without consuming it.
    ///
    /// Priority order:
    /// 1. Channel priority ascending (`0x00` Control < `0x01` Clipboard < `0x02` File < others).
    /// 2. Selective retransmissions (`NACK_FRAG`) ahead of fresh fragments (never deadlocked at 0 credits).
    /// 3. Fresh fragments only when `credits > 0`.
    /// Returns `nil` while paused by `PAUSE_FOR_HID`.
    public func peekNextOutboundFragment(
        for centralID: String,
        now: TimeInterval? = nil
    ) -> OutboundFragment? {
        let key = centralID.uppercased()
        let currentTime = now ?? nowProvider()
        return withLock {
            guard let peer = peers[key], currentTime >= peer.pauseUntilUptime else { return nil }
            for channelID in peer.outboundChannels.keys.sorted() {
                guard let channel = peer.outboundChannels[channelID] else { continue }
                if let retransmit = channel.retransmitQueue.first {
                    return retransmit
                }
                if channel.credits > 0, let next = channel.pendingQueue.first {
                    return next
                }
            }
            return nil
        }
    }

    /// Commits a previously peeked fragment after `CBPeripheralManager.updateValue` returned `true`.
    /// Consumes 1 credit for initial sends and retains the fragment in the bounded replay window.
    public func markOutboundFragmentSent(_ fragment: OutboundFragment) {
        let key = fragment.centralID.uppercased()
        withLock {
            guard var peer = peers[key],
                  var channel = peer.outboundChannels[fragment.channelID]
            else { return }

            if fragment.isRetransmit {
                if let head = channel.retransmitQueue.first,
                   head.recordSeq == fragment.recordSeq && head.fragIndex == fragment.fragIndex {
                    _ = channel.retransmitQueue.popFirst()
                }
            } else {
                if let head = channel.pendingQueue.first,
                   head.recordSeq == fragment.recordSeq && head.fragIndex == fragment.fragIndex {
                    _ = channel.pendingQueue.popFirst()
                    channel.credits = max(0, channel.credits - 1)
                    channel.recordSentForReplay(fragment, capacity: replayWindowCapacity)
                }
            }
            peer.outboundChannels[fragment.channelID] = channel
            peers[key] = peer
        }
    }

    /// Returns any central IDs that currently have eligible outbound bulk fragments ready to send.
    public func centralIDsWithReadyOutbound(now: TimeInterval? = nil) -> [String] {
        let currentTime = now ?? nowProvider()
        return withLock {
            peerOrder.compactMap { key in
                guard let peer = peers[key],
                      peer.isDownlinkSubscribed,
                      currentTime >= peer.pauseUntilUptime
                else { return nil }
                for channel in peer.outboundChannels.values {
                    if !channel.retransmitQueue.isEmpty || (channel.credits > 0 && !channel.pendingQueue.isEmpty) {
                        return peer.canonicalID
                    }
                }
                return nil
            }
        }
    }

    /// True if any central has queued bulk fragments ready to transmit right now.
    public func hasAnyReadyOutbound(now: TimeInterval? = nil) -> Bool {
        !centralIDsWithReadyOutbound(now: now).isEmpty
    }

    // MARK: - Outbound FLOW_CONTROL Queue

    public func enqueueOutboundFlowControl(
        _ pdu: BLEBulkGATTFlowControlPDU,
        for centralID: String
    ) {
        let key = centralID.uppercased()
        withLock {
            var peer = peers[key] ?? PeerState(
                canonicalID: centralID,
                maxPayloadLength: Self.defaultMaxATTValueLength
            )
            if peers[key] == nil {
                peerOrder.append(key)
            }
            peer.enqueueFlowControl(OutboundFlowControlPacket(centralID: peer.canonicalID, pdu: pdu))
            peers[key] = peer
        }
    }

    public func peekNextFlowControlPacket(for centralID: String) -> OutboundFlowControlPacket? {
        let key = centralID.uppercased()
        return withLock {
            peers[key]?.peekFlowControl()
        }
    }

    public func markFlowControlPacketSent(for centralID: String) {
        let key = centralID.uppercased()
        withLock {
            guard var peer = peers[key] else { return }
            peer.popFlowControl()
            peers[key] = peer
        }
    }

    public func centralIDsWithPendingFlowControl() -> [String] {
        withLock {
            peerOrder.compactMap { key in
                guard let peer = peers[key],
                      peer.isFlowControlSubscribed,
                      peer.hasPendingFlowControl
                else { return nil }
                return peer.canonicalID
            }
        }
    }

    // MARK: - Inbound FLOW_CONTROL Handling (Credits, NACK_FRAG, PAUSE_FOR_HID)

    @discardableResult
    public func ingestFlowControlPDU(
        _ wireData: Data,
        from centralID: String,
        now: TimeInterval? = nil
    ) -> FlowControlIngestResult {
        guard let pdu = BLEBulkGATTFlowControlPDU.decode(wireData) else {
            return FlowControlIngestResult(accepted: false)
        }
        return applyFlowControlPDU(pdu, from: centralID, now: now)
    }

    @discardableResult
    public func applyFlowControlPDU(
        _ pdu: BLEBulkGATTFlowControlPDU,
        from centralID: String,
        now: TimeInterval? = nil
    ) -> FlowControlIngestResult {
        let key = centralID.uppercased()
        let currentTime = now ?? nowProvider()

        return withLock {
            var peer = peers[key] ?? PeerState(
                canonicalID: centralID,
                maxPayloadLength: Self.defaultMaxATTValueLength
            )
            if peers[key] == nil {
                peerOrder.append(key)
            }

            switch pdu.op {
            case .grantCredits:
                let added = Int(pdu.valueA)
                if pdu.channelID == 0xFF {
                    for chID in peer.outboundChannels.keys {
                        if var ch = peer.outboundChannels[chID] {
                            ch.credits = min(ch.credits + added, Self.maxCreditsCap)
                            peer.outboundChannels[chID] = ch
                        }
                    }
                } else {
                    var ch = peer.outboundChannels[pdu.channelID] ?? ChannelOutboundState(initialCredits: initialCredits)
                    ch.credits = min(ch.credits + added, Self.maxCreditsCap)
                    peer.outboundChannels[pdu.channelID] = ch
                }
                peers[key] = peer
                return FlowControlIngestResult(accepted: true, op: .grantCredits, channelID: pdu.channelID)

            case .nackFrag:
                let missingSeq = pdu.valueA
                let startingMissingFrag = pdu.valueB
                var queuedCount = 0
                if var ch = peer.outboundChannels[pdu.channelID] {
                    let matching = ch.replayWindow.values
                        .filter { $0.recordSeq == missingSeq && $0.fragIndex >= startingMissingFrag }
                        .sorted { $0.fragIndex < $1.fragIndex }
                    for original in matching {
                        if !ch.retransmitQueue.contains(recordSeq: original.recordSeq, fragIndex: original.fragIndex) {
                            let retransmit = OutboundFragment(
                                centralID: original.centralID,
                                channelID: original.channelID,
                                recordSeq: original.recordSeq,
                                fragIndex: original.fragIndex,
                                fragTotal: original.fragTotal,
                                wireData: original.wireData,
                                isRetransmit: true
                            )
                            ch.retransmitQueue.append(retransmit)
                            queuedCount += 1
                        }
                    }
                    peer.outboundChannels[pdu.channelID] = ch
                }
                peers[key] = peer
                return FlowControlIngestResult(
                    accepted: true,
                    op: .nackFrag,
                    channelID: pdu.channelID,
                    retransmittedCount: queuedCount
                )

            case .pauseForHID:
                let pauseMs = pdu.valueA
                let resumeAt = currentTime + (Double(pauseMs) / 1000.0)
                peer.pauseUntilUptime = max(peer.pauseUntilUptime, resumeAt)
                peers[key] = peer
                return FlowControlIngestResult(
                    accepted: true,
                    op: .pauseForHID,
                    channelID: pdu.channelID,
                    pauseDurationMs: pauseMs
                )
            }
        }
    }

    // MARK: - Inbound Uplink Reassembly

    /// Ingests a single raw uplink fragment (`BULK_UPLINK`), performs duplicate suppression,
    /// gap detection (`NACK_FRAG`), `+4` credit grants every 4 consumed fragments, and 16 MiB cap enforcement.
    /// Any generated `FLOW_CONTROL` PDUs are both returned in `InboundFragmentResult.flowControlPDUs`
    /// and queued onto the peer's outbound `FLOW_CONTROL` queue.
    public func ingestUplinkFragment(
        _ wireData: Data,
        from centralID: String
    ) -> InboundFragmentResult {
        guard let header = BLEBulkGATTFragmentHeader.decode(wireData) else {
            return InboundFragmentResult(rejectedReason: "invalid fragment header")
        }
        let payloadStart = wireData.index(wireData.startIndex, offsetBy: BLEBulkGATTFragmentHeader.byteSize)
        let payload = wireData[payloadStart..<wireData.endIndex]
        let key = centralID.uppercased()

        return withLock {
            var peer = peers[key] ?? PeerState(
                canonicalID: centralID,
                maxPayloadLength: Self.defaultMaxATTValueLength
            )
            if peers[key] == nil {
                peerOrder.append(key)
            }

            var channel = peer.inboundChannels[header.channelID] ?? ChannelInboundState()
            var emittedFlowPDUs: [BLEBulkGATTFlowControlPDU] = []

            // Suppress late duplicates of recently completed records.
            if channel.completedSeqSet.contains(header.recordSeq) {
                peer.inboundChannels[header.channelID] = channel
                peers[key] = peer
                return InboundFragmentResult(wasDuplicate: true)
            }

            // If a new recordSeq arrives while an older incomplete assembly exists, NACK its first missing fragment.
            for (otherSeq, var otherAssembly) in channel.assemblies where otherSeq != header.recordSeq {
                for missingIdx in UInt16(0)..<otherAssembly.fragTotal {
                    if otherAssembly.fragments[missingIdx] == nil {
                        if otherAssembly.nackedIndices.insert(missingIdx).inserted {
                            let nack = BLEBulkGATTFlowControlPDU.nackFrag(
                                channelID: header.channelID,
                                recordSeq: otherSeq,
                                missingFragIndex: missingIdx
                            )
                            emittedFlowPDUs.append(nack)
                            peer.enqueueFlowControl(OutboundFlowControlPacket(centralID: peer.canonicalID, pdu: nack))
                        }
                        break
                    }
                }
                channel.assemblies[otherSeq] = otherAssembly
            }

            var assembly: InboundAssembly
            if let existing = channel.assemblies[header.recordSeq] {
                guard existing.fragTotal == header.fragTotal else {
                    channel.assemblies.removeValue(forKey: header.recordSeq)
                    peer.inboundChannels[header.channelID] = channel
                    peers[key] = peer
                    return InboundFragmentResult(
                        flowControlPDUs: emittedFlowPDUs,
                        rejectedReason: "mismatched fragTotal for recordSeq \(header.recordSeq)"
                    )
                }
                assembly = existing
            } else {
                // Evict oldest incomplete assembly if concurrent cap exceeded.
                if channel.assemblies.count >= Self.maxConcurrentInboundAssembliesPerChannel,
                   let oldestSeq = channel.assemblies.min(by: { $0.value.createdOrder < $1.value.createdOrder })?.key {
                    channel.assemblies.removeValue(forKey: oldestSeq)
                }
                channel.assemblyOrderCounter += 1
                assembly = InboundAssembly(
                    recordSeq: header.recordSeq,
                    fragTotal: header.fragTotal,
                    createdOrder: channel.assemblyOrderCounter
                )
            }

            // Suppress duplicate fragments within an active assembly.
            if assembly.fragments[header.fragIndex] != nil {
                peer.inboundChannels[header.channelID] = channel
                peers[key] = peer
                return InboundFragmentResult(flowControlPDUs: emittedFlowPDUs, wasDuplicate: true)
            }

            // Enforce strict 16 MiB record cap.
            if assembly.totalPayloadBytes + payload.count > maxRecordBytes {
                channel.assemblies.removeValue(forKey: header.recordSeq)
                peer.inboundChannels[header.channelID] = channel
                peers[key] = peer
                return InboundFragmentResult(
                    flowControlPDUs: emittedFlowPDUs,
                    rejectedReason: "record exceeds \(maxRecordBytes) byte limit"
                )
            }

            assembly.fragments[header.fragIndex] = Data(payload)
            assembly.totalPayloadBytes += payload.count
            if header.fragIndex > assembly.highestReceivedIndex {
                assembly.highestReceivedIndex = header.fragIndex
            }
            assembly.nackedIndices.remove(header.fragIndex)

            // Credit accounting: grant +4 credits for every 4 newly consumed uplink fragments.
            channel.consumedSinceLastGrant += 1
            while channel.consumedSinceLastGrant >= creditGrantBatchSize {
                channel.consumedSinceLastGrant -= creditGrantBatchSize
                let grant = BLEBulkGATTFlowControlPDU.grantCredits(
                    channelID: header.channelID,
                    credits: UInt16(creditGrantBatchSize)
                )
                emittedFlowPDUs.append(grant)
                peer.enqueueFlowControl(OutboundFlowControlPacket(centralID: peer.canonicalID, pdu: grant))
            }

            // Gap detection: if any index below highestReceivedIndex is missing, emit NACK_FRAG.
            if assembly.highestReceivedIndex > 0 {
                for candidateIdx in UInt16(0)..<assembly.highestReceivedIndex {
                    if assembly.fragments[candidateIdx] == nil {
                        if assembly.nackedIndices.insert(candidateIdx).inserted {
                            let nack = BLEBulkGATTFlowControlPDU.nackFrag(
                                channelID: header.channelID,
                                recordSeq: header.recordSeq,
                                missingFragIndex: candidateIdx
                            )
                            emittedFlowPDUs.append(nack)
                            peer.enqueueFlowControl(OutboundFlowControlPacket(centralID: peer.canonicalID, pdu: nack))
                        }
                        break
                    }
                }
            }

            // Completion check.
            var completedRecord: ReassembledRecord? = nil
            if assembly.fragments.count == Int(assembly.fragTotal) {
                var reassembled = Data(capacity: assembly.totalPayloadBytes)
                for idx in UInt16(0)..<assembly.fragTotal {
                    if let slice = assembly.fragments[idx] {
                        reassembled.append(slice)
                    }
                }
                channel.assemblies.removeValue(forKey: header.recordSeq)
                channel.markCompleted(header.recordSeq)
                completedRecord = ReassembledRecord(
                    centralID: peer.canonicalID,
                    channelID: header.channelID,
                    recordSeq: header.recordSeq,
                    data: reassembled
                )
            } else {
                channel.assemblies[header.recordSeq] = assembly
            }

            peer.inboundChannels[header.channelID] = channel
            peers[key] = peer
            return InboundFragmentResult(
                completedRecord: completedRecord,
                flowControlPDUs: emittedFlowPDUs,
                wasDuplicate: false
            )
        }
    }

    // MARK: - Inspection & Diagnostics

    public func outboundCredits(for centralID: String, channelID: UInt8) -> Int {
        let key = centralID.uppercased()
        return withLock {
            peers[key]?.outboundChannels[channelID]?.credits ?? initialCredits
        }
    }

    public func pendingOutboundFragmentCount(for centralID: String, channelID: UInt8? = nil) -> Int {
        let key = centralID.uppercased()
        return withLock {
            guard let peer = peers[key] else { return 0 }
            if let channelID {
                guard let ch = peer.outboundChannels[channelID] else { return 0 }
                return ch.pendingQueue.count + ch.retransmitQueue.count
            }
            return peer.outboundChannels.values.reduce(0) { $0 + $1.pendingQueue.count + $1.retransmitQueue.count }
        }
    }

    public func replayWindowCount(for centralID: String, channelID: UInt8) -> Int {
        let key = centralID.uppercased()
        return withLock {
            peers[key]?.outboundChannels[channelID]?.replayWindow.count ?? 0
        }
    }

    public func isPausedForHID(centralID: String, now: TimeInterval? = nil) -> Bool {
        let key = centralID.uppercased()
        let currentTime = now ?? nowProvider()
        return withLock {
            guard let peer = peers[key] else { return false }
            return currentTime < peer.pauseUntilUptime
        }
    }

    public func remainingPauseSeconds(for centralID: String, now: TimeInterval? = nil) -> TimeInterval {
        let key = centralID.uppercased()
        let currentTime = now ?? nowProvider()
        return withLock {
            guard let peer = peers[key] else { return 0 }
            return max(0, peer.pauseUntilUptime - currentTime)
        }
    }

    public func maxPayloadLength(for centralID: String) -> Int {
        let key = centralID.uppercased()
        return withLock {
            peers[key]?.maxPayloadLength ?? Self.defaultMaxATTValueLength
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

// MARK: - P0 (HID) vs P1 (BLE Bulk) Preemptive Anti-Starvation Scheduler (V-04)

/// Coordinates P0 HID preemption over P1 BLE Bulk data and records the 256-entry
/// rolling HID dispatch interval histogram required by V-04.
public final class BLEHIDBulkQoSScheduler: @unchecked Sendable {
    /// Active HID throttle window (100 ms): while HID was active within this window,
    /// P1 bulk sends are capped at `maxBulkFragmentsWhileHIDActive` per drain slice (~60% airtime cap).
    public static let hidActivityWindowSeconds: TimeInterval = 0.100
    /// Maximum P1 bulk fragments permitted per drain slice while HID is actively moving/typing.
    public static let maxBulkFragmentsWhileHIDActive: Int = 2
    /// Rolling histogram size for HID `updateValue` dispatch intervals.
    public static let hidHistogramCapacity: Int = 256

    public struct DrainSliceSummary: Equatable, Sendable {
        public let hidSentCount: Int
        public let hidRemainsPending: Bool
        public let flowControlSentCount: Int
        public let bulkSentCount: Int
        public let bulkThrottledByHID: Bool
        public let bulkHitTXBackpressure: Bool
    }

    private let lock = NSLock()
    private let nowProvider: () -> TimeInterval
    private var _lastHIDActivityUptime: TimeInterval = 0
    private var _lastHIDDispatchUptime: TimeInterval?
    private var _hidDispatchIntervalsMs: [Double] = []
    private var _hidHistogramHead: Int = 0

    public init(nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.nowProvider = nowProvider
    }

    /// Marks HID activity on every `sendKeyboardReport` / `sendPointerReport` / `sendConsumerReport`.
    public func recordHIDActivity(at uptime: TimeInterval? = nil) {
        let now = uptime ?? nowProvider()
        withLock {
            if now > _lastHIDActivityUptime {
                _lastHIDActivityUptime = now
            }
        }
    }

    /// Records a completed P0 HID `updateValue` dispatch into the rolling 256-entry interval histogram.
    public func recordHIDDispatch(at uptime: TimeInterval? = nil) {
        let now = uptime ?? nowProvider()
        withLock {
            if now > _lastHIDActivityUptime {
                _lastHIDActivityUptime = now
            }
            if let prev = _lastHIDDispatchUptime {
                let deltaMs = max(0.0, (now - prev) * 1000.0)
                if _hidDispatchIntervalsMs.count < Self.hidHistogramCapacity {
                    _hidDispatchIntervalsMs.append(deltaMs)
                } else {
                    _hidDispatchIntervalsMs[_hidHistogramHead] = deltaMs
                    _hidHistogramHead = (_hidHistogramHead + 1) % Self.hidHistogramCapacity
                }
            }
            _lastHIDDispatchUptime = now
        }
    }

    public var lastHIDActivityUptime: TimeInterval {
        withLock { _lastHIDActivityUptime }
    }

    /// Returns an ordered snapshot (oldest -> newest) of up to 256 recent HID dispatch intervals in ms.
    public var hidDispatchIntervalsSnapshotMs: [Double] {
        withLock {
            if _hidDispatchIntervalsMs.count < Self.hidHistogramCapacity || _hidHistogramHead == 0 {
                return _hidDispatchIntervalsMs
            }
            return Array(_hidDispatchIntervalsMs[_hidHistogramHead...])
                + Array(_hidDispatchIntervalsMs[..<_hidHistogramHead])
        }
    }

    public func isHIDRecentlyActive(at uptime: TimeInterval? = nil) -> Bool {
        let now = uptime ?? nowProvider()
        return withLock {
            _lastHIDActivityUptime > 0 && (now - _lastHIDActivityUptime) < Self.hidActivityWindowSeconds
        }
    }

    /// Returns `2` while `uptime - lastHIDActivityUptime < 0.100`, else `Int.max` (100% credit-limited rate).
    public func bulkFragmentBudgetForSlice(at uptime: TimeInterval? = nil) -> Int {
        isHIDRecentlyActive(at: uptime) ? Self.maxBulkFragmentsWhileHIDActive : Int.max
    }

    /// Executes one deterministic preemptive P0 -> FlowControl -> P1 drain slice.
    ///
    /// Guarantees:
    /// 1. ALL P0 HID pending packets are drained first.
    /// 2. If ANY P0 HID packet remains queued after `drainP0HID`, ZERO P1 bulk packets are sent.
    /// 3. When P0 is empty, P1 bulk is capped to 2 fragments/slice if HID was active `< 100ms` ago,
    ///    and runs at 100% credit-limited rate once HID has been idle `>= 100ms`.
    @discardableResult
    public func runDrainSlice(
        at uptime: TimeInterval? = nil,
        drainP0HID: () -> (sentCount: Int, stillHasPending: Bool),
        drainFlowControl: () -> Int,
        sendNextP1Bulk: (_ now: TimeInterval) -> BulkSendStep
    ) -> DrainSliceSummary {
        let now = uptime ?? nowProvider()
        let p0 = drainP0HID()
        if p0.stillHasPending {
            return DrainSliceSummary(
                hidSentCount: p0.sentCount,
                hidRemainsPending: true,
                flowControlSentCount: 0,
                bulkSentCount: 0,
                bulkThrottledByHID: false,
                bulkHitTXBackpressure: false
            )
        }

        let flowSent = drainFlowControl()
        let budget = bulkFragmentBudgetForSlice(at: now)
        var bulkSent = 0
        var hitBackpressure = false
        var throttled = false

        while bulkSent < budget {
            switch sendNextP1Bulk(now) {
            case .sent:
                bulkSent += 1
            case .txBackpressure:
                hitBackpressure = true
                return DrainSliceSummary(
                    hidSentCount: p0.sentCount,
                    hidRemainsPending: false,
                    flowControlSentCount: flowSent,
                    bulkSentCount: bulkSent,
                    bulkThrottledByHID: false,
                    bulkHitTXBackpressure: true
                )
            case .noneReady:
                return DrainSliceSummary(
                    hidSentCount: p0.sentCount,
                    hidRemainsPending: false,
                    flowControlSentCount: flowSent,
                    bulkSentCount: bulkSent,
                    bulkThrottledByHID: false,
                    bulkHitTXBackpressure: false
                )
            }
        }

        if budget != Int.max {
            throttled = true
        }

        return DrainSliceSummary(
            hidSentCount: p0.sentCount,
            hidRemainsPending: false,
            flowControlSentCount: flowSent,
            bulkSentCount: bulkSent,
            bulkThrottledByHID: throttled,
            bulkHitTXBackpressure: hitBackpressure
        )
    }

    public enum BulkSendStep: Equatable, Sendable {
        case sent
        case txBackpressure
        case noneReady
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}

// MARK: - BLEL2CAPStreamSession (Encrypted L2CAP CoC Framing)

/// Framing error raised when an L2CAP stream receives a malformed length prefix or oversized record.
public enum BLEL2CAPFramingError: Error, Equatable, Sendable {
    case emptyFrameBody
    case recordTooLarge(Int)
}

/// Pure incremental framer for L2CAP CoC streams using `[4B BE length][channelID 1B][sealedRecord]`.
/// `length` encodes `1 + sealedRecord.count`.
public struct BLEL2CAPRecordFramer: Sendable {
    public static let headerByteSize = 5 // 4B BE length + 1B channelID
    public let maxRecordBytes: Int
    private var buffer = Data()

    public struct DecodedFrame: Equatable, Sendable {
        public let channelID: UInt8
        public let sealedRecord: Data

        public init(channelID: UInt8, sealedRecord: Data) {
            self.channelID = channelID
            self.sealedRecord = sealedRecord
        }
    }

    public init(maxRecordBytes: Int = BLEBulkSessionEngine.maxRecordBytes) {
        self.maxRecordBytes = maxRecordBytes
    }

    public static func encode(channelID: UInt8, sealedRecord: Data) -> Data {
        let bodyLen = UInt32(1 + sealedRecord.count)
        var framed = Data(capacity: 4 + Int(bodyLen))
        framed.append(UInt8((bodyLen >> 24) & 0xFF))
        framed.append(UInt8((bodyLen >> 16) & 0xFF))
        framed.append(UInt8((bodyLen >> 8) & 0xFF))
        framed.append(UInt8(bodyLen & 0xFF))
        framed.append(channelID)
        framed.append(sealedRecord)
        return framed
    }

    public mutating func feed(_ chunk: Data) throws -> [DecodedFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var frames: [DecodedFrame] = []

        while buffer.count >= 4 {
            let s = buffer.startIndex
            let bodyLen = (Int(buffer[s]) << 24)
                | (Int(buffer[s + 1]) << 16)
                | (Int(buffer[s + 2]) << 8)
                | Int(buffer[s + 3])

            guard bodyLen >= 1 else {
                buffer.removeAll()
                throw BLEL2CAPFramingError.emptyFrameBody
            }
            guard bodyLen <= (1 + maxRecordBytes) else {
                buffer.removeAll()
                throw BLEL2CAPFramingError.recordTooLarge(bodyLen - 1)
            }

            let totalNeeded = 4 + bodyLen
            guard buffer.count >= totalNeeded else { break }

            let channelID = buffer[s + 4]
            let recordStart = s + 5
            let recordEnd = s + totalNeeded
            let sealedRecord = Data(buffer[recordStart..<recordEnd])
            frames.append(DecodedFrame(channelID: channelID, sealedRecord: sealedRecord))
            buffer.removeFirst(totalNeeded)
        }
        return frames
    }
}

/// Manages an encrypted `CBL2CAPChannel` (or bound `InputStream`/`OutputStream` pair for testing)
/// using `[4B BE length][channelID 1B][sealedRecord]` framing on a dedicated stream RunLoop thread.
public final class BLEL2CAPStreamSession: NSObject, StreamDelegate, @unchecked Sendable {

    public let peerID: String
    public let psm: CBL2CAPPSM
    public let maxRecordBytes: Int

    public var onRecordReceived: ((_ peerID: String, _ channelID: UInt8, _ sealedRecord: Data) -> Void)? {
        get { withLock { _onRecordReceived } }
        set { withLock { _onRecordReceived = newValue } }
    }

    public var onClosed: ((_ peerID: String, _ error: Error?) -> Void)? {
        get { withLock { _onClosed } }
        set { withLock { _onClosed = newValue } }
    }

    public var isOpen: Bool {
        withLock { _isOpen && !_isClosed }
    }

    private let lock = NSLock()
    private let logger = Logger(subsystem: "com.btscreen.app", category: "ble-l2cap")
    private let channel: CBL2CAPChannel? // Retained strongly so CoreBluetooth keeps the L2CAP channel alive.
    private let inputStream: InputStream
    private let outputStream: OutputStream

    private var _isOpen = false
    private var _isClosed = false
    private var _onRecordReceived: ((String, UInt8, Data) -> Void)?
    private var _onClosed: ((String, Error?) -> Void)?

    private var streamThread: Thread?
    private var streamRunLoop: CFRunLoop?
    private var framer: BLEL2CAPRecordFramer
    private var outboundFrames: [Data] = []
    private var outboundHeadIndex: Int = 0
    private var outboundHeadOffset: Int = 0

    public convenience init(
        channel: CBL2CAPChannel,
        peerID: String,
        maxRecordBytes: Int = BLEBulkSessionEngine.maxRecordBytes
    ) {
        self.init(
            peerID: peerID,
            psm: channel.psm,
            inputStream: channel.inputStream,
            outputStream: channel.outputStream,
            channel: channel,
            maxRecordBytes: maxRecordBytes
        )
    }

    public init(
        peerID: String,
        psm: CBL2CAPPSM,
        inputStream: InputStream,
        outputStream: OutputStream,
        channel: CBL2CAPChannel? = nil,
        maxRecordBytes: Int = BLEBulkSessionEngine.maxRecordBytes
    ) {
        self.peerID = peerID
        self.psm = psm
        self.inputStream = inputStream
        self.outputStream = outputStream
        self.channel = channel
        self.maxRecordBytes = maxRecordBytes
        self.framer = BLEL2CAPRecordFramer(maxRecordBytes: maxRecordBytes)
        super.init()
    }

    deinit {
        close(error: nil)
    }

    public func open() {
        let shouldStart: Bool = withLock {
            guard !_isOpen, !_isClosed else { return false }
            _isOpen = true
            return true
        }
        guard shouldStart else { return }

        let ready = DispatchSemaphore(value: 0)
        // Retain self for the lifetime of the active RunLoop thread so CoreFoundation's
        // non-retaining NSStreamDelegate pointer can never dangle during teardown;
        // close() stops the RunLoop and releases this reference cleanly.
        let thread = Thread { [self] in
            let currentRL = RunLoop.current
            let cfRL = currentRL.getCFRunLoop()
            self.withLock {
                self.streamRunLoop = cfRL
            }

            self.inputStream.delegate = self
            self.outputStream.delegate = self
            self.inputStream.schedule(in: currentRL, forMode: .default)
            self.outputStream.schedule(in: currentRL, forMode: .default)
            self.inputStream.open()
            self.outputStream.open()

            // Keep the RunLoop alive until explicitly closed even if a stream finishes early.
            var context = CFRunLoopSourceContext()
            let keepAliveSource = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context)
            if let keepAliveSource {
                CFRunLoopAddSource(cfRL, keepAliveSource, .defaultMode)
            }
            ready.signal()

            while self.withLock({ !self._isClosed }) {
                let result = CFRunLoopRunInMode(.defaultMode, 0.25, true)
                if result == .stopped || result == .finished {
                    break
                }
            }

            self.inputStream.delegate = nil
            self.outputStream.delegate = nil
            self.inputStream.remove(from: currentRL, forMode: .default)
            self.outputStream.remove(from: currentRL, forMode: .default)
            self.inputStream.close()
            self.outputStream.close()
            if let keepAliveSource {
                CFRunLoopRemoveSource(cfRL, keepAliveSource, .defaultMode)
            }
            self.withLock {
                self.streamRunLoop = nil
                self.streamThread = nil
            }
        }
        thread.name = "com.btscreen.ble.l2cap.\(peerID.suffix(4))"
        thread.qualityOfService = .userInitiated
        withLock {
            self.streamThread = thread
        }
        thread.start()
        ready.wait()
        scheduleWriteFlush()
    }

    @discardableResult
    public func send(sealedRecord: Data, channelID: UInt8) -> Bool {
        guard !sealedRecord.isEmpty, sealedRecord.count <= maxRecordBytes else { return false }
        let framed = BLEL2CAPRecordFramer.encode(channelID: channelID, sealedRecord: sealedRecord)
        let accepted: Bool = withLock {
            guard !_isClosed else { return false }
            outboundFrames.append(framed)
            return true
        }
        guard accepted else { return false }
        scheduleWriteFlush()
        return true
    }

    public func close(error: Error? = nil) {
        let (shouldNotify, rl, callback): (Bool, CFRunLoop?, ((String, Error?) -> Void)?) = withLock {
            guard !_isClosed else { return (false, nil, nil) }
            _isClosed = true
            _isOpen = false
            outboundFrames.removeAll()
            outboundHeadIndex = 0
            outboundHeadOffset = 0
            return (true, streamRunLoop, _onClosed)
        }
        if let rl {
            CFRunLoopStop(rl)
            CFRunLoopWakeUp(rl)
        }
        if shouldNotify {
            callback?(peerID, error)
        }
    }

    private func scheduleWriteFlush() {
        let rl: CFRunLoop? = withLock { streamRunLoop }
        guard let rl else { return }
        CFRunLoopPerformBlock(rl, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
            self?.flushOutboundOnStreamThread()
        }
        CFRunLoopWakeUp(rl)
    }

    private func flushOutboundOnStreamThread() {
        while outputStream.hasSpaceAvailable {
            let chunkInfo: (data: Data, offset: Int)? = withLock {
                guard !_isClosed, outboundHeadIndex < outboundFrames.count else { return nil }
                return (outboundFrames[outboundHeadIndex], outboundHeadOffset)
            }
            guard let chunkInfo else { break }

            let remaining = chunkInfo.data.count - chunkInfo.offset
            guard remaining > 0 else {
                advanceOutboundHead(written: 0)
                continue
            }

            let written: Int = chunkInfo.data.withUnsafeBytes { rawBuf in
                guard let base = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                return outputStream.write(base.advanced(by: chunkInfo.offset), maxLength: remaining)
            }

            if written > 0 {
                advanceOutboundHead(written: written)
            } else if written == 0 {
                break
            } else {
                let err = outputStream.streamError
                logger.notice("BLE L2CAP write error for peer \(self.peerID.suffix(4), privacy: .public)")
                close(error: err)
                break
            }
        }
    }

    private func advanceOutboundHead(written: Int) {
        withLock {
            guard outboundHeadIndex < outboundFrames.count else { return }
            outboundHeadOffset += written
            if outboundHeadOffset >= outboundFrames[outboundHeadIndex].count {
                outboundHeadIndex += 1
                outboundHeadOffset = 0
                if outboundHeadIndex >= 32 && outboundHeadIndex * 2 >= outboundFrames.count {
                    outboundFrames.removeFirst(outboundHeadIndex)
                    outboundHeadIndex = 0
                }
            }
        }
    }

    private func readAvailableOnStreamThread() {
        var scratch = [UInt8](repeating: 0, count: 8192)
        while inputStream.hasBytesAvailable {
            let bytesRead = inputStream.read(&scratch, maxLength: scratch.count)
            if bytesRead > 0 {
                let chunk = Data(bytes: scratch, count: bytesRead)
                do {
                    let decoded = try framer.feed(chunk)
                    if !decoded.isEmpty {
                        let callback = withLock { _onRecordReceived }
                        for frame in decoded {
                            callback?(peerID, frame.channelID, frame.sealedRecord)
                        }
                    }
                } catch {
                    logger.notice("BLE L2CAP framing error for peer \(self.peerID.suffix(4), privacy: .public)")
                    close(error: error)
                    return
                }
            } else if bytesRead == 0 {
                close(error: nil)
                return
            } else {
                close(error: inputStream.streamError)
                return
            }
        }
    }

    // MARK: - StreamDelegate

    public func stream(_ aStream: Stream, handle eventCode: Stream.Event) {
        switch eventCode {
        case .openCompleted:
            if aStream === outputStream {
                flushOutboundOnStreamThread()
            }
        case .hasBytesAvailable:
            if aStream === inputStream {
                readAvailableOnStreamThread()
            }
        case .hasSpaceAvailable:
            if aStream === outputStream {
                flushOutboundOnStreamThread()
            }
        case .errorOccurred:
            close(error: aStream.streamError)
        case .endEncountered:
            close(error: nil)
        default:
            break
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }
}
