import Foundation
import BTScreenCore

// MARK: - Wire Protocol v1 Constants & Errors

public enum LANWireProtocolConstants {
    public static let protocolVersion: UInt8 = 0x01
    public static let protocolMinorVersion: UInt8 = 1
    public static let defaultV11Capabilities: [String] = [
        "ble_bulk_v1",
        "ice_oob_v1",
        "scc_upgrade_v1",
        "file_resume_v1",
        "lz4",
        "lzfse"
    ]
    public static let defaultPort: UInt16 = 58221
    public static let bonjourServiceType: String = "_btscreen._tcp"
    public static let maxRecordLength: Int = 16_777_216 // 16 MiB

    // Chunk flags (0x32 ClipboardChunk & 0x35 FileChunk)
    public static let chunkFlagFinal: UInt8           = 0x01
    public static let chunkFlagCompressedLZ4: UInt8   = 0x02
    public static let chunkFlagCompressedLZFSE: UInt8 = 0x04
    public static let chunkFlagResumeSync: UInt8      = 0x08

    // FileAck status codes (0x36)
    public static let fileAckStatusOK: UInt8               = 0x00
    public static let fileAckStatusRejected: UInt8         = 0x01
    public static let fileAckStatusChecksumMismatch: UInt8 = 0x02
    public static let fileAckStatusResumeAccepted: UInt8   = 0x03

    // Handshake frame types (0x01..0x03)
    public static let frameClientHello: UInt8 = 0x01
    public static let frameServerHello: UInt8 = 0x02
    public static let frameClientAuth: UInt8 = 0x03

    // Control & topology frame types (0x10..0x17)
    public static let frameDeviceInfo: UInt8 = 0x10
    public static let frameHeartbeatPing: UInt8 = 0x11
    public static let frameHeartbeatPong: UInt8 = 0x12
    public static let frameEnterEdge: UInt8 = 0x13
    public static let frameReturnEdge: UInt8 = 0x14
    public static let frameReleaseAll: UInt8 = 0x15
    public static let frameEndpointCandidates: UInt8 = 0x16
    public static let frameChannelUpgrade: UInt8 = 0x17

    // High-frequency HID data plane frame types (0x20..0x23)
    public static let frameKeyboardReport: UInt8 = 0x20
    public static let framePointerReport: UInt8 = 0x21
    public static let framePointerHighRes: UInt8 = 0x22
    public static let frameConsumerReport: UInt8 = 0x23

    // Clipboard & file transfer frame types (0x30..0x36)
    public static let frameClipboardTicket: UInt8 = 0x30
    public static let frameClipboardPullRequest: UInt8 = 0x31
    public static let frameClipboardChunk: UInt8 = 0x32
    public static let frameClipboardAck: UInt8 = 0x33
    public static let frameFileOffer: UInt8 = 0x34
    public static let frameFileChunk: UInt8 = 0x35
    public static let frameFileAck: UInt8 = 0x36

    // Exact handshake frame lengths (including 1B frame type)
    public static let clientHelloLength: Int = 67
    public static let serverHelloPrefixLength: Int = 67
    public static let serverHelloLength: Int = 99
    public static let clientAuthLength: Int = 33
}

public enum LANWireError: Error, Equatable, LocalizedError, Sendable {
    case emptyFrame
    case unknownFrameType(UInt8)
    case invalidPayloadLength(expected: Int, actual: Int)
    case invalidPayload(String)
    case invalidRecordLength(UInt32)
    case jsonCodingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyFrame:
            return "Empty wire frame"
        case .unknownFrameType(let type):
            return String(format: "Unknown wire frame type: 0x%02X", type)
        case .invalidPayloadLength(let expected, let actual):
            return "Invalid wire frame length: expected \(expected), got \(actual)"
        case .invalidPayload(let detail):
            return "Invalid wire payload: \(detail)"
        case .invalidRecordLength(let len):
            return "Invalid TCP record length: \(len)"
        case .jsonCodingFailed(let detail):
            return "Wire JSON coding failed: \(detail)"
        }
    }
}

// MARK: - UUID & ScreenEdge Wire Helpers

public extension UUID {
    /// Big-endian RFC 4122 16-byte raw representation matching Rust `uuid::Uuid::as_bytes()`.
    var rawBytes16: Data {
        withUnsafeBytes(of: self.uuid) { Data($0) }
    }

    init?(rawBytes16 data: Data) {
        guard data.count == 16 else { return nil }
        let bytes = Array(data)
        let tuple: uuid_t = (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        )
        self.init(uuid: tuple)
    }
}

public extension ScreenEdge {
    /// Wire code per `protocol/wire_v1.md`: `0=left, 1=right, 2=top, 3=bottom`.
    var lanWireCode: UInt8 {
        switch self {
        case .left:   return 0
        case .right:  return 1
        case .top:    return 2
        case .bottom: return 3
        }
    }

    init?(lanWireCode: UInt8) {
        switch lanWireCode {
        case 0: self = .left
        case 1: self = .right
        case 2: self = .top
        case 3: self = .bottom
        default: return nil
        }
    }
}

// MARK: - Handshake Models (0x01..0x03)

public enum LANHandshakeMode: UInt8, Equatable, Sendable {
    case pairWithCode = 0x00
    case reconnectWithLTK = 0x01
}

public enum LANHandshakeStatus: UInt8, Equatable, Sendable {
    case ok = 0x00
    case unsupportedVersion = 0x01
    case pairingNotActive = 0x02
    case unknownDevice = 0x03
    case rateLimited = 0x04
}

/// Flight 1: Client -> Server (`0x01`, 67 bytes plaintext).
public struct LANClientHello: Equatable, Sendable {
    public var protocolVersion: UInt8
    public var mode: LANHandshakeMode
    public var clientEphemeralPub: Data // 32 bytes
    public var clientNonce: Data        // 16 bytes
    public var clientDeviceID: UUID     // 16 bytes on wire

    public init(
        protocolVersion: UInt8 = LANWireProtocolConstants.protocolVersion,
        mode: LANHandshakeMode,
        clientEphemeralPub: Data,
        clientNonce: Data,
        clientDeviceID: UUID
    ) {
        self.protocolVersion = protocolVersion
        self.mode = mode
        self.clientEphemeralPub = clientEphemeralPub
        self.clientNonce = clientNonce
        self.clientDeviceID = clientDeviceID
    }

    public func encode() throws -> Data {
        guard clientEphemeralPub.count == 32 else {
            throw LANWireError.invalidPayload("clientEphemeralPub must be 32 bytes")
        }
        guard clientNonce.count == 16 else {
            throw LANWireError.invalidPayload("clientNonce must be 16 bytes")
        }
        var out = Data(capacity: LANWireProtocolConstants.clientHelloLength)
        out.append(LANWireProtocolConstants.frameClientHello)
        out.append(protocolVersion)
        out.append(mode.rawValue)
        out.append(clientEphemeralPub)
        out.append(clientNonce)
        out.append(clientDeviceID.rawBytes16)
        return out
    }

