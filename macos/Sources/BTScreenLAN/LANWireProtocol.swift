import Foundation
import BTScreenCore

// MARK: - Wire Protocol v1 Constants & Errors

public enum LANWireProtocolConstants {
    public static let protocolVersion: UInt8 = 0x01
    public static let defaultPort: UInt16 = 58221
    public static let bonjourServiceType: String = "_btscreen._tcp"
    public static let maxRecordLength: Int = 16_777_216 // 16 MiB
    public static let chunkFlagFinal: UInt8 = 0x01

    // Handshake frame types (0x01..0x03)
    public static let frameClientHello: UInt8 = 0x01
    public static let frameServerHello: UInt8 = 0x02
    public static let frameClientAuth: UInt8 = 0x03

    // Control & topology frame types (0x10..0x15)
    public static let frameDeviceInfo: UInt8 = 0x10
    public static let frameHeartbeatPing: UInt8 = 0x11
    public static let frameHeartbeatPong: UInt8 = 0x12
    public static let frameEnterEdge: UInt8 = 0x13
    public static let frameReturnEdge: UInt8 = 0x14
    public static let frameReleaseAll: UInt8 = 0x15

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

// MARK: - JSON Payloads (0x10, 0x30, 0x31, 0x34)

public struct LANDeviceInfoPayload: Codable, Equatable, Sendable {
    public var deviceID: String
    public var name: String
    public var os: String
    public var protocolVersion: UInt8
    public var displays: [RemoteDisplayDescriptor]

    public enum CodingKeys: String, CodingKey {
        case deviceID = "device_id"
        case name
        case os
        case protocolVersion = "protocol_version"
        case displays
    }

    public init(
        deviceID: String,
        name: String,
        os: String,
        protocolVersion: UInt8 = LANWireProtocolConstants.protocolVersion,
        displays: [RemoteDisplayDescriptor] = []
    ) {
        self.deviceID = deviceID
        self.name = name
        self.os = os
        self.protocolVersion = protocolVersion
        self.displays = displays
    }
}

public struct LANClipboardTicketPayload: Codable, Equatable, Sendable {
    public var ticketID: String
    public var mimeTypes: [String]
    public var byteLength: UInt64
    public var inlineUTF8: String?

    public enum CodingKeys: String, CodingKey {
        case ticketID = "ticket_id"
        case mimeTypes = "mime_types"
        case byteLength = "byte_length"
        case inlineUTF8 = "inline_utf8"
    }

    public init(
        ticketID: String,
        mimeTypes: [String],
        byteLength: UInt64,
        inlineUTF8: String? = nil
    ) {
        self.ticketID = ticketID
        self.mimeTypes = mimeTypes
        self.byteLength = byteLength
        self.inlineUTF8 = inlineUTF8
    }
}

public struct LANClipboardPullRequestPayload: Codable, Equatable, Sendable {
    public var ticketID: String
    public var preferredMime: String

    public enum CodingKeys: String, CodingKey {
        case ticketID = "ticket_id"
        case preferredMime = "preferred_mime"
    }

    public init(ticketID: String, preferredMime: String) {
        self.ticketID = ticketID
        self.preferredMime = preferredMime
    }
}

public struct LANFileOfferPayload: Codable, Equatable, Sendable {
    public var transferID: String
    public var filename: String
    public var totalBytes: UInt64
    public var sha256Hex: String

    public enum CodingKeys: String, CodingKey {
        case transferID = "transfer_id"
        case filename
        case totalBytes = "total_bytes"
        case sha256Hex = "sha256_hex"
    }

    public init(
        transferID: String,
        filename: String,
        totalBytes: UInt64,
        sha256Hex: String
    ) {
        self.transferID = transferID
        self.filename = filename
        self.totalBytes = totalBytes
        self.sha256Hex = sha256Hex
    }
}

// MARK: - Complete Plaintext Wire Frame Union

public enum LANWireFrame: Equatable, Sendable {
    // 0x01..0x03 Handshake
    case clientHello(LANClientHello)
    case serverHello(LANServerHello)
    case clientAuth(LANClientAuth)

    // 0x10..0x15 Control & Topology
    case deviceInfo(LANDeviceInfoPayload)
    case heartbeatPing(timestampMS: UInt64)
    case heartbeatPong(timestampMS: UInt64)
    case enterEdge(edge: ScreenEdge, normalizedRatio: Float, displayIndex: UInt8)
    case returnEdge(edge: ScreenEdge, normalizedRatio: Float, displayIndex: UInt8)
    case releaseAll

