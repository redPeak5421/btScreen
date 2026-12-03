import Foundation
import CryptoKit

// MARK: - Cryptographic Errors & Roles

public enum LANCryptoError: Error, Equatable, LocalizedError, Sendable {
    case invalidKeyLength(expected: Int, actual: Int)
    case invalidNonceLength(expected: Int, actual: Int)
    case lowOrderPublicKey
    case unsupportedProtocolVersion(UInt8)
    case handshakeRejected(LANHandshakeStatus)
    case invalidServerMAC
    case invalidClientMAC
    case handshakeNotReady
    case ciphertextTooShort
    case authenticationFailed
    case sequenceExhausted

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength(let expected, let actual):
            return "Invalid cryptographic key length: expected \(expected), got \(actual)"
        case .invalidNonceLength(let expected, let actual):
            return "Invalid nonce length: expected \(expected), got \(actual)"
        case .lowOrderPublicKey:
            return "X25519 produced an all-zero shared secret"
        case .unsupportedProtocolVersion(let v):
            return "Unsupported wire protocol version: \(v)"
        case .handshakeRejected(let status):
            return "Handshake rejected by peer (status: \(status.rawValue))"
        case .invalidServerMAC:
            return "Server MAC verification failed"
        case .invalidClientMAC:
            return "Client MAC verification failed"
        case .handshakeNotReady:
            return "Handshake state is not ready for verification"
        case .ciphertextTooShort:
            return "Encrypted record is shorter than 16-byte Poly1305 tag"
        case .authenticationFailed:
            return "ChaCha20-Poly1305 authentication failed"
        case .sequenceExhausted:
            return "Encrypted transport sequence number exhausted"
        }
    }
}

public enum LANCryptoRole: Sendable {
    case server // send = s2c_key, recv = c2s_key
    case client // send = c2s_key, recv = s2c_key
}

/// Complete derived key schedule & MAC transcript outputs from a 3-flight handshake.
public struct LANHandshakeKeySchedule: Equatable, Sendable {
    public let ecdhShared: Data  // 32 bytes
    public let authKey: Data     // 32 bytes
    public let c2sKey: Data      // 32 bytes
    public let s2cKey: Data      // 32 bytes
    public let ltk: Data         // 32 bytes
    public let serverMAC: Data   // 32 bytes
    public let clientMAC: Data   // 32 bytes
}

// MARK: - Protocol v1 Crypto Primitives (Zero-PKI, Pure CryptoKit <-> Pure Rust)

public enum LANCryptoPrimitives {
    private static let pairSalt = Data("btScreen-v1-pair-salt".utf8)
    private static let pairInfo = Data("btScreen-v1-pair-key".utf8)
    private static let authInfo = Data("btScreen-v1-auth".utf8)
    private static let c2sInfo  = Data("btScreen-v1-c2s".utf8)
    private static let s2cInfo  = Data("btScreen-v1-s2c".utf8)
    private static let ltkInfo  = Data("btScreen-v1-ltk".utf8)
    private static let srvMACPrefix = Data("btScreen-v1-srv".utf8)
    private static let cliMACPrefix = Data("btScreen-v1-cli".utf8)