    public static func decode(_ data: Data) throws -> LANClientHello {
        guard data.count == LANWireProtocolConstants.clientHelloLength else {
            throw LANWireError.invalidPayloadLength(
                expected: LANWireProtocolConstants.clientHelloLength,
                actual: data.count
            )
        }
        let s = data.startIndex
        guard data[s] == LANWireProtocolConstants.frameClientHello else {
            throw LANWireError.unknownFrameType(data[s])
        }
        let version = data[s + 1]
        guard let mode = LANHandshakeMode(rawValue: data[s + 2]) else {
            throw LANWireError.invalidPayload("unknown HandshakeMode 0x\(String(format: "%02X", data[s + 2]))")
        }
        let pub = Data(data[(s + 3)..<(s + 35)])
        let nonce = Data(data[(s + 35)..<(s + 51)])
        guard let deviceID = UUID(rawBytes16: Data(data[(s + 51)..<(s + 67)])) else {
            throw LANWireError.invalidPayload("invalid client_device_id UUID bytes")
        }
        return LANClientHello(
            protocolVersion: version,
            mode: mode,
            clientEphemeralPub: pub,
            clientNonce: nonce,
            clientDeviceID: deviceID
        )
    }
}

/// Flight 2: Server -> Client (`0x02`, 99 bytes plaintext).
public struct LANServerHello: Equatable, Sendable {
    public var protocolVersion: UInt8
    public var status: LANHandshakeStatus
    public var serverEphemeralPub: Data // 32 bytes
    public var serverNonce: Data        // 16 bytes
    public var serverDeviceID: UUID     // 16 bytes on wire
    public var serverMAC: Data          // 32 bytes (all-zero if status != .ok)

    public init(
        protocolVersion: UInt8 = LANWireProtocolConstants.protocolVersion,
        status: LANHandshakeStatus,
        serverEphemeralPub: Data,
        serverNonce: Data,
        serverDeviceID: UUID,
        serverMAC: Data = Data(repeating: 0, count: 32)
    ) {
        self.protocolVersion = protocolVersion
        self.status = status
        self.serverEphemeralPub = serverEphemeralPub
        self.serverNonce = serverNonce
        self.serverDeviceID = serverDeviceID
        self.serverMAC = serverMAC
    }

    /// Returns `ServerHello[0..<67]` used in the handshake transcript.
    public func prefixBytes() throws -> Data {
        guard serverEphemeralPub.count == 32 else {
            throw LANWireError.invalidPayload("serverEphemeralPub must be 32 bytes")
        }
        guard serverNonce.count == 16 else {
            throw LANWireError.invalidPayload("serverNonce must be 16 bytes")
        }
        var out = Data(capacity: LANWireProtocolConstants.serverHelloPrefixLength)
        out.append(LANWireProtocolConstants.frameServerHello)
        out.append(protocolVersion)
        out.append(status.rawValue)
        out.append(serverEphemeralPub)
        out.append(serverNonce)
        out.append(serverDeviceID.rawBytes16)
        return out
    }

    public func encode() throws -> Data {
        guard serverMAC.count == 32 else {
            throw LANWireError.invalidPayload("serverMAC must be 32 bytes")
        }
        var out = try prefixBytes()
        out.append(serverMAC)
        return out
    }

    public static func decode(_ data: Data) throws -> LANServerHello {
        guard data.count == LANWireProtocolConstants.serverHelloLength else {
            throw LANWireError.invalidPayloadLength(
                expected: LANWireProtocolConstants.serverHelloLength,
                actual: data.count
            )
        }
        let s = data.startIndex
        guard data[s] == LANWireProtocolConstants.frameServerHello else {
            throw LANWireError.unknownFrameType(data[s])
        }
        let version = data[s + 1]
        guard let status = LANHandshakeStatus(rawValue: data[s + 2]) else {
            throw LANWireError.invalidPayload("unknown HandshakeStatus 0x\(String(format: "%02X", data[s + 2]))")
        }
        let pub = Data(data[(s + 3)..<(s + 35)])
        let nonce = Data(data[(s + 35)..<(s + 51)])
        guard let deviceID = UUID(rawBytes16: Data(data[(s + 51)..<(s + 67)])) else {
            throw LANWireError.invalidPayload("invalid server_device_id UUID bytes")
        }
        let mac = Data(data[(s + 67)..<(s + 99)])
        return LANServerHello(
            protocolVersion: version,
            status: status,
            serverEphemeralPub: pub,
            serverNonce: nonce,
            serverDeviceID: deviceID,
            serverMAC: mac
        )
    }
}

/// Flight 3: Client -> Server (`0x03`, 33 bytes plaintext).
public struct LANClientAuth: Equatable, Sendable {
    public var clientMAC: Data // 32 bytes

    public init(clientMAC: Data) {
        self.clientMAC = clientMAC
    }

    public func encode() throws -> Data {
        guard clientMAC.count == 32 else {
            throw LANWireError.invalidPayload("clientMAC must be 32 bytes")
        }
        var out = Data(capacity: LANWireProtocolConstants.clientAuthLength)
        out.append(LANWireProtocolConstants.frameClientAuth)
        out.append(clientMAC)
        return out
    }

    public static func decode(_ data: Data) throws -> LANClientAuth {
        guard data.count == LANWireProtocolConstants.clientAuthLength else {
            throw LANWireError.invalidPayloadLength(
                expected: LANWireProtocolConstants.clientAuthLength,
                actual: data.count
            )
        }
        let s = data.startIndex
        guard data[s] == LANWireProtocolConstants.frameClientAuth else {
            throw LANWireError.unknownFrameType(data[s])
        }
        return LANClientAuth(clientMAC: Data(data[(s + 1)..<(s + 33)]))
    }
}

// MARK: - JSON Payloads (0x10, 0x16, 0x17, 0x30, 0x31, 0x34)

public struct LANDeviceInfoPayload: Codable, Equatable, Sendable {
    public var deviceID: String
    public var name: String
    public var os: String
    public var protocolVersion: UInt8
    public var displays: [RemoteDisplayDescriptor]
    /// Wire Protocol v1.1 optional minor version (`nil` on legacy v1.0 peers).
    public var protocolMinor: UInt8?
    /// Wire Protocol v1.1 optional negotiated capability tags (`nil` on legacy v1.0 peers).
    public var capabilities: [String]?