    // 0x20..0x23 High-Frequency HID Data Plane
    case keyboard(KeyboardReport)
    case pointer(PointerReport)
    case pointerHighRes(buttons: UInt8, dx: Int16, dy: Int16, wheelV: Int16, wheelH: Int16, flags: UInt8)
    case consumer(ConsumerReport)

    // 0x30..0x36 Clipboard & File Transfer
    case clipboardTicket(LANClipboardTicketPayload)
    case clipboardPullRequest(LANClipboardPullRequestPayload)
    case clipboardChunk(ticketID: UUID, seq: UInt32, isFinal: Bool, data: Data)
    case clipboardAck(ticketID: UUID, status: UInt8)
    case fileOffer(LANFileOfferPayload)
    case fileChunk(transferID: UUID, seq: UInt32, isFinal: Bool, data: Data)
    case fileAck(transferID: UUID, status: UInt8)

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
        case .clipboardChunk(let ticketID, let seq, let isFinal, let payload):
            return Self.encodeChunkFrame(
                type: LANWireProtocolConstants.frameClipboardChunk,
                id: ticketID,
                seq: seq,
                isFinal: isFinal,
                data: payload
            )
        case .clipboardAck(let ticketID, let status):
            return Self.encodeAckFrame(type: LANWireProtocolConstants.frameClipboardAck, id: ticketID, status: status)
        case .fileOffer(let payload):
            return try Self.encodeJSONFrame(type: LANWireProtocolConstants.frameFileOffer, payload)
        case .fileChunk(let transferID, let seq, let isFinal, let payload):
            return Self.encodeChunkFrame(
                type: LANWireProtocolConstants.frameFileChunk,
                id: transferID,
                seq: seq,
                isFinal: isFinal,
                data: payload
            )
        case .fileAck(let transferID, let status):
            return Self.encodeAckFrame(type: LANWireProtocolConstants.frameFileAck, id: transferID, status: status)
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
            let (id, seq, isFinal, body) = try decodeChunkPayload(data)
            return .clipboardChunk(ticketID: id, seq: seq, isFinal: isFinal, data: body)
        case LANWireProtocolConstants.frameClipboardAck:
            let (id, status) = try decodeAckPayload(data)
            return .clipboardAck(ticketID: id, status: status)

        case LANWireProtocolConstants.frameFileOffer:
            return .fileOffer(try decodeJSON(LANFileOfferPayload.self, from: payload))
        case LANWireProtocolConstants.frameFileChunk:
            let (id, seq, isFinal, body) = try decodeChunkPayload(data)
            return .fileChunk(transferID: id, seq: seq, isFinal: isFinal, data: body)
        case LANWireProtocolConstants.frameFileAck:
            let (id, status) = try decodeAckPayload(data)
            return .fileAck(transferID: id, status: status)

        default:
            throw LANWireError.unknownFrameType(first)
        }
    }

    // MARK: - Private Binary Codec Helpers

    private static func encodeJSONFrame<T: Encodable>(type: UInt8, _ value: T) throws -> Data {
        do {
            let json = try JSONEncoder().encode(value)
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

    private static func encodeChunkFrame(type: UInt8, id: UUID, seq: UInt32, isFinal: Bool, data: Data) -> Data {
        var out = Data(capacity: 22 + data.count)
        out.append(type)
        out.append(id.rawBytes16)
        appendUInt32BE(seq, to: &out)
        out.append(isFinal ? LANWireProtocolConstants.chunkFlagFinal : 0x00)
        out.append(data)
        return out
    }

    private static func decodeChunkPayload(_ data: Data) throws -> (UUID, UInt32, Bool, Data) {
        guard data.count >= 22 else {
            throw LANWireError.invalidPayloadLength(expected: 22, actual: data.count)
        }
        let s = data.startIndex
        guard let id = UUID(rawBytes16: Data(data[(s + 1)..<(s + 17)])) else {
            throw LANWireError.invalidPayload("invalid chunk UUID bytes")
        }
        let seq = readUInt32BE(data, at: 17)
        let isFinal = (data[s + 21] & LANWireProtocolConstants.chunkFlagFinal) != 0
        let body = Data(data[(s + 22)..<data.endIndex])
        return (id, seq, isFinal, body)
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