    /// Generates `count` cryptographically secure random bytes.
    public static func randomBytes(count: Int) -> Data {
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8](repeating: 0, count: count)
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255, using: &rng)
        }
        return Data(bytes)
    }

    /// Generates a fresh 6-digit numeric pairing code (e.g. `"482913"`).
    public static func generatePairingCode() -> String {
        var rng = SystemRandomNumberGenerator()
        let number = UInt32.random(in: 0..<1_000_000, using: &rng)
        return String(format: "%06u", number)
    }

    /// Derives 32-byte `pair_secret` from a 6-digit pairing code per `protocol/wire_v1.md` §2.1:
    /// `HKDF-SHA256(ikm = UTF8(code), salt = b"btScreen-v1-pair-salt", info = b"btScreen-v1-pair-key", len = 32)`.
    public static func derivePairSecret(pairingCode: String) -> Data {
        let ikm = SymmetricKey(data: Data(pairingCode.utf8))
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: pairSalt,
            info: pairInfo,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Constant-time equality comparison for MACs and secrets.
    public static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }

    /// Computes lowercase hex SHA-256 digest of `data`.
    public static func sha256Hex(of data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Computes the full `protocol/wire_v1.md` §2.2 key schedule and mutual authentication MACs.
    public static func deriveHandshakeSchedule(
        localPrivateKey: Curve25519.KeyAgreement.PrivateKey,
        peerPublicKeyRaw: Data,
        pairSecret: Data,
        clientNonce: Data,
        serverNonce: Data,
        clientHelloBytes: Data,
        serverHelloPrefixBytes: Data
    ) throws -> LANHandshakeKeySchedule {
        guard peerPublicKeyRaw.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: peerPublicKeyRaw.count)
        }
        guard pairSecret.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: pairSecret.count)
        }
        guard clientNonce.count == 16 else {
            throw LANCryptoError.invalidNonceLength(expected: 16, actual: clientNonce.count)
        }
        guard serverNonce.count == 16 else {
            throw LANCryptoError.invalidNonceLength(expected: 16, actual: serverNonce.count)
        }

        let peerPub: Curve25519.KeyAgreement.PublicKey
        do {
            peerPub = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKeyRaw)
        } catch {
            throw LANCryptoError.lowOrderPublicKey
        }

        let sharedSecret: SharedSecret
        do {
            sharedSecret = try localPrivateKey.sharedSecretFromKeyAgreement(with: peerPub)
        } catch {
            throw LANCryptoError.lowOrderPublicKey
        }
        let ecdhShared = sharedSecret.withUnsafeBytes { Data($0) }
        guard ecdhShared.count == 32, !ecdhShared.allSatisfy({ $0 == 0 }) else {
            throw LANCryptoError.lowOrderPublicKey
        }

        var ikmData = Data(capacity: 64)
        ikmData.append(ecdhShared)
        ikmData.append(pairSecret)
        let ikm = SymmetricKey(data: ikmData)

        var salt = Data(capacity: 32)
        salt.append(clientNonce)
        salt.append(serverNonce)

        let authSymmetric = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: authInfo, outputByteCount: 32)
        let c2sSymmetric  = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: c2sInfo,  outputByteCount: 32)
        let s2cSymmetric  = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: s2cInfo,  outputByteCount: 32)
        let ltkSymmetric  = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: salt, info: ltkInfo,  outputByteCount: 32)

        let authKey = authSymmetric.withUnsafeBytes { Data($0) }
        let c2sKey  = c2sSymmetric.withUnsafeBytes { Data($0) }
        let s2cKey  = s2cSymmetric.withUnsafeBytes { Data($0) }
        let ltk     = ltkSymmetric.withUnsafeBytes { Data($0) }

        var transcript = Data(capacity: clientHelloBytes.count + serverHelloPrefixBytes.count)
        transcript.append(clientHelloBytes)
        transcript.append(serverHelloPrefixBytes)

        var srvInput = Data(capacity: srvMACPrefix.count + transcript.count)
        srvInput.append(srvMACPrefix)
        srvInput.append(transcript)
        let serverMAC = Data(HMAC<SHA256>.authenticationCode(for: srvInput, using: authSymmetric))

        var cliInput = Data(capacity: cliMACPrefix.count + transcript.count + serverMAC.count)
        cliInput.append(cliMACPrefix)
        cliInput.append(transcript)
        cliInput.append(serverMAC)
        let clientMAC = Data(HMAC<SHA256>.authenticationCode(for: cliInput, using: authSymmetric))

        return LANHandshakeKeySchedule(
            ecdhShared: ecdhShared,
            authKey: authKey,
            c2sKey: c2sKey,
            s2cKey: s2cKey,
            ltk: ltk,
            serverMAC: serverMAC,
            clientMAC: clientMAC
        )
    }
}

// MARK: - Server & Client 3-Flight Handshake State Machines

public struct LANServerHandshake: @unchecked Sendable {
    public let serverDeviceID: UUID
    private let ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey
    public let serverNonce: Data
    private var pendingSchedule: LANHandshakeKeySchedule?
    public private(set) var peerDeviceID: UUID?
    public private(set) var mode: LANHandshakeMode?