    public enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case os
        case protocolVersion = "protocol_version"
        case displays
        case protocolMinor = "protocol_minor"
        case capabilities
    }

    public init(
        deviceID: String,
        name: String,
        os: String,
        protocolVersion: UInt8 = LANWireProtocolConstants.protocolVersion,
        displays: [RemoteDisplayDescriptor] = [],
        protocolMinor: UInt8? = LANWireProtocolConstants.protocolMinorVersion,
        capabilities: [String]? = LANWireProtocolConstants.defaultV11Capabilities
    ) {
        self.deviceID = deviceID
        self.name = name
        self.os = os
        self.protocolVersion = protocolVersion
        self.displays = displays
        self.protocolMinor = protocolMinor
        self.capabilities = capabilities
    }

    /// Effective minor protocol version (`0` for legacy v1.0 peers omitting `protocol_minor`).
    public var effectiveProtocolMinor: UInt8 {
        protocolMinor ?? 0
    }

    /// Returns `true` when the peer advertised `capability` in `capabilities`.
    public func supportsCapability(_ capability: String) -> Bool {
        capabilities?.contains(capability) ?? false
    }
}

/// Active Wi-Fi STA radio metadata included inside `0x16 EndpointCandidates` for SCC channel auditing (§5.1).
public struct LANWiFiSTAInfo: Codable, Equatable, Sendable {
    public var connected: Bool
    public var band: String?
    public var channel: Int?
    public var bandwidthMHz: Int?
    public var supportsSCCGO: Bool

    public enum CodingKeys: String, CodingKey {
        case connected
        case band
        case channel
        case bandwidthMHz = "bandwidth_mhz"
        case supportsSCCGO = "supports_scc_go"
    }

    public init(
        connected: Bool,
        band: String? = nil,
        channel: Int? = nil,
        bandwidthMHz: Int? = nil,
        supportsSCCGO: Bool = false
    ) {
        self.connected = connected
        self.band = band
        self.channel = channel
        self.bandwidthMHz = bandwidthMHz
        self.supportsSCCGO = supportsSCCGO
    }
}

/// One prioritized direct-connect interface candidate carried inside `0x16 EndpointCandidates` (§5.1).
public struct LANDirectCandidate: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var ip: String
    public var port: UInt16
    public var transport: String
    public var scopeHint: String?
    public var priority: Int
    public var mtu: Int?

    public enum CodingKeys: String, CodingKey {
        case id
        case kind
        case ip
        case port
        case transport
        case scopeHint = "scope_hint"
        case priority
        case mtu
    }

    public init(
        id: String,
        kind: String,
        ip: String,
        port: UInt16,
        transport: String = "tcp",
        scopeHint: String? = nil,
        priority: Int,
        mtu: Int? = nil
    ) {
        self.id = id
        self.kind = kind
        self.ip = ip
        self.port = port
        self.transport = transport
        self.scopeHint = scopeHint
        self.priority = priority
        self.mtu = mtu
    }
}

/// Out-of-band direct-connect candidate advertisement (`0x16 EndpointCandidates`, UTF-8 JSON per §5.1).
public struct LANEndpointCandidatesPayload: Codable, Equatable, Sendable {
    public var generationID: UInt64
    public var ttlMS: UInt32
    public var wifiSTA: LANWiFiSTAInfo?
    public var candidates: [LANDirectCandidate]
    public var ltkFingerprintSHA256Prefix: String?
    public var oobBootstrapTokenB64: String?

    public enum CodingKeys: String, CodingKey {
        case generationID = "generation_id"
        case ttlMS = "ttl_ms"
        case wifiSTA = "wifi_sta"
        case candidates
        case ltkFingerprintSHA256Prefix = "ltk_fingerprint_sha256_prefix"
        case oobBootstrapTokenB64 = "oob_bootstrap_token_b64"
    }

    public init(
        generationID: UInt64,
        ttlMS: UInt32 = 15_000,
        wifiSTA: LANWiFiSTAInfo? = nil,
        candidates: [LANDirectCandidate],
        ltkFingerprintSHA256Prefix: String? = nil,
        oobBootstrapTokenB64: String? = nil
    ) {
        self.generationID = generationID
        self.ttlMS = ttlMS
        self.wifiSTA = wifiSTA
        self.candidates = candidates
        self.ltkFingerprintSHA256Prefix = ltkFingerprintSHA256Prefix
        self.oobBootstrapTokenB64 = oobBootstrapTokenB64
    }

    /// Candidates sorted deterministically by descending `priority`, then ascending `id`.
    public var sortedCandidates: [LANDirectCandidate] {
        candidates.sorted { lhs, rhs in
            if lhs.priority != rhs.priority {
                return lhs.priority > rhs.priority
            }
            return lhs.id < rhs.id
        }
    }
}

/// Action code for `0x17 ChannelUpgrade` (§5.1).
public enum LANChannelUpgradeAction: UInt8, Codable, Equatable, Sendable {
    case req      = 0x01
    case ack      = 0x02
    case ready    = 0x03
    case teardown = 0x04
}

/// JSON body for `0x17 ChannelUpgrade` with `action == .req` (`0x01`).
public struct LANChannelUpgradeReqBody: Codable, Equatable, Sendable {
    public var targetTier: String
    public var transferID: String
    public var payloadBytes: UInt64
    public var localSTAChannel: Int?
    public var localSTABand: String?
    public var canJoinWithoutDrop: Bool

    public enum CodingKeys: String, CodingKey {
        case targetTier = "target_tier"
        case transferID = "transfer_id"
        case payloadBytes = "payload_bytes"
        case localSTAChannel = "local_sta_channel"
        case localSTABand = "local_sta_band"
        case canJoinWithoutDrop = "can_join_without_drop"
    }

    public init(
        targetTier: String,
        transferID: String,
        payloadBytes: UInt64,
        localSTAChannel: Int? = nil,
        localSTABand: String? = nil,
        canJoinWithoutDrop: Bool
    ) {
        self.targetTier = targetTier
        self.transferID = transferID
        self.payloadBytes = payloadBytes
        self.localSTAChannel = localSTAChannel
        self.localSTABand = localSTABand
        self.canJoinWithoutDrop = canJoinWithoutDrop
    }
}

/// JSON body for `0x17 ChannelUpgrade` with `action == .ack` (`0x02`).
public struct LANChannelUpgradeAckBody: Codable, Equatable, Sendable {
    public var status: String
    public var operatingChannel: Int?
    public var sccLocked: Bool?
    public var ephemeralSSID: String?
    public var ephemeralPSK: String?
    public var linkLocalIPv6: String?
    public var apipaIPv4: String?
    public var port: UInt16?
    public var idleTeardownSec: Int?

    public enum CodingKeys: String, CodingKey {
        case status
        case operatingChannel = "operating_channel"
        case sccLocked = "scc_locked"
        case ephemeralSSID = "ephemeral_ssid"
        case ephemeralPSK = "ephemeral_psk"
        case linkLocalIPv6 = "link_local_ipv6"
        case apipaIPv4 = "apipa_ipv4"
        case port
        case idleTeardownSec = "idle_teardown_sec"
    }

    public init(
        status: String,
        operatingChannel: Int? = nil,
        sccLocked: Bool? = nil,
        ephemeralSSID: String? = nil,
        ephemeralPSK: String? = nil,
        linkLocalIPv6: String? = nil,
        apipaIPv4: String? = nil,
        port: UInt16? = nil,
        idleTeardownSec: Int? = nil
    ) {
        self.status = status
        self.operatingChannel = operatingChannel
        self.sccLocked = sccLocked
        self.ephemeralSSID = ephemeralSSID
        self.ephemeralPSK = ephemeralPSK
        self.linkLocalIPv6 = linkLocalIPv6
        self.apipaIPv4 = apipaIPv4
        self.port = port
        self.idleTeardownSec = idleTeardownSec
    }
}

/// Binary+JSON frame for `0x17 ChannelUpgrade` (§5.1):
/// `[1B FrameType=0x17][1B action][16B upgradeUUID (RFC4122 BE)][0..N bytes UTF-8 JSON]`.
public struct LANChannelUpgradeFrame: Equatable, Sendable {
    public static let minimumFrameLength: Int = 18

    public var action: LANChannelUpgradeAction
    public var upgradeUUID: UUID
    public var bodyJSON: Data

    public init(action: LANChannelUpgradeAction, upgradeUUID: UUID, bodyJSON: Data = Data()) {
        self.action = action
        self.upgradeUUID = upgradeUUID
        self.bodyJSON = bodyJSON
    }

    public init(req body: LANChannelUpgradeReqBody, upgradeUUID: UUID = UUID()) throws {
        self.action = .req
        self.upgradeUUID = upgradeUUID
        self.bodyJSON = try Self.encodeDeterministicJSON(body)
    }

    public init(ack body: LANChannelUpgradeAckBody, upgradeUUID: UUID) throws {
        self.action = .ack
        self.upgradeUUID = upgradeUUID
        self.bodyJSON = try Self.encodeDeterministicJSON(body)
    }

    public func decodeReqBody() throws -> LANChannelUpgradeReqBody {
        guard action == .req else {
            throw LANWireError.invalidPayload(
                "Expected ChannelUpgrade action .req (0x01), got 0x\(String(format: "%02X", action.rawValue))"
            )
        }
        return try Self.decodeJSONBody(LANChannelUpgradeReqBody.self, from: bodyJSON)
    }

    public func decodeAckBody() throws -> LANChannelUpgradeAckBody {
        guard action == .ack else {
            throw LANWireError.invalidPayload(
                "Expected ChannelUpgrade action .ack (0x02), got 0x\(String(format: "%02X", action.rawValue))"
            )
        }
        return try Self.decodeJSONBody(LANChannelUpgradeAckBody.self, from: bodyJSON)
    }

    public func encode() throws -> Data {
        if !bodyJSON.isEmpty, String(data: bodyJSON, encoding: .utf8) == nil {
            throw LANWireError.invalidPayload("ChannelUpgrade bodyJSON must be valid UTF-8")
        }
        var out = Data(capacity: Self.minimumFrameLength + bodyJSON.count)
        out.append(LANWireProtocolConstants.frameChannelUpgrade)
        out.append(action.rawValue)
        out.append(upgradeUUID.rawBytes16)
        out.append(bodyJSON)
        return out
    }

    public static func decode(_ data: Data) throws -> LANChannelUpgradeFrame {
        guard data.count >= Self.minimumFrameLength else {
            throw LANWireError.invalidPayloadLength(expected: Self.minimumFrameLength, actual: data.count)
        }
        let s = data.startIndex
        guard data[s] == LANWireProtocolConstants.frameChannelUpgrade else {
            throw LANWireError.unknownFrameType(data[s])
        }
        guard let action = LANChannelUpgradeAction(rawValue: data[s + 1]) else {
            throw LANWireError.invalidPayload("unknown ChannelUpgradeAction 0x\(String(format: "%02X", data[s + 1]))")
        }
        guard let uuid = UUID(rawBytes16: Data(data[(s + 2)..<(s + 18)])) else {
            throw LANWireError.invalidPayload("invalid ChannelUpgrade upgrade_uuid bytes")
        }
        let body = Data(data[(s + 18)..<data.endIndex])
        if !body.isEmpty, String(data: body, encoding: .utf8) == nil {
            throw LANWireError.invalidPayload("ChannelUpgrade body is not valid UTF-8")
        }
        return LANChannelUpgradeFrame(action: action, upgradeUUID: uuid, bodyJSON: body)
    }

    private static func encodeDeterministicJSON<T: Encodable>(_ value: T) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(value)
        } catch {
            throw LANWireError.jsonCodingFailed(error.localizedDescription)
        }
    }

    private static func decodeJSONBody<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw LANWireError.jsonCodingFailed(error.localizedDescription)
        }
    }
}

public struct LANClipboardTicketPayload: Codable, Equatable, Sendable {
    public var ticketID: String
    public var mimeTypes: [String]
    public var byteLength: UInt64
    public var inlineUTF8: String?
    /// Wire Protocol v1.1 optional pre-compression payload length.
    public var originalByteLength: UInt64?
    /// Wire Protocol v1.1 optional compression tag (`"none"`, `"webp"`, `"jpeg"`, `"lz4"`, `"lzfse"`).
    public var compression: String?

    public enum CodingKeys: String, CodingKey {
        case ticketID = "ticket_id"
        case mimeTypes = "mime_types"
        case byteLength = "byte_length"
        case inlineUTF8 = "inline_utf8"
        case originalByteLength = "original_byte_length"
        case compression
    }

    public init(
        ticketID: String,
        mimeTypes: [String],
        byteLength: UInt64,
        inlineUTF8: String? = nil,
        originalByteLength: UInt64? = nil,
        compression: String? = nil
    ) {
        self.ticketID = ticketID
        self.mimeTypes = mimeTypes
        self.byteLength = byteLength
        self.inlineUTF8 = inlineUTF8
        self.originalByteLength = originalByteLength
        self.compression = compression
    }
}

public struct LANClipboardPullRequestPayload: Codable, Equatable, Sendable {
    public var ticketID: String
    public var preferredMime: String?

    public enum CodingKeys: String, CodingKey {
        case ticketID = "ticket_id"
        case preferredMime = "preferred_mime"
    }

    public init(ticketID: String, preferredMime: String? = nil) {
        self.ticketID = ticketID
        self.preferredMime = preferredMime
    }
}

public struct LANFileOfferPayload: Codable, Equatable, Sendable {
    public var transferID: String
    public var filename: String
    public var totalBytes: UInt64
    public var sha256Hex: String
    /// Wire Protocol v1.1 optional starting byte offset for resumable transfers.
    public var resumeOffset: UInt64?
    /// Wire Protocol v1.1 optional sender chunk size in bytes.
    public var chunkSize: UInt32?
    /// Wire Protocol v1.1 optional chunk compression algorithm (`"none"`, `"lz4"`, `"lzfse"`).
    public var compression: String?
    /// Wire Protocol v1.1 optional MIME content type hint.
    public var contentMime: String?