    /// Creates a server handshake state machine. Pass `ephemeralPrivateKeyRaw` (32B) and `serverNonce` (16B)
    /// for deterministic golden-vector tests; omit them for fresh CSPRNG material.
    public init(
        serverDeviceID: UUID,
        ephemeralPrivateKeyRaw: Data? = nil,
        serverNonce: Data? = nil
    ) throws {
        self.serverDeviceID = serverDeviceID
        if let rawPriv = ephemeralPrivateKeyRaw {
            guard rawPriv.count == 32 else {
                throw LANCryptoError.invalidKeyLength(expected: 32, actual: rawPriv.count)
            }
            self.ephemeralPrivateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPriv)
        } else {
            self.ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        }

        if let nonce = serverNonce {
            guard nonce.count == 16 else {
                throw LANCryptoError.invalidNonceLength(expected: 16, actual: nonce.count)
            }
            self.serverNonce = nonce
        } else {
            self.serverNonce = LANCryptoPrimitives.randomBytes(count: 16)
        }
    }

    public var serverPublicKeyRaw: Data {
        ephemeralPrivateKey.publicKey.rawRepresentation
    }

    public static func makeErrorServerHello(serverDeviceID: UUID, status: LANHandshakeStatus) -> LANServerHello {
        LANServerHello(
            protocolVersion: LANWireProtocolConstants.protocolVersion,
            status: status,
            serverEphemeralPub: Data(repeating: 0, count: 32),
            serverNonce: Data(repeating: 0, count: 16),
            serverDeviceID: serverDeviceID,
            serverMAC: Data(repeating: 0, count: 32)
        )
    }

    /// Processes Flight 1 (`ClientHello`) and produces Flight 2 (`ServerHello`) with computed `server_mac`.
    public mutating func acceptClientHello(
        _ clientHello: LANClientHello,
        pairSecret: Data
    ) throws -> (serverHello: LANServerHello, schedule: LANHandshakeKeySchedule) {
        guard clientHello.protocolVersion == LANWireProtocolConstants.protocolVersion else {
            throw LANCryptoError.unsupportedProtocolVersion(clientHello.protocolVersion)
        }

        let clientHelloBytes = try clientHello.encode()
        var serverHello = LANServerHello(
            protocolVersion: LANWireProtocolConstants.protocolVersion,
            status: .ok,
            serverEphemeralPub: ephemeralPrivateKey.publicKey.rawRepresentation,
            serverNonce: serverNonce,
            serverDeviceID: serverDeviceID,
            serverMAC: Data(repeating: 0, count: 32)
        )
        let serverPrefix = try serverHello.prefixBytes()

        let schedule = try LANCryptoPrimitives.deriveHandshakeSchedule(
            localPrivateKey: ephemeralPrivateKey,
            peerPublicKeyRaw: clientHello.clientEphemeralPub,
            pairSecret: pairSecret,
            clientNonce: clientHello.clientNonce,
            serverNonce: serverNonce,
            clientHelloBytes: clientHelloBytes,
            serverHelloPrefixBytes: serverPrefix
        )
        serverHello.serverMAC = schedule.serverMAC

        self.pendingSchedule = schedule
        self.peerDeviceID = clientHello.clientDeviceID
        self.mode = clientHello.mode
        return (serverHello: serverHello, schedule: schedule)
    }

    /// Verifies Flight 3 (`ClientAuth`) in constant time and yields the server-side `LANCryptoSession`.
    public func verifyClientAuth(_ clientAuth: LANClientAuth) throws -> LANCryptoSession {
        guard let schedule = pendingSchedule else {
            throw LANCryptoError.handshakeNotReady
        }
        guard LANCryptoPrimitives.constantTimeEqual(schedule.clientMAC, clientAuth.clientMAC) else {
            throw LANCryptoError.invalidClientMAC
        }
        return try LANCryptoSession(
            role: .server,
            c2sKey: schedule.c2sKey,
            s2cKey: schedule.s2cKey,
            longTermKey: schedule.ltk
        )
    }
}