    public enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case filename
        case totalBytes = "total_bytes"
        case sha256Hex = "sha256_hex"
        case resumeOffset = "resume_offset"
        case chunkSize = "chunk_size"
        case compression
        case contentMime = "content_mime"
    }

    public init(
        transferID: String,
        filename: String,
        totalBytes: UInt64,
        sha256Hex: String,
        resumeOffset: UInt64? = nil,
        chunkSize: UInt32? = nil,
        compression: String? = nil,
        contentMime: String? = nil
    ) {
        self.transferID = transferID
        self.filename = filename
        self.totalBytes = totalBytes
        self.sha256Hex = sha256Hex
        self.resumeOffset = resumeOffset
        self.chunkSize = chunkSize
        self.compression = compression
        self.contentMime = contentMime
    }
}

// MARK: - Complete Plaintext Wire Frame Union

public enum LANWireFrame: Equatable, Sendable {
    // 0x01..0x03 Handshake
    case clientHello(LANClientHello)
    case serverHello(LANServerHello)
    case clientAuth(LANClientAuth)

    // 0x10..0x17 Control & Topology
    case deviceInfo(LANDeviceInfoPayload)
    case heartbeatPing(timestampMS: UInt64)
    case heartbeatPong(timestampMS: UInt64)
    case enterEdge(edge: ScreenEdge, normalizedRatio: Float, displayIndex: UInt8)
    case returnEdge(edge: ScreenEdge, normalizedRatio: Float, displayIndex: UInt8)
    case releaseAll
    case endpointCandidates(LANEndpointCandidatesPayload)
    case channelUpgrade(LANChannelUpgradeFrame)

    // 0x20..0x23 High-Frequency HID Data Plane
    case keyboard(KeyboardReport)
    case pointer(PointerReport)
    case pointerHighRes(buttons: UInt8, dx: Int16, dy: Int16, wheelV: Int16, wheelH: Int16, flags: UInt8)
    case consumer(ConsumerReport)

    // 0x30..0x36 Clipboard & File Transfer
    case clipboardTicket(LANClipboardTicketPayload)
    case clipboardPullRequest(LANClipboardPullRequestPayload)
    case clipboardChunk(ticketID: UUID, seq: UInt32, isFinal: Bool, data: Data, flags: UInt8 = 0)
    case clipboardAck(ticketID: UUID, status: UInt8)
    case fileOffer(LANFileOfferPayload)
    case fileChunk(transferID: UUID, seq: UInt32, isFinal: Bool, data: Data, flags: UInt8 = 0)
    case fileAck(transferID: UUID, status: UInt8, confirmedOffset: UInt64? = nil, partialSHA256: Data? = nil)

    public var frameType: UInt8 {
        switch self {
        case .clientHello:          return LANWireProtocolConstants.frameClientHello
        case .serverHello:          return LANWireProtocolConstants.frameServerHello
        case .clientAuth:           return LANWireProtocolConstants.frameClientAuth
        case .deviceInfo:           return LANWireProtocolConstants.frameDeviceInfo
        case .heartbeatPing:        return LANWireProtocolConstants.frameHeartbeatPing
        case .heartbeatPong:        return LANWireProtocolConstants.frameHeartbeatPong
        case .enterEdge:            return LANWireProtocolConstants.frameEnterEdge
        case .returnEdge:           return LANWireProtocolConstants.frameReturnEdge
        case .releaseAll:           return LANWireProtocolConstants.frameReleaseAll
        case .endpointCandidates:   return LANWireProtocolConstants.frameEndpointCandidates
        case .channelUpgrade:       return LANWireProtocolConstants.frameChannelUpgrade
        case .keyboard:             return LANWireProtocolConstants.frameKeyboardReport
        case .pointer:              return LANWireProtocolConstants.framePointerReport
        case .pointerHighRes:       return LANWireProtocolConstants.framePointerHighRes
        case .consumer:             return LANWireProtocolConstants.frameConsumerReport
        case .clipboardTicket:      return LANWireProtocolConstants.frameClipboardTicket
        case .clipboardPullRequest: return LANWireProtocolConstants.frameClipboardPullRequest
        case .clipboardChunk:       return LANWireProtocolConstants.frameClipboardChunk
        case .clipboardAck:         return LANWireProtocolConstants.frameClipboardAck
        case .fileOffer:            return LANWireProtocolConstants.frameFileOffer
        case .fileChunk:            return LANWireProtocolConstants.frameFileChunk
        case .fileAck:              return LANWireProtocolConstants.frameFileAck
        }
    }

    /// Resolves the v1.1 chunk compression algorithm from `flags` (`0x02=LZ4`, `0x04=LZFSE`).
    public static func chunkCompressionAlgorithm(fromFlags flags: UInt8) -> ChunkCompressionAlgorithm {
        if (flags & LANWireProtocolConstants.chunkFlagCompressedLZ4) != 0 {
            return .lz4
        }
        if (flags & LANWireProtocolConstants.chunkFlagCompressedLZFSE) != 0 {
            return .lzfse
        }
        return .none
    }

    /// Prepends the 8-byte big-endian `byte_offset` prefix used with `CHUNK_FLAG_RESUME_SYNC` (§5.2.3).
    public static func encodeResumeSyncPayload(byteOffset: UInt64, chunkPayload: Data) -> Data {
        var out = Data(capacity: 8 + chunkPayload.count)
        appendUInt64BE(byteOffset, to: &out)
        out.append(chunkPayload)
        return out
    }

    /// Extracts the 8-byte big-endian `byte_offset` prefix from a `CHUNK_FLAG_RESUME_SYNC` chunk body (§5.2.3).
    public static func decodeResumeSyncPayload(_ data: Data) throws -> (byteOffset: UInt64, chunkPayload: Data) {
        guard data.count >= 8 else {
            throw LANWireError.invalidPayloadLength(expected: 8, actual: data.count)
        }
        let offset = readUInt64BE(data, at: 0)
        let bodyStart = data.index(data.startIndex, offsetBy: 8)
        return (byteOffset: offset, chunkPayload: Data(data[bodyStart..<data.endIndex]))
    }

    /// Serializes this frame into `[FrameType (1B) || Payload]` per `protocol/wire_v1.md`.
    public func encode() throws -> Data {
        switch self {
        case .clientHello(let h):
            return try h.encode()
        case .serverHello(let h):
            return try h.encode()
        case .clientAuth(let a):
            return try a.encode()

        case .deviceInfo(let payload):
            return try Self.encodeJSONFrame(type: LANWireProtocolConstants.frameDeviceInfo, payload)
        case .heartbeatPing(let ts):
            var out = Data(capacity: 9)
            out.append(LANWireProtocolConstants.frameHeartbeatPing)
            Self.appendUInt64BE(ts, to: &out)
            return out
        case .heartbeatPong(let ts):
            var out = Data(capacity: 9)
            out.append(LANWireProtocolConstants.frameHeartbeatPong)
            Self.appendUInt64BE(ts, to: &out)
            return out
        case .enterEdge(let edge, let ratio, let displayIndex):
            return Self.encodeEdgeFrame(
                type: LANWireProtocolConstants.frameEnterEdge,
                edge: edge,
                ratio: ratio,
                displayIndex: displayIndex
            )
        case .returnEdge(let edge, let ratio, let displayIndex):
            return Self.encodeEdgeFrame(
                type: LANWireProtocolConstants.frameReturnEdge,
                edge: edge,
                ratio: ratio,
                displayIndex: displayIndex
            )
        case .releaseAll:
            return Data([LANWireProtocolConstants.frameReleaseAll])
        case .endpointCandidates(let payload):
            return try Self.encodeJSONFrame(type: LANWireProtocolConstants.frameEndpointCandidates, payload)
        case .channelUpgrade(let upgrade):
            return try upgrade.encode()

        case .keyboard(let report):
            var out = Data(capacity: 9)
            out.append(LANWireProtocolConstants.frameKeyboardReport)
            out.append(contentsOf: report.payloadBytes)
            return out
        case .pointer(let report):
            var out = Data(capacity: 6)
            out.append(LANWireProtocolConstants.framePointerReport)
            out.append(contentsOf: report.payloadBytes)
            return out
        case .pointerHighRes(let buttons, let dx, let dy, let wheelV, let wheelH, let flags):
            var out = Data(capacity: 11)
            out.append(LANWireProtocolConstants.framePointerHighRes)
            out.append(buttons)
            Self.appendInt16BE(dx, to: &out)
            Self.appendInt16BE(dy, to: &out)
            Self.appendInt16BE(wheelV, to: &out)
            Self.appendInt16BE(wheelH, to: &out)
            out.append(flags)
            return out
        case .consumer(let report):
            var out = Data(capacity: 3)
            out.append(LANWireProtocolConstants.frameConsumerReport)
            out.append(contentsOf: report.payloadBytes)
            return out

        case .clipboardTicket(let payload):
            return try Self.encodeJSONFrame(type: LANWireProtocolConstants.frameClipboardTicket, payload)
        case .clipboardPullRequest(let payload):
            return try Self.encodeJSONFrame(type: LANWireProtocolConstants.frameClipboardPullRequest, payload)
        case .clipboardChunk(let ticketID, let seq, let isFinal, let payload, let flags):
            return Self.encodeChunkFrame(
                type: LANWireProtocolConstants.frameClipboardChunk,
                id: ticketID,
                seq: seq,
                isFinal: isFinal,
                extraFlags: flags,
                data: payload
            )
        case .clipboardAck(let ticketID, let status):
            return Self.encodeAckFrame(type: LANWireProtocolConstants.frameClipboardAck, id: ticketID, status: status)
        case .fileOffer(let payload):
            return try Self.encodeJSONFrame(type: LANWireProtocolConstants.frameFileOffer, payload)
        case .fileChunk(let transferID, let seq, let isFinal, let payload, let flags):
            return Self.encodeChunkFrame(
                type: LANWireProtocolConstants.frameFileChunk,
                id: transferID,
                seq: seq,
                isFinal: isFinal,
                extraFlags: flags,
                data: payload
            )
        case .fileAck(let transferID, let status, let confirmedOffset, let partialSHA256):
            return try Self.encodeFileAckFrame(
                transferID: transferID,
                status: status,
                confirmedOffset: confirmedOffset,
                partialSHA256: partialSHA256
            )
        }
    }

    /// Decodes a plaintext `[FrameType (1B) || Payload]` buffer per `protocol/wire_v1.md`.
    public static func decode(_ data: Data) throws -> LANWireFrame {
        guard let first = data.first else {
            throw LANWireError.emptyFrame
        }
        let s = data.startIndex
        let payload = data[(s + 1)..<data.endIndex]

        switch first {
        case LANWireProtocolConstants.frameClientHello:
            return .clientHello(try LANClientHello.decode(data))
        case LANWireProtocolConstants.frameServerHello:
            return .serverHello(try LANServerHello.decode(data))
        case LANWireProtocolConstants.frameClientAuth:
            return .clientAuth(try LANClientAuth.decode(data))

        case LANWireProtocolConstants.frameDeviceInfo:
            return .deviceInfo(try decodeJSON(LANDeviceInfoPayload.self, from: payload))
        case LANWireProtocolConstants.frameHeartbeatPing:
            guard payload.count == 8 else {
                throw LANWireError.invalidPayloadLength(expected: 9, actual: data.count)
            }
            return .heartbeatPing(timestampMS: readUInt64BE(data, at: 1))
        case LANWireProtocolConstants.frameHeartbeatPong:
            guard payload.count == 8 else {
                throw LANWireError.invalidPayloadLength(expected: 9, actual: data.count)
            }
            return .heartbeatPong(timestampMS: readUInt64BE(data, at: 1))
        case LANWireProtocolConstants.frameEnterEdge:
            let (edge, ratio, idx) = try decodeEdgePayload(data)
            return .enterEdge(edge: edge, normalizedRatio: ratio, displayIndex: idx)
        case LANWireProtocolConstants.frameReturnEdge:
            let (edge, ratio, idx) = try decodeEdgePayload(data)
            return .returnEdge(edge: edge, normalizedRatio: ratio, displayIndex: idx)
        case LANWireProtocolConstants.frameReleaseAll:
            guard payload.isEmpty else {
                throw LANWireError.invalidPayloadLength(expected: 1, actual: data.count)
            }
            return .releaseAll
        case LANWireProtocolConstants.frameEndpointCandidates:
            return .endpointCandidates(try decodeJSON(LANEndpointCandidatesPayload.self, from: payload))
        case LANWireProtocolConstants.frameChannelUpgrade:
            return .channelUpgrade(try LANChannelUpgradeFrame.decode(data))

        case LANWireProtocolConstants.frameKeyboardReport:
            guard payload.count == 8 else {
                throw LANWireError.invalidPayloadLength(expected: 9, actual: data.count)
            }
            let modifiers = HIDModifiers(rawValue: data[s + 1])
            let reserved = data[s + 2]
            var keys: [UInt8] = []
            keys.reserveCapacity(6)
            for i in 0..<6 {
                let k = data[s + 3 + i]
                if k != 0 { keys.append(k) }
            }
            return .keyboard(KeyboardReport(modifiers: modifiers, reserved: reserved, keycodes: keys))

        case LANWireProtocolConstants.framePointerReport:
            guard payload.count == 5 else {
                throw LANWireError.invalidPayloadLength(expected: 6, actual: data.count)
            }
            return .pointer(
                PointerReport(
                    buttons: HIDMouseButtons(rawValue: data[s + 1]),
                    dx: Int8(bitPattern: data[s + 2]),
                    dy: Int8(bitPattern: data[s + 3]),
                    wheelV: Int8(bitPattern: data[s + 4]),
                    wheelH: Int8(bitPattern: data[s + 5])
                )
            )

        case LANWireProtocolConstants.framePointerHighRes:
            guard payload.count == 10 else {
                throw LANWireError.invalidPayloadLength(expected: 11, actual: data.count)
            }
            return .pointerHighRes(
                buttons: data[s + 1],
                dx: readInt16BE(data, at: 2),
                dy: readInt16BE(data, at: 4),
                wheelV: readInt16BE(data, at: 6),
                wheelH: readInt16BE(data, at: 8),
                flags: data[s + 10]
            )

        case LANWireProtocolConstants.frameConsumerReport:
            guard payload.count == 2 else {
                throw LANWireError.invalidPayloadLength(expected: 3, actual: data.count)
            }
            let bitmask = UInt16(data[s + 1]) | (UInt16(data[s + 2]) << 8)
            return .consumer(ConsumerReport(bitmask: bitmask))

        case LANWireProtocolConstants.frameClipboardTicket:
            return .clipboardTicket(try decodeJSON(LANClipboardTicketPayload.self, from: payload))
        case LANWireProtocolConstants.frameClipboardPullRequest:
            return .clipboardPullRequest(try decodeJSON(LANClipboardPullRequestPayload.self, from: payload))
        case LANWireProtocolConstants.frameClipboardChunk:
            let (id, seq, isFinal, extraFlags, body) = try decodeChunkPayload(data)
            return .clipboardChunk(ticketID: id, seq: seq, isFinal: isFinal, data: body, flags: extraFlags)
        case LANWireProtocolConstants.frameClipboardAck:
            let (id, status) = try decodeAckPayload(data)
            return .clipboardAck(ticketID: id, status: status)

        case LANWireProtocolConstants.frameFileOffer:
            return .fileOffer(try decodeJSON(LANFileOfferPayload.self, from: payload))
        case LANWireProtocolConstants.frameFileChunk:
            let (id, seq, isFinal, extraFlags, body) = try decodeChunkPayload(data)
            return .fileChunk(transferID: id, seq: seq, isFinal: isFinal, data: body, flags: extraFlags)
        case LANWireProtocolConstants.frameFileAck:
            let (id, status, confirmedOffset, partialSHA256) = try decodeFileAckPayload(data)
            return .fileAck(
                transferID: id,
                status: status,
                confirmedOffset: confirmedOffset,
                partialSHA256: partialSHA256
            )

        default:
            throw LANWireError.unknownFrameType(first)
        }
    }