public struct LANClientHandshake: @unchecked Sendable {
    public let clientDeviceID: UUID
    public let mode: LANHandshakeMode
    private let ephemeralPrivateKey: Curve25519.KeyAgreement.PrivateKey
    public let clientNonce: Data
    public let clientHello: LANClientHello

    /// Creates a client handshake state machine. Pass `ephemeralPrivateKeyRaw` (32B) and `clientNonce` (16B)
    /// for deterministic golden-vector tests; omit them for fresh CSPRNG material.
    public init(
        clientDeviceID: UUID,
        mode: LANHandshakeMode,
        ephemeralPrivateKeyRaw: Data? = nil,
        clientNonce: Data? = nil
    ) throws {
        self.clientDeviceID = clientDeviceID
        self.mode = mode
        if let rawPriv = ephemeralPrivateKeyRaw {
            guard rawPriv.count == 32 else {
                throw LANCryptoError.invalidKeyLength(expected: 32, actual: rawPriv.count)
            }
            self.ephemeralPrivateKey = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: rawPriv)
        } else {
            self.ephemeralPrivateKey = Curve25519.KeyAgreement.PrivateKey()
        }

        let resolvedNonce: Data
        if let nonce = clientNonce {
            guard nonce.count == 16 else {
                throw LANCryptoError.invalidNonceLength(expected: 16, actual: nonce.count)
            }
            resolvedNonce = nonce
        } else {
            resolvedNonce = LANCryptoPrimitives.randomBytes(count: 16)
        }
        self.clientNonce = resolvedNonce
        self.clientHello = LANClientHello(
            protocolVersion: LANWireProtocolConstants.protocolVersion,
            mode: mode,
            clientEphemeralPub: self.ephemeralPrivateKey.publicKey.rawRepresentation,
            clientNonce: resolvedNonce,
            clientDeviceID: clientDeviceID
        )
    }

    public var clientPublicKeyRaw: Data {
        ephemeralPrivateKey.publicKey.rawRepresentation
    }

    /// Verifies Flight 2 (`ServerHello`) in constant time and produces Flight 3 (`ClientAuth`) + client `LANCryptoSession`.
    public func processServerHello(
        _ serverHello: LANServerHello,
        pairSecret: Data
    ) throws -> (clientAuth: LANClientAuth, session: LANCryptoSession, schedule: LANHandshakeKeySchedule) {
        guard serverHello.protocolVersion == LANWireProtocolConstants.protocolVersion else {
            throw LANCryptoError.unsupportedProtocolVersion(serverHello.protocolVersion)
        }
        guard serverHello.status == .ok else {
            throw LANCryptoError.handshakeRejected(serverHello.status)
        }

        let clientHelloBytes = try clientHello.encode()
        let serverPrefix = try serverHello.prefixBytes()

        let schedule = try LANCryptoPrimitives.deriveHandshakeSchedule(
            localPrivateKey: ephemeralPrivateKey,
            peerPublicKeyRaw: serverHello.serverEphemeralPub,
            pairSecret: pairSecret,
            clientNonce: clientNonce,
            serverNonce: serverHello.serverNonce,
            clientHelloBytes: clientHelloBytes,
            serverHelloPrefixBytes: serverPrefix
        )

        guard LANCryptoPrimitives.constantTimeEqual(schedule.serverMAC, serverHello.serverMAC) else {
            throw LANCryptoError.invalidServerMAC
        }

        let clientAuth = LANClientAuth(clientMAC: schedule.clientMAC)
        let session = try LANCryptoSession(
            role: .client,
            c2sKey: schedule.c2sKey,
            s2cKey: schedule.s2cKey,
            longTermKey: schedule.ltk
        )
        return (clientAuth: clientAuth, session: session, schedule: schedule)
    }
}

// MARK: - Encrypted ChaCha20-Poly1305 Transport Session

/// Full-duplex ChaCha20-Poly1305 session with directional `u64` sequence nonces (`protocol/wire_v1.md` §2.3).
public final class LANCryptoSession: @unchecked Sendable {
    public let role: LANCryptoRole
    public let longTermKey: Data
    public let c2sKeyData: Data
    public let s2cKeyData: Data