    // MARK: - Private Binary Codec Helpers

    private static func encodeJSONFrame<T: Encodable>(type: UInt8, _ value: T) throws -> Data {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let json = try encoder.encode(value)
            var out = Data(capacity: 1 + json.count)
            out.append(type)
            out.append(json)
            return out
        } catch {
            throw LANWireError.jsonCodingFailed(error.localizedDescription)
        }
    }

    private static func decodeJSON<T: Decodable>(_ type: T.Type, from slice: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: Data(slice))
        } catch {
            throw LANWireError.jsonCodingFailed(error.localizedDescription)
        }
    }

    private static func encodeEdgeFrame(type: UInt8, edge: ScreenEdge, ratio: Float, displayIndex: UInt8) -> Data {
        var out = Data(capacity: 7)
        out.append(type)
        out.append(edge.lanWireCode)
        appendUInt32BE(ratio.bitPattern, to: &out)
        out.append(displayIndex)
        return out
    }

    private static func decodeEdgePayload(_ data: Data) throws -> (ScreenEdge, Float, UInt8) {
        guard data.count == 7 else {
            throw LANWireError.invalidPayloadLength(expected: 7, actual: data.count)
        }
        let s = data.startIndex
        guard let edge = ScreenEdge(lanWireCode: data[s + 1]) else {
            throw LANWireError.invalidPayload("invalid edge byte 0x\(String(format: "%02X", data[s + 1]))")
        }
        let ratio = Float(bitPattern: readUInt32BE(data, at: 2))
        guard ratio.isFinite else {
            throw LANWireError.invalidPayload("non-finite edge normalized_ratio")
        }
        let displayIndex = data[s + 6]
        return (edge, ratio, displayIndex)
    }

    private static func encodeChunkFrame(
        type: UInt8,
        id: UUID,
        seq: UInt32,
        isFinal: Bool,
        extraFlags: UInt8,
        data: Data
    ) -> Data {
        var out = Data(capacity: 22 + data.count)
        out.append(type)
        out.append(id.rawBytes16)
        appendUInt32BE(seq, to: &out)
        let wireFlags = (isFinal ? LANWireProtocolConstants.chunkFlagFinal : 0x00) | extraFlags
        out.append(wireFlags)
        out.append(data)
        return out
    }

    private static func decodeChunkPayload(_ data: Data) throws -> (UUID, UInt32, Bool, UInt8, Data) {
        guard data.count >= 22 else {
            throw LANWireError.invalidPayloadLength(expected: 22, actual: data.count)
        }
        let s = data.startIndex
        guard let id = UUID(rawBytes16: Data(data[(s + 1)..<(s + 17)])) else {
            throw LANWireError.invalidPayload("invalid chunk UUID bytes")
        }
        let seq = readUInt32BE(data, at: 17)
        let rawFlags = data[s + 21]
        let isFinal = (rawFlags & LANWireProtocolConstants.chunkFlagFinal) != 0
        let extraFlags = rawFlags & ~LANWireProtocolConstants.chunkFlagFinal
        let body = Data(data[(s + 22)..<data.endIndex])
        return (id, seq, isFinal, extraFlags, body)
    }

    private static func encodeAckFrame(type: UInt8, id: UUID, status: UInt8) -> Data {
        var out = Data(capacity: 18)
        out.append(type)
        out.append(id.rawBytes16)
        out.append(status)
        return out
    }

    private static func decodeAckPayload(_ data: Data) throws -> (UUID, UInt8) {
        guard data.count == 18 else {
            throw LANWireError.invalidPayloadLength(expected: 18, actual: data.count)
        }
        let s = data.startIndex
        guard let id = UUID(rawBytes16: Data(data[(s + 1)..<(s + 17)])) else {
            throw LANWireError.invalidPayload("invalid ack UUID bytes")
        }
        return (id, data[s + 17])
    }

    private static func encodeFileAckFrame(
        transferID: UUID,
        status: UInt8,
        confirmedOffset: UInt64?,
        partialSHA256: Data?
    ) throws -> Data {
        if status == LANWireProtocolConstants.fileAckStatusResumeAccepted {
            guard let offset = confirmedOffset, let sha = partialSHA256 else {
                throw LANWireError.invalidPayload("FileAck status 0x03 requires confirmedOffset and partialSHA256")
            }
            guard sha.count == 32 else {
                throw LANWireError.invalidPayload("FileAck partialSHA256 must be 32 bytes, got \(sha.count)")
            }
            var out = Data(capacity: 58)
            out.append(LANWireProtocolConstants.frameFileAck)
            out.append(transferID.rawBytes16)
            out.append(status)
            appendUInt64BE(offset, to: &out)
            out.append(sha)
            return out
        }

        if confirmedOffset != nil || partialSHA256 != nil {
            throw LANWireError.invalidPayload("confirmedOffset/partialSHA256 are only valid for FileAck status 0x03")
        }
        return encodeAckFrame(type: LANWireProtocolConstants.frameFileAck, id: transferID, status: status)
    }

    private static func decodeFileAckPayload(_ data: Data) throws -> (UUID, UInt8, UInt64?, Data?) {
        let s = data.startIndex
        if data.count == 18 {
            guard let id = UUID(rawBytes16: Data(data[(s + 1)..<(s + 17)])) else {
                throw LANWireError.invalidPayload("invalid FileAck UUID bytes")
            }
            let status = data[s + 17]
            guard status != LANWireProtocolConstants.fileAckStatusResumeAccepted else {
                throw LANWireError.invalidPayloadLength(expected: 58, actual: data.count)
            }
            return (id, status, nil, nil)
        }

        if data.count == 58 {
            guard let id = UUID(rawBytes16: Data(data[(s + 1)..<(s + 17)])) else {
                throw LANWireError.invalidPayload("invalid FileAck UUID bytes")
            }
            let status = data[s + 17]
            guard status == LANWireProtocolConstants.fileAckStatusResumeAccepted else {
                throw LANWireError.invalidPayload(
                    "58-byte FileAck requires status 0x03, got 0x\(String(format: "%02X", status))"
                )
            }
            let offset = readUInt64BE(data, at: 18)
            let sha = Data(data[(s + 26)..<(s + 58)])
            return (id, status, offset, sha)
        }

        throw LANWireError.invalidPayloadLength(expected: 18, actual: data.count)
    }

    private static func appendInt16BE(_ value: Int16, to out: inout Data) {
        let u = UInt16(bitPattern: value)
        out.append(UInt8((u >> 8) & 0xFF))
        out.append(UInt8(u & 0xFF))
    }

    private static func appendUInt32BE(_ value: UInt32, to out: inout Data) {
        out.append(UInt8((value >> 24) & 0xFF))
        out.append(UInt8((value >> 16) & 0xFF))
        out.append(UInt8((value >> 8) & 0xFF))
        out.append(UInt8(value & 0xFF))
    }

    private static func appendUInt64BE(_ value: UInt64, to out: inout Data) {
        appendUInt32BE(UInt32((value >> 32) & 0xFFFF_FFFF), to: &out)
        appendUInt32BE(UInt32(value & 0xFFFF_FFFF), to: &out)
    }

    private static func readUInt16BE(_ data: Data, at offset: Int) -> UInt16 {
        let i = data.startIndex + offset
        return (UInt16(data[i]) << 8) | UInt16(data[i + 1])
    }

    private static func readInt16BE(_ data: Data, at offset: Int) -> Int16 {
        Int16(bitPattern: readUInt16BE(data, at: offset))
    }

    private static func readUInt32BE(_ data: Data, at offset: Int) -> UInt32 {
        let i = data.startIndex + offset
        return (UInt32(data[i]) << 24)
            | (UInt32(data[i + 1]) << 16)
            | (UInt32(data[i + 2]) << 8)
            | UInt32(data[i + 3])
    }

    private static func readUInt64BE(_ data: Data, at offset: Int) -> UInt64 {
        let hi = UInt64(readUInt32BE(data, at: offset))
        let lo = UInt64(readUInt32BE(data, at: offset + 4))
        return (hi << 32) | lo
    }
}

// MARK: - 4-Byte Big-Endian Length-Prefixed TCP Stream Framer

/// Incremental stream framer for `[Length: 4B BE u32][Record Body: Length bytes]`,
/// strictly rejecting `Length == 0` or `Length > 16 MiB`.
public struct LANRecordFramer: Sendable {
    public static let maxRecordLength: Int = LANWireProtocolConstants.maxRecordLength

    private var buffer: Data = Data()
    private var readOffset: Int = 0

    public init() {}

    /// Prepends the 4-byte big-endian length header to `body`.
    public static func frameRecord(_ body: Data) throws -> Data {
        guard !body.isEmpty, body.count <= maxRecordLength else {
            throw LANWireError.invalidRecordLength(UInt32(clamping: body.count))
        }
        let len = UInt32(body.count)
        var out = Data(capacity: 4 + body.count)
        out.append(UInt8((len >> 24) & 0xFF))
        out.append(UInt8((len >> 16) & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(UInt8(len & 0xFF))
        out.append(body)
        return out
    }

    /// Appends newly received TCP bytes into the internal stream buffer.
    public mutating func append(_ chunk: Data) {
        guard !chunk.isEmpty else { return }
        buffer.append(chunk)
    }

    /// Extracts the next complete record body if available, or returns `nil` if more bytes are needed.
    /// Throws `LANWireError.invalidRecordLength` if length is `0` or exceeds `16 MiB`.
    public mutating func nextRecord() throws -> Data? {
        let available = buffer.count - readOffset
        guard available >= 4 else { return nil }

        let base = buffer.startIndex + readOffset
        let len = (UInt32(buffer[base]) << 24)
            | (UInt32(buffer[base + 1]) << 16)
            | (UInt32(buffer[base + 2]) << 8)
            | UInt32(buffer[base + 3])

        guard len >= 1, Int(len) <= Self.maxRecordLength else {
            throw LANWireError.invalidRecordLength(len)
        }

        let totalNeeded = 4 + Int(len)
        guard available >= totalNeeded else { return nil }

        let bodyStart = base + 4
        let bodyEnd = bodyStart + Int(len)
        let body = Data(buffer[bodyStart..<bodyEnd])
        readOffset += totalNeeded
        compactIfNeeded()
        return body
    }

    /// Drains all complete record bodies currently buffered.
    public mutating func drainRecords() throws -> [Data] {
        var records: [Data] = []
        while let rec = try nextRecord() {
            records.append(rec)
        }
        return records
    }

    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
        readOffset = 0
    }

    private mutating func compactIfNeeded() {
        if readOffset == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readOffset = 0
        } else if readOffset >= 65_536 {
            buffer = Data(buffer[(buffer.startIndex + readOffset)..<buffer.endIndex])
            readOffset = 0
        }
    }
}