    private let sendKey: SymmetricKey
    private let recvKey: SymmetricKey
    private let sendLock = NSLock()
    private let recvLock = NSLock()
    private var _sendSeq: UInt64 = 0
    private var _recvSeq: UInt64 = 0

    public var sendSequence: UInt64 {
        sendLock.lock()
        defer { sendLock.unlock() }
        return _sendSeq
    }

    public var recvSequence: UInt64 {
        recvLock.lock()
        defer { recvLock.unlock() }
        return _recvSeq
    }

    public init(
        role: LANCryptoRole,
        c2sKey: Data,
        s2cKey: Data,
        longTermKey: Data
    ) throws {
        guard c2sKey.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: c2sKey.count)
        }
        guard s2cKey.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: s2cKey.count)
        }
        guard longTermKey.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: longTermKey.count)
        }
        self.role = role
        self.c2sKeyData = c2sKey
        self.s2cKeyData = s2cKey
        self.longTermKey = longTermKey
        switch role {
        case .server:
            self.sendKey = SymmetricKey(data: s2cKey)
            self.recvKey = SymmetricKey(data: c2sKey)
        case .client:
            self.sendKey = SymmetricKey(data: c2sKey)
            self.recvKey = SymmetricKey(data: s2cKey)
        }
    }

    /// Encrypts plaintext into `ciphertext || tag(16B)` using `[0,0,0,0 || seq_be]` nonce and `seq_be` AAD.
    public func encrypt(_ plaintext: Data) throws -> Data {
        sendLock.lock()
        defer { sendLock.unlock() }

        guard _sendSeq < UInt64.max else {
            throw LANCryptoError.sequenceExhausted
        }
        let seq = _sendSeq
        let (nonce, aad) = try Self.makeNonceAndAAD(seq: seq)
        let sealed = try ChaChaPoly.seal(plaintext, using: sendKey, nonce: nonce, authenticating: aad)
        _sendSeq += 1

        var out = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    /// Decrypts a `ciphertext || tag(16B)` record body using `[0,0,0,0 || seq_be]` nonce and `seq_be` AAD.
    public func decrypt(_ recordBody: Data) throws -> Data {
        recvLock.lock()
        defer { recvLock.unlock() }

        guard _recvSeq < UInt64.max else {
            throw LANCryptoError.sequenceExhausted
        }
        guard recordBody.count >= 16 else {
            throw LANCryptoError.ciphertextTooShort
        }

        let seq = _recvSeq
        let (nonce, aad) = try Self.makeNonceAndAAD(seq: seq)
        let splitIdx = recordBody.index(recordBody.endIndex, offsetBy: -16)
        let ciphertext = recordBody[recordBody.startIndex..<splitIdx]
        let tag = recordBody[splitIdx..<recordBody.endIndex]

        let plaintext: Data
        do {
            let box = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
            plaintext = try ChaChaPoly.open(box, using: recvKey, authenticating: aad)
        } catch {
            throw LANCryptoError.authenticationFailed
        }
        _recvSeq += 1
        return plaintext
    }

    /// Encodes `frame`, encrypts it, and wraps it in a 4-byte big-endian length-prefixed TCP record.
    public func sealFramed(_ frame: LANWireFrame) throws -> Data {
        let plaintext = try frame.encode()
        let ciphertext = try encrypt(plaintext)
        return try LANRecordFramer.frameRecord(ciphertext)
    }

    /// Decrypts an incoming record body (without 4-byte length prefix) and decodes `LANWireFrame`.
    public func openFrame(_ recordBody: Data) throws -> LANWireFrame {
        let plaintext = try decrypt(recordBody)
        return try LANWireFrame.decode(plaintext)
    }

    private static func makeNonceAndAAD(seq: UInt64) throws -> (ChaChaPoly.Nonce, Data) {
        var be = seq.bigEndian
        let aad = withUnsafeBytes(of: &be) { Data($0) } // 8 bytes
        var nonceBytes = Data(capacity: 12)
        nonceBytes.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
        nonceBytes.append(aad)
        let nonce = try ChaChaPoly.Nonce(data: nonceBytes)
        return (nonce, aad)
    }
}
