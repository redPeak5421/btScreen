import Foundation
import CoreGraphics
import CryptoKit
import Darwin
import ImageIO
import Network
import UniformTypeIdentifiers
import os
import BTScreenCore
import BTScreenTransfer

// MARK: - Tier 2 Happy Eyeballs Direct Candidate Race Outcome

/// Result of a staggered Tier 2 Happy Eyeballs direct-connect race (`400ms` budget, `50ms` stagger).
public struct DirectCandidateRaceResult: Equatable, Sendable {
    public let winnerCandidate: LANDirectCandidate
    public let peerID: String
    public let bearerKind: TransferBearerKind
    public let elapsedMilliseconds: Double

    public init(
        winnerCandidate: LANDirectCandidate,
        peerID: String,
        bearerKind: TransferBearerKind,
        elapsedMilliseconds: Double
    ) {
        self.winnerCandidate = winnerCandidate
        self.peerID = peerID
        self.bearerKind = bearerKind
        self.elapsedMilliseconds = elapsedMilliseconds
    }
}

// MARK: - LAN Windows Transport (Network.framework + CryptoKit + Wire v1.1 Multi-Path)

/// Encrypted, zero-PKI multi-path companion transport for Windows `btScreen-WinAgent` peers.
///
/// Implements `protocol/wire_v1.md` (v1.0 & v1.1):
/// - `NWListener` advertising Bonjour `_btscreen._tcp` on TCP (`TCP_NODELAY = true`, keepalive enabled).
/// - 3-flight X25519 + HKDF-SHA256 + HMAC-SHA256 handshake with 6-digit pairing code (max 5 failed attempts
///   before automatic code rotation), 30s single-use `oob_bootstrap_token`, and persistent 32-byte LTK storage.
/// - Tier 1 BLE Bulk encrypted channel support (`attachBLEBulkPeer` / `ingestBLEBulkRecord`) with automatic
///   clipboard image compression for BLE and per-channel ChaCha20-Poly1305 sessions.
/// - Tier 2 Out-of-Band `0x16 EndpointCandidates` + staggered Happy Eyeballs (`400ms` budget, `50ms` stagger)
///   with IPv6 Link-Local `fe80::...%<scope>` support.
/// - Tier 3 `0x17 ChannelUpgrade` strict Single-Radio Zero-Drop Guard (`rejected_single_radio_drop`).
/// - Wire v1.1 resumable `.btscreen-part-<uuid>` + LZ4/LZFSE chunked file transfer with immediate `.part`
///   deletion on checksum mismatch or cancel (V-06).
/// - Privacy: never logs keystrokes, clipboard text, PSKs, LTKs, or image/file contents.
public final class LANWindowsTransport: HIDTransport, @unchecked Sendable {

    // MARK: - Internal Peer Session Types

    private enum UnderlyingLink {
        case tcp(NWConnection)
        case bleBulk(sendRecord: @Sendable (_ sealedRecord: Data, _ channelID: UInt8) -> Bool, isL2CAP: Bool)
    }

    private enum HandshakePhase {
        case awaitingClientHello
        case awaitingClientAuth(LANServerHandshake)
        case awaitingServerHello(LANClientHandshake, pairSecret: Data, host: String, port: UInt16)
        case established(LANCryptoSession)
        case bleBulkEstablished
    }

    private struct InboundClipboardBuffer {
        let mimeType: String
        let expectedBytes: UInt64
        var data: Data
    }

    private struct InboundFileTransfer {
        let offer: LANFileOfferPayload
        let partURL: URL
        let finalFilename: String
        let handle: FileHandle
        var hasher: SHA256
        var receivedBytes: UInt64
    }

    private struct OutboundFileTransfer {
        let transferID: UUID
        let fileURL: URL
        let filename: String
        let fileSize: UInt64
        let sha256Hex: String
        let peerID: String
        let chunkSize: Int
        let useLZ4: Bool
        let maxBytesToSend: UInt64?
        var hasStartedStreaming: Bool
        var isFinished: Bool
        var fallbackTimer: DispatchSourceTimer?
    }

    private struct OOBBootstrapEntry {
        let id: UUID
        let token: Data
        let pairSecret: Data
        let peerIDNormalized: String?
        let expiresAt: Date
    }

    private final class PeerConnection {
        let linkID = UUID()
        let link: UnderlyingLink
        var framer = LANRecordFramer()
        var phase: HandshakePhase
        var peerUUID: UUID?
        var peerIDOverride: String?
        var deviceName: String
        var targetOS: TargetOperatingSystem = .windows
        var remoteDisplays: [RemoteDisplayDescriptor] = []
        var protocolMinor: UInt8 = 0
        var capabilities: Set<String> = []
        var bearerKind: TransferBearerKind
        let connectedAt = Date()
        var lastActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
        var inboundClipboards: [UUID: InboundClipboardBuffer] = [:]
        var inboundFiles: [UUID: InboundFileTransfer] = [:]
        var remoteCandidatesPayload: LANEndpointCandidatesPayload?
        var remoteCandidatesExpiresAt: Date?

        // BLE Bulk per-channel AEAD sessions keyed by §5.3 channelID (`0x00`/`0x01`/`0x02`).
        var bleBulkLTK: Data?
        var bleBulkRole: LANCryptoRole?
        var bleChannelSessions: [UInt8: LANCryptoSession] = [:]

        // Optional hooks used exclusively during Happy Eyeballs direct candidate racing.
        var onRaceEstablished: ((PeerConnection) -> Void)?
        var onRaceFailed: ((PeerConnection) -> Void)?

        init(
            connection: NWConnection,
            phase: HandshakePhase,
            defaultName: String = "Windows PC",
            bearerKind: TransferBearerKind = .lanDirectUnicast
        ) {
            self.link = .tcp(connection)
            self.phase = phase
            self.deviceName = defaultName
            self.bearerKind = bearerKind
        }

        init(
            blePeerID: String,
            ltk: Data,
            role: LANCryptoRole,
            sessions: [UInt8: LANCryptoSession],
            defaultName: String,
            capabilities: Set<String>,
            isL2CAP: Bool,
            sendRecord: @escaping @Sendable (_ sealedRecord: Data, _ channelID: UInt8) -> Bool
        ) {
            self.link = .bleBulk(sendRecord: sendRecord, isL2CAP: isL2CAP)
            self.phase = .bleBulkEstablished
            self.peerUUID = UUID(uuidString: blePeerID)
            self.peerIDOverride = blePeerID
            self.deviceName = defaultName
            self.protocolMinor = LANWireProtocolConstants.protocolMinorVersion
            self.capabilities = capabilities
            self.bearerKind = isL2CAP ? .bleL2CAP : .bleBulkGATT
            self.bleBulkLTK = ltk
            self.bleBulkRole = role
            self.bleChannelSessions = sessions
        }

        var tcpConnection: NWConnection? {
            if case .tcp(let conn) = link { return conn }
            return nil
        }

        var isBLEBulk: Bool {
            if case .bleBulk = link { return true }
            return false
        }

        var peerIDString: String? {
            peerIDOverride ?? peerUUID?.uuidString
        }

        var session: LANCryptoSession? {
            if case .established(let s) = phase { return s }
            return nil
        }

        /// Closes open file handles while keeping `.btscreen-part-<uuid>` files on disk so a reconnect
        /// can negotiate Wire v1.1 `FileAck(status=0x03)` mid-transfer resume (V-05).
        func closeOpenFileHandlesPreservingPartFiles() {
            for (_, transfer) in inboundFiles {
                try? transfer.handle.close()
            }
            inboundFiles.removeAll()
            inboundClipboards.removeAll()
        }

        /// Closes open file handles AND deletes `.btscreen-part-<uuid>` files immediately (V-06).
        func abortAndDeleteOpenTransfers() {
            for (_, transfer) in inboundFiles {
                try? transfer.handle.close()
                try? FileManager.default.removeItem(at: transfer.partURL)
            }
            inboundFiles.removeAll()
            inboundClipboards.removeAll()
        }
    }

    private struct OutboundClipboardEntry {
        let ticketID: UUID
        let mimeType: String
        let data: Data
        let createdAt: Date
    }

    // MARK: - Constants

    private static let localDeviceIDDefaultsKey = "com.btscreen.lan.localDeviceID.v1"
    private static let pairedLTKsDefaultsKey = "com.btscreen.lan.pairedLTKs.v1"
    private static let maxPairingFailuresBeforeRotation = 5
    private static let inlineUTF8Threshold = 65_536                 // 64 KiB
    private static let tcpStreamChunkSize = 64 * 1024               // 64 KiB
    private static let bleStreamChunkSize = 16 * 1024               // 16 KiB (keeps BLE HID P0 responsive)
    private static let maxClipboardBytes: UInt64 = 32 * 1024 * 1024 // 32 MiB
    private static let maxFileBytes: UInt64 = 512 * 1024 * 1024     // 512 MiB
    private static let heartbeatIntervalSeconds: TimeInterval = 5.0
    private static let peerIdleTimeoutSeconds: TimeInterval = 25.0
    private static let oobBootstrapSalt = Data("btScreen-v1.1-oob-salt".utf8)
    private static let oobBootstrapInfo = Data("btScreen-v1.1-oob-pair-key".utf8)
    private static let bleBulkSalt = Data("btScreen-v1.1-ble-bulk-salt".utf8)

    // MARK: - HIDTransport Properties & Callbacks

    public var state: TransportConnectionState {
        withLock { _state }
    }
    public var onStateChanged: ((TransportConnectionState) -> Void)?
    public var onDiagnosticLog: ((String) -> Void)?
    public var onPacketSent: ((HIDReportID) -> Void)?

    /// Fires whenever connected Windows LAN peers or their display metadata change.
    public var onConnectedPeersChanged: (([ConnectedHIDPeer]) -> Void)?

    /// Fires when a Windows LAN peer reports its cursor pushed back across the shared screen edge.
    public var onRemoteReturnEdge: ((_ deviceID: String, _ edge: ScreenEdge, _ normalizedRatio: Double) -> Void)?

    /// Fires when a Windows LAN peer sends remote HID input or an `EnterEdge` transition toward macOS.
    public var onRemoteInputEvent: ((_ deviceID: String, _ frame: LANWireFrame) -> Void)?

    /// Fires when clipboard text or PNG image data is received from a Windows peer (TCP or BLE Bulk).
    public var onRemoteClipboardReceived: ((_ deviceID: String, _ text: String?, _ pngData: Data?) -> Void)?

    /// Fires when a SHA-256 verified file transfer from a Windows peer completes and is saved to disk.
    public var onRemoteFileReceived: ((_ deviceID: String, _ savedURL: URL) -> Void)?

    /// Fires when an outbound file transfer receives a `0x36 FileAck` (`status=0/1/2/3`).
    public var onOutboundFileAckReceived: ((_ deviceID: String, _ transferID: UUID, _ status: UInt8, _ confirmedOffset: UInt64?) -> Void)?

    /// Fires when a peer delivers `0x16 EndpointCandidates` over BLE Bulk or TCP.
    public var onRemoteEndpointCandidatesReceived: ((_ deviceID: String, _ payload: LANEndpointCandidatesPayload) -> Void)?

    /// Fires when a peer delivers `0x17 ChannelUpgrade` (`req`/`ack`/`ready`/`teardown`).
    public var onChannelUpgradeEvent: ((_ deviceID: String, _ frame: LANChannelUpgradeFrame) -> Void)?

    /// Fires when a peer's `0x10 DeviceInfo` payload is received.
    public var onPeerDeviceInfoReceived: ((_ deviceID: String, _ info: LANDeviceInfoPayload) -> Void)?

    /// Fires whenever the active transfer bearer for `deviceID` changes (e.g. BLE Bulk -> Thunderbolt/LAN).
    public var onPeerBearerChanged: ((_ deviceID: String, _ bearer: TransferBearerKind) -> Void)?

    /// Injectable Wi-Fi STA status inspector used by the Tier 3 Single-Radio Zero-Drop Guard (default: live `CoreWLAN`).
    public var wifiSTAStatusProvider: @Sendable () -> WiFiSTAStatus {
        get { withLock { _wifiSTAStatusProvider } }
        set { withLock { _wifiSTAStatusProvider = newValue } }
    }

    /// Optional download directory override (primarily for isolated integration tests; defaults to `~/Downloads/btScreen`).
    public var downloadDirectoryOverride: URL? {
        get { withLock { _downloadDirectoryOverride } }
        set { withLock { _downloadDirectoryOverride = newValue } }
    }

    /// Stable local host UUID used in Wire handshakes and `DeviceInfo`.
    public var localDeviceUUID: UUID {
        localDeviceID
    }

    /// Currently active 6-digit pairing code displayed in the macOS UI.
    public var currentPairingCode: String {
        withLock { _currentPairingCode }
    }

    /// Actual TCP listening port once `NWListener` is bound (or configured target port before bind).
    public var listeningPort: UInt16 {
        withLock { _listeningPort }
    }

    /// Snapshot of currently authenticated TCP LAN peers.
    public var connectedPeers: [ConnectedHIDPeer] {
        withLock { _connectedPeers }
    }

    public var isListening: Bool {
        withLock { _isListening }
    }

    // MARK: - Private State

    private let queue = DispatchQueue(label: "com.btscreen.lan.transport", qos: .userInteractive)
    private let stateLock = NSLock()
    private let logger = Logger(subsystem: "com.btscreen.app", category: "lan-windows")
    private let userDefaults: UserDefaults
    private let localDeviceID: UUID

    private var _state: TransportConnectionState = .idle
    private var _deviceName: String
    private var _configuredPort: UInt16
    private var _listeningPort: UInt16
    private var _isListening: Bool = false
    private var _currentPairingCode: String
    private var _connectedPeers: [ConnectedHIDPeer] = []
    private var _wifiSTAStatusProvider: @Sendable () -> WiFiSTAStatus = { WiFiChannelInspector.currentSTAStatus() }
    private var _downloadDirectoryOverride: URL?

    // Queue-confined state
    private var listener: NWListener?
    private var heartbeatTimer: DispatchSourceTimer?
    private var connectionsByLinkID: [UUID: PeerConnection] = [:]
    private var establishedByPeerID: [String: PeerConnection] = [:]     // TCP LAN peers
    private var bleBulkPeersByID: [String: PeerConnection] = [:]        // Uppercased peerID -> BLE Bulk peer
    private var connectedOrder: [String] = []                           // TCP peer order
    private var targetSelection: HIDTargetSelection = .default
    private var failedPairingAttempts: Int = 0
    private var knownLTKs: [String: Data] = [:]                         // UUID string (uppercased) -> 32B LTK
    private var activeOOBBootstrapTokens: [OOBBootstrapEntry] = []      // 30s single-use OOB bootstrap tokens
    private var localDisplays: [RemoteDisplayDescriptor] = []
    private var outboundClipboards: [UUID: OutboundClipboardEntry] = [:]
    private var outboundFiles: [UUID: OutboundFileTransfer] = [:]
    private var endpointCandidatesGeneration: UInt64 = 0

    // MARK: - Init

    public init(
        deviceName: String = Host.current().localizedName ?? "btScreen",
        port: UInt16 = LANWireProtocolConstants.defaultPort,
        userDefaults: UserDefaults = .standard,
        downloadDirectoryOverride: URL? = nil
    ) {
        self.userDefaults = userDefaults
        self._deviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "btScreen"
            : deviceName
        self._configuredPort = port
        self._listeningPort = port
        self._currentPairingCode = LANCryptoPrimitives.generatePairingCode()
        self._downloadDirectoryOverride = downloadDirectoryOverride
        self.localDeviceID = Self.loadOrCreateLocalDeviceID(in: userDefaults)
        self.knownLTKs = Self.loadStoredLTKs(in: userDefaults)
    }

    deinit {
        heartbeatTimer?.cancel()
        listener?.cancel()
        for outbound in outboundFiles.values {
            outbound.fallbackTimer?.cancel()
        }
        for peer in connectionsByLinkID.values {
            peer.closeOpenFileHandlesPreservingPartFiles()
            peer.tcpConnection?.cancel()
        }
        for peer in bleBulkPeersByID.values {
            peer.closeOpenFileHandlesPreservingPartFiles()
        }
    }

    // MARK: - Pairing, LTK & OOB Bootstrap Token Controls

    /// Rotates the 6-digit pairing code and resets the failed-attempt rate-limit counter.
    @discardableResult
    public func regeneratePairingCode() -> String {
        let nextCode = LANCryptoPrimitives.generatePairingCode()
        withLock {
            _currentPairingCode = nextCode
        }
        queue.async { [weak self] in
            self?.failedPairingAttempts = 0
        }
        return nextCode
    }

    /// Updates local macOS display descriptors reported to Windows peers during `DeviceInfo` exchange.
    public func updateLocalDisplays(_ displays: [RemoteDisplayDescriptor]) {
        queue.async { [weak self] in
            self?.localDisplays = displays
        }
    }

    /// Returns a stored 32-byte LTK for `deviceID` if present.
    public func knownLTK(for deviceID: String) -> Data? {
        queue.sync {
            knownLTKs[deviceID.uppercased()]
        }
    }

    /// Persists a 32-byte LTK for `deviceID` (e.g., when synchronizing BLE-bonded credentials).
    public func storeLTK(_ ltk: Data, for deviceID: String) {
        guard ltk.count == 32 else { return }
        queue.sync {
            knownLTKs[deviceID.uppercased()] = ltk
            persistStoredLTKs()
        }
    }

    /// Removes a stored Long-Term Key for `deviceID` and disconnects that peer if currently connected.
    public func revokePairedDevice(_ deviceID: String) {
        queue.async { [weak self] in
            guard let self else { return }
            let normalized = deviceID.uppercased()
            self.knownLTKs.removeValue(forKey: normalized)
            self.persistStoredLTKs()
            if let peer = self.establishedByPeerID[deviceID]
                ?? self.establishedByPeerID.values.first(where: { $0.peerIDString?.uppercased() == normalized }) {
                self.closePeer(peer, reason: "已撤销配对凭据")
            }
            if let blePeer = self.bleBulkPeersByID.removeValue(forKey: normalized) {
                blePeer.abortAndDeleteOpenTransfers()
            }
        }
    }

    /// Derives a 32-byte Wire v1.1 `pair_secret` from a 32-byte single-use `oob_bootstrap_token` via HKDF-SHA256 (§3.2).
    public static func deriveOOBBootstrapPairSecret(token: Data) -> Data {
        let derived = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: token),
            salt: oobBootstrapSalt,
            info: oobBootstrapInfo,
            outputByteCount: 32
        )
        return derived.withUnsafeBytes { Data($0) }
    }

    /// Computes the 16-char lowercase hex SHA-256 prefix advertised as `ltk_fingerprint_sha256_prefix` (§5.1).
    public static func ltkFingerprintPrefix(for ltk: Data) -> String {
        String(LANCryptoPrimitives.sha256Hex(of: ltk).prefix(16))
    }

    /// Derives a directional ChaCha20-Poly1305 session for a specific §5.3 BLE Bulk logical channel (`0x00`/`0x01`/`0x02`)
    /// so control frames can preempt bulk file records without AEAD nonce desynchronization.
    public static func deriveBLEBulkChannelSession(
        ltk: Data,
        role: LANCryptoRole,
        channelID: UInt8
    ) throws -> LANCryptoSession {
        guard ltk.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: ltk.count)
        }
        let ikm = SymmetricKey(data: ltk)
        let c2sInfo = Data("btScreen-v1.1-ble-c2s-ch\(channelID)".utf8)
        let s2cInfo = Data("btScreen-v1.1-ble-s2c-ch\(channelID)".utf8)
        let c2sKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: bleBulkSalt, info: c2sInfo, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
        let s2cKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: ikm, salt: bleBulkSalt, info: s2cInfo, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
        return try LANCryptoSession(role: role, c2sKey: c2sKey, s2cKey: s2cKey, longTermKey: ltk)
    }

    /// Issues a 30-second single-use `oob_bootstrap_token` (32 CSPRNG bytes) scoped optionally to `peerID` (§3.2).
    @discardableResult
    public func issueOOBBootstrapToken(for peerID: String? = nil, ttlSeconds: TimeInterval = 30.0) -> Data {
        let token = LANCryptoPrimitives.randomBytes(count: 32)
        let pairSecret = Self.deriveOOBBootstrapPairSecret(token: token)
        let entry = OOBBootstrapEntry(
            id: UUID(),
            token: token,
            pairSecret: pairSecret,
            peerIDNormalized: peerID?.uppercased(),
            expiresAt: Date().addingTimeInterval(max(1.0, ttlSeconds))
        )
        queue.sync {
            pruneExpiredOOBBootstrapTokensLocked(now: Date())
            activeOOBBootstrapTokens.append(entry)
        }
        return token
    }

    /// Validates and consumes a single-use `oob_bootstrap_token`, returning its HKDF-derived 32-byte `pair_secret`
    /// once and immediately invalidating the token so it cannot be replayed.
    public func consumeOOBBootstrapPairSecret(token: Data, now: Date = Date()) -> Data? {
        queue.sync {
            pruneExpiredOOBBootstrapTokensLocked(now: now)
            guard let idx = activeOOBBootstrapTokens.firstIndex(where: {
                LANCryptoPrimitives.constantTimeEqual($0.token, token)
            }) else {
                return nil
            }
            let entry = activeOOBBootstrapTokens.remove(at: idx)
            return entry.pairSecret
        }
    }

    // MARK: - Tier 1 BLE Bulk Session Support

    /// Attaches an encrypted Wire v1.1 peer session backed by Tier 1 BLE Bulk (`B75C0001` GATT or L2CAP CoC)
    /// so `sendClipboardText`, `sendClipboardPNG`, `sendFile`, `0x16 EndpointCandidates`, and `0x17 ChannelUpgrade`
    /// operate transparently over BLE when no TCP LAN socket is connected.
    public func attachBLEBulkPeer(
        peerID: String,
        ltk: Data,
        role: LANCryptoRole = .server,
        deviceName: String? = nil,
        capabilities: [String] = LANWireProtocolConstants.defaultV11Capabilities,
        isL2CAP: Bool = false,
        sendRecord: @escaping @Sendable (_ sealedRecord: Data, _ channelID: UInt8) -> Bool
    ) throws {
        guard ltk.count == 32 else {
            throw LANCryptoError.invalidKeyLength(expected: 32, actual: ltk.count)
        }
        var sessions: [UInt8: LANCryptoSession] = [:]
        for ch in [BLEBulkChannelID.control, BLEBulkChannelID.clipboard, BLEBulkChannelID.file] {
            sessions[ch] = try Self.deriveBLEBulkChannelSession(ltk: ltk, role: role, channelID: ch)
        }

        let normalizedKey = peerID.uppercased()
        let resolvedName = (deviceName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? deviceName!.trimmingCharacters(in: .whitespacesAndNewlines)
            : "Windows (\(String(peerID.replacingOccurrences(of: "-", with: "").suffix(4)).uppercased()))"
        let bearer: TransferBearerKind = isL2CAP ? .bleL2CAP : .bleBulkGATT

        queue.sync {
            if let old = bleBulkPeersByID.removeValue(forKey: normalizedKey) {
                old.closeOpenFileHandlesPreservingPartFiles()
            }
            let peer = PeerConnection(
                blePeerID: peerID,
                ltk: ltk,
                role: role,
                sessions: sessions,
                defaultName: resolvedName,
                capabilities: Set(capabilities),
                isL2CAP: isL2CAP,
                sendRecord: sendRecord
            )
            bleBulkPeersByID[normalizedKey] = peer
            if knownLTKs[normalizedKey] == nil {
                knownLTKs[normalizedKey] = ltk
                persistStoredLTKs()
            }
        }

        queue.async { [weak self] in
            guard let self else { return }
            self.onPeerBearerChanged?(peerID, bearer)
            self.emitLog("已挂载 Tier 1 蓝牙离线加密通道（\(resolvedName)，\(bearer.localizedDisplayLabel)）")
        }
    }

    /// Detaches a Tier 1 BLE Bulk peer session while preserving any partial `.btscreen-part-*` files for resume.
    public func detachBLEBulkPeer(peerID: String) {
        let normalized = peerID.uppercased()
        queue.async { [weak self] in
            guard let self, let old = self.bleBulkPeersByID.removeValue(forKey: normalized) else { return }
            old.closeOpenFileHandlesPreservingPartFiles()
            self.emitLog("已卸载 Tier 1 蓝牙离线通道（\(old.deviceName)）")
        }
    }

    /// Ingests one complete reassembled ChaCha20-Poly1305 record arriving from `BLEHIDPeripheralTransport.onBulkRecordReceived`.
    public func ingestBLEBulkRecord(from peerID: String, channelID: UInt8, sealedRecord: Data) {
        let normalized = peerID.uppercased()
        queue.async { [weak self] in
            guard let self, let peer = self.bleBulkPeersByID[normalized] else { return }
            peer.lastActivityUptime = ProcessInfo.processInfo.systemUptime
            do {
                let session = try self.bleSessionLocked(for: peer, channelID: channelID)
                let frame = try session.openFrame(sealedRecord)
                self.handleEncryptedFrame(frame, from: peer)
            } catch {
                self.emitLog("BLE Bulk 加密记录校验失败（channel=\(channelID)）：\(error.localizedDescription)")
            }
        }
    }

    /// Returns `true` if `peerID` currently has an authenticated TCP (Tier 2) connection.
    public func hasTCPPeer(_ peerID: String) -> Bool {
        let normalized = peerID.uppercased()
        return queue.sync {
            establishedByPeerID[peerID] != nil
                || establishedByPeerID.values.contains { $0.peerIDString?.uppercased() == normalized }
        }
    }

    /// Returns `true` if `peerID` currently has an attached Tier 1 BLE Bulk encrypted channel.
    public func hasBLEBulkPeer(_ peerID: String) -> Bool {
        let normalized = peerID.uppercased()
        return queue.sync {
            bleBulkPeersByID[normalized] != nil
        }
    }

    /// Returns the preferred currently active bearer for `deviceID` (Tier 2 TCP/Thunderbolt preferred over Tier 1 BLE Bulk).
    public func activeBearer(for deviceID: String? = nil) -> TransferBearerKind? {
        queue.sync {
            resolveSinglePeerLocked(deviceID: deviceID)?.bearerKind
        }
    }

    /// Returns the peer's advertised Wire v1.1 capability set (`["ble_bulk_v1", "lz4", ...]`).
    public func peerCapabilities(for deviceID: String) -> Set<String> {
        queue.sync {
            resolveSinglePeerLocked(deviceID: deviceID)?.capabilities ?? []
        }
    }

    /// Returns non-expired remote direct-connect candidates received via `0x16 EndpointCandidates` for `deviceID`.
    public func remoteCandidates(for deviceID: String) -> [LANDirectCandidate] {
        let now = Date()
        return queue.sync {
            guard let peer = resolveSinglePeerLocked(deviceID: deviceID),
                  let payload = peer.remoteCandidatesPayload,
                  let expiresAt = peer.remoteCandidatesExpiresAt,
                  now < expiresAt else {
                return []
            }
            return payload.sortedCandidates
        }
    }

    // MARK: - Tier 2 Out-of-Band `0x16 EndpointCandidates` & Happy Eyeballs Direct Dialer

    /// Builds a `0x16 EndpointCandidates` payload from live `WiFiChannelInspector` + `NetworkCandidateEnumerator`
    /// results, attaching either `ltk_fingerprint_sha256_prefix` (if already paired) or a 30s single-use
    /// `oob_bootstrap_token_b64` (if not yet paired).
    public func buildEndpointCandidatesPayload(
        for peerID: String? = nil,
        includeOOBBootstrapTokenIfUnpaired: Bool = true
    ) -> LANEndpointCandidatesPayload {
        let sta = wifiSTAStatusProvider()
        let wifiInfo = LANWiFiSTAInfo(
            connected: sta.isAssociated,
            band: sta.band,
            channel: sta.channelNumber,
            bandwidthMHz: sta.channelWidthMHz,
            supportsSCCGO: false
        )
        let activePort: UInt16 = {
            let p = listeningPort
            return p > 0 ? p : withLock { _configuredPort }
        }()
        let rawCandidates = NetworkCandidateEnumerator.enumerateDirectCandidates(
            tcpPort: activePort,
            wifiInterfaceName: sta.interfaceName
        )
        let wireCandidates = rawCandidates.map { cand in
            LANDirectCandidate(
                id: cand.id,
                kind: cand.kind,
                ip: cand.ip,
                port: cand.port,
                transport: cand.transport,
                scopeHint: cand.scopeInterface,
                priority: cand.priority,
                mtu: cand.mtu
            )
        }

        return queue.sync {
            endpointCandidatesGeneration &+= 1
            let generation = endpointCandidatesGeneration

            var ltkPrefix: String?
            var oobTokenB64: String?
            if let peerID, let ltk = knownLTKs[peerID.uppercased()] {
                ltkPrefix = Self.ltkFingerprintPrefix(for: ltk)
            } else if includeOOBBootstrapTokenIfUnpaired {
                let token = LANCryptoPrimitives.randomBytes(count: 32)
                let pairSecret = Self.deriveOOBBootstrapPairSecret(token: token)
                pruneExpiredOOBBootstrapTokensLocked(now: Date())
                activeOOBBootstrapTokens.append(
                    OOBBootstrapEntry(
                        id: UUID(),
                        token: token,
                        pairSecret: pairSecret,
                        peerIDNormalized: peerID?.uppercased(),
                        expiresAt: Date().addingTimeInterval(30.0)
                    )
                )
                oobTokenB64 = token.base64EncodedString()
            }

            return LANEndpointCandidatesPayload(
                generationID: generation,
                ttlMS: 15_000,
                wifiSTA: wifiInfo,
                candidates: wireCandidates,
                ltkFingerprintSHA256Prefix: ltkPrefix,
                oobBootstrapTokenB64: oobTokenB64
            )
        }
    }

    /// Builds and sends `0x16 EndpointCandidates` to `deviceID` over the active session (BLE Bulk or TCP).
    @discardableResult
    public func sendEndpointCandidates(to deviceID: String? = nil) -> LANEndpointCandidatesPayload? {
        let payload = buildEndpointCandidatesPayload(for: deviceID)
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else { return }
            self.sendEncryptedFrame(.endpointCandidates(payload), to: peer)
        }
        return payload
    }

    /// Formats a dialable `NWEndpoint.Host` string, appending `%<scope>` for IPv6 Link-Local (`fe80::`) addresses.
    public static func resolvedHostString(for candidate: LANDirectCandidate) -> String {
        let trimmedIP = candidate.ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedIP.lowercased().hasPrefix("fe80:"), !trimmedIP.contains("%") else {
            return trimmedIP
        }
        if let scope = candidate.scopeHint?.trimmingCharacters(in: .whitespacesAndNewlines), !scope.isEmpty {
            if if_nametoindex(scope) != 0 {
                return "\(trimmedIP)%\(scope)"
            }
            let lowerScope = scope.lowercased()
            if lowerScope.contains("thunderbolt") || lowerScope.contains("bridge") {
                let bridges = NetworkCandidateEnumerator.enumerateDirectCandidates(tcpPort: candidate.port)
                    .compactMap(\.scopeInterface)
                    .filter { $0.lowercased().hasPrefix("bridge") }
                if let firstBridge = bridges.first {
                    return "\(trimmedIP)%\(firstBridge)"
                }
            }
        }
        return trimmedIP
    }

    /// Maps a `0x16 EndpointCandidates` candidate `kind` string to `TransferBearerKind`.
    public static func bearerKind(forCandidateKind kind: String) -> TransferBearerKind {
        switch kind.lowercased() {
        case DirectInterfaceCandidate.kindUSBThunderboltLL:
            return .usbThunderboltBridge
        case "ephemeral_wifi_direct_scc":
            return .ephemeralWifiDirectSCC
        default:
            return .lanDirectUnicast
        }
    }

    /// Staggered Happy Eyeballs direct-connect racer (`400ms` default budget, `50ms` stagger).
    ///
    /// Dials prioritized TCP candidates (including scoped IPv6 Link-Local `fe80::...%<scope>`),
    /// keeps the FIRST candidate to finish the full 3-flight encrypted Wire handshake, and
    /// immediately cancels every losing socket! Zero routing or Wi-Fi mutations (V-02/V-03).
    public func raceDirectCandidates(
        _ candidates: [LANDirectCandidate],
        pairingCode: String? = nil,
        ltk: Data? = nil,
        oobBootstrapToken: Data? = nil,
        budgetMs: Int = 400,
        staggerMs: Int = 50
    ) async -> DirectCandidateRaceResult? {
        let sortedTCPCandidates = candidates
            .filter { $0.transport.lowercased() == "tcp" && $0.port > 0 }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority {
                    return lhs.priority > rhs.priority
                }
                return lhs.id < rhs.id
            }

        guard !sortedTCPCandidates.isEmpty else { return nil }

        let resolvedAuth: (mode: LANHandshakeMode, pairSecret: Data)? = {
            if let ltk, ltk.count == 32 {
                return (.reconnectWithLTK, ltk)
            }
            if let token = oobBootstrapToken, !token.isEmpty {
                return (.pairWithCode, Self.deriveOOBBootstrapPairSecret(token: token))
            }
            if let code = pairingCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
                return (.pairWithCode, LANCryptoPrimitives.derivePairSecret(pairingCode: code))
            }
            if let stored = queue.sync(execute: { knownLTKs.values.first }) {
                return (.reconnectWithLTK, stored)
            }
            return nil
        }()

        guard let auth = resolvedAuth else {
            emitLog("Tier 2 直连竞速跳过：缺少有效 LTK、一次性 OOB 令牌或配对码。")
            return nil
        }

        final class RaceState: @unchecked Sendable {
            let startUptime = ProcessInfo.processInfo.systemUptime
            let totalCount: Int
            var finished = false
            var failedCount = 0
            var peers: [PeerConnection] = []
            var candidateByLinkID: [UUID: LANDirectCandidate] = [:]
            var scheduledItems: [DispatchWorkItem] = []
            var budgetTimer: DispatchSourceTimer?
            var continuation: CheckedContinuation<DirectCandidateRaceResult?, Never>?

            init(totalCount: Int) {
                self.totalCount = totalCount
            }

            func cancelPendingScheduleAndTimer() {
                budgetTimer?.cancel()
                budgetTimer = nil
                for item in scheduledItems {
                    item.cancel()
                }
                scheduledItems.removeAll()
            }
        }

        let race = RaceState(totalCount: sortedTCPCandidates.count)
        let effectiveBudgetMs = max(50, budgetMs)
        let effectiveStaggerMs = max(0, staggerMs)

        return await withCheckedContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: nil)
                    return
                }
                race.continuation = continuation
                self.startHeartbeatTimerLocked()

                func finishRace(winner: PeerConnection?) {
                    guard !race.finished else { return }
                    race.finished = true
                    race.cancelPendingScheduleAndTimer()

                    // Immediately cancel every losing attempt so zero sockets leak.
                    for attempt in race.peers {
                        attempt.onRaceEstablished = nil
                        attempt.onRaceFailed = nil
                        if attempt !== winner {
                            attempt.tcpConnection?.stateUpdateHandler = nil
                            attempt.tcpConnection?.cancel()
                            self.connectionsByLinkID.removeValue(forKey: attempt.linkID)
                        }
                    }
                    race.peers.removeAll()

                    let result: DirectCandidateRaceResult?
                    if let winner,
                       let winCandidate = race.candidateByLinkID[winner.linkID],
                       let peerID = winner.peerIDString {
                        let elapsedMs = max(0, (ProcessInfo.processInfo.systemUptime - race.startUptime) * 1000.0)
                        result = DirectCandidateRaceResult(
                            winnerCandidate: winCandidate,
                            peerID: peerID,
                            bearerKind: winner.bearerKind,
                            elapsedMilliseconds: elapsedMs
                        )
                        self.onPeerBearerChanged?(peerID, winner.bearerKind)
                        self.emitLog(
                            "Tier 2 Happy Eyeballs 直连胜出：\(winCandidate.id)（\(winner.bearerKind.localizedDisplayLabel)，耗时 \(Int(elapsedMs.rounded())) ms）"
                        )
                    } else {
                        result = nil
                    }

                    let cont = race.continuation
                    race.continuation = nil
                    cont?.resume(returning: result)
                }

                // Arm hard total budget timer (default 400ms).
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + .milliseconds(effectiveBudgetMs))
                timer.setEventHandler {
                    finishRace(winner: nil)
                }
                timer.resume()
                race.budgetTimer = timer

                // Launch candidates staggered by `effectiveStaggerMs` (default 50ms).
                for (index, candidate) in sortedTCPCandidates.enumerated() {
                    let launchBlock = DispatchWorkItem { [weak self] in
                        guard let self, !race.finished else { return }
                        let hostStr = Self.resolvedHostString(for: candidate)
                        guard !hostStr.isEmpty,
                              let nwPort = NWEndpoint.Port(rawValue: candidate.port),
                              let handshake = try? LANClientHandshake(clientDeviceID: self.localDeviceID, mode: auth.mode) else {
                            race.failedCount += 1
                            if race.failedCount >= race.totalCount {
                                finishRace(winner: nil)
                            }
                            return
                        }

                        let params = Self.makeTCPParameters()
                        let connection = NWConnection(host: NWEndpoint.Host(hostStr), port: nwPort, using: params)
                        let peer = PeerConnection(
                            connection: connection,
                            phase: .awaitingServerHello(handshake, pairSecret: auth.pairSecret, host: hostStr, port: candidate.port),
                            defaultName: hostStr,
                            bearerKind: Self.bearerKind(forCandidateKind: candidate.kind)
                        )
                        race.peers.append(peer)
                        race.candidateByLinkID[peer.linkID] = candidate
                        self.connectionsByLinkID[peer.linkID] = peer

                        peer.onRaceEstablished = { establishedPeer in
                            finishRace(winner: establishedPeer)
                        }
                        peer.onRaceFailed = { _ in
                            guard !race.finished else { return }
                            race.failedCount += 1
                            if race.failedCount >= race.totalCount {
                                finishRace(winner: nil)
                            }
                        }

                        connection.stateUpdateHandler = { [weak self, weak peer] connState in
                            guard let self, let peer else { return }
                            switch connState {
                            case .ready:
                                do {
                                    let helloBytes = try handshake.clientHello.encode()
                                    let framed = try LANRecordFramer.frameRecord(helloBytes)
                                    self.sendRawBytes(framed, on: peer)
                                    self.receiveNextChunk(from: peer)
                                } catch {
                                    self.closePeer(peer, reason: "直连握手发送失败：\(error.localizedDescription)")
                                }
                            case .failed(let error):
                                self.closePeer(peer, reason: "候选直连失败：\(error.localizedDescription)")
                            case .cancelled:
                                self.unregisterPeerLocked(peer)
                            default:
                                break
                            }
                        }
                        connection.start(queue: self.queue)
                    }

                    race.scheduledItems.append(launchBlock)
                    if index == 0 || effectiveStaggerMs == 0 {
                        self.queue.async(execute: launchBlock)
                    } else {
                        self.queue.asyncAfter(
                            deadline: .now() + .milliseconds(index * effectiveStaggerMs),
                            execute: launchBlock
                        )
                    }
                }
            }
        }
    }

    // MARK: - Tier 3 `0x17 ChannelUpgrade` Helper

    /// Sends an encrypted `0x17 ChannelUpgrade` frame to `deviceID`.
    public func sendChannelUpgrade(_ frame: LANChannelUpgradeFrame, to deviceID: String? = nil) {
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else { return }
            self.sendEncryptedFrame(.channelUpgrade(frame), to: peer)
        }
    }

    /// Sends an explicit encrypted Wire frame to `deviceID` (useful for protocol tests and control extensions).
    public func sendWireFrame(_ frame: LANWireFrame, to deviceID: String? = nil) {
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else { return }
            self.sendEncryptedFrame(frame, to: peer)
        }
    }

    // MARK: - HIDTransport Lifecycle

    public func startAdvertising() throws {
        let portToBind = withLock { _configuredPort }
        let nameToAdvertise = withLock { _deviceName }
        let params = Self.makeTCPParameters()

        let createdListener: NWListener
        if portToBind > 0, let nwPort = NWEndpoint.Port(rawValue: portToBind),
           let specific = try? NWListener(using: params, on: nwPort) {
            createdListener = specific
        } else {
            createdListener = try NWListener(using: params)
        }

        if portToBind > 0 {
            createdListener.service = NWListener.Service(
                name: nameToAdvertise,
                type: LANWireProtocolConstants.bonjourServiceType
            )
        }

        queue.async { [weak self, createdListener] in
            guard let self else { return }
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()

            self.listener = createdListener
            createdListener.stateUpdateHandler = { [weak self, weak listenerRef = createdListener] newState in
                guard let self, let listenerRef, self.listener === listenerRef else { return }
                self.handleListenerStateChange(newState, listener: listenerRef)
            }
            createdListener.newConnectionHandler = { [weak self] connection in
                self?.handleIncomingConnection(connection)
            }
            createdListener.start(queue: self.queue)
            self.startHeartbeatTimerLocked()
        }
    }

    public func stopAdvertising() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.stateUpdateHandler = nil
            self.listener?.newConnectionHandler = nil
            self.listener?.cancel()
            self.listener = nil
            self.withLock {
                self._isListening = false
            }
            if self.establishedByPeerID.isEmpty {
                self.stopHeartbeatTimerLocked()
                self.transition(.idle)
            }
            self.emitLog("已停止 Windows 局域网监听服务。")
        }
    }

    public func pairedDevices() -> [BluetoothDeviceInfo] {
        withLock {
            _connectedPeers.map { peer in
                BluetoothDeviceInfo(
                    id: peer.id,
                    name: peer.displayName ?? "Windows (\(peer.shortCode))",
                    address: peer.id,
                    isConnected: true,
                    isLikelyIOS: false
                )
            }
        }
    }

    public func connect(to address: String) throws {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let parts = trimmed.split(separator: ":", maxSplits: 1)
        let host = String(parts[0])
        let port: UInt16 = parts.count > 1 ? (UInt16(parts[1]) ?? LANWireProtocolConstants.defaultPort) : LANWireProtocolConstants.defaultPort
        connectToAgent(host: host, port: port, pairingCode: nil)
    }

    public func disconnect() {
        releaseAll()
        queue.async { [weak self] in
            guard let self else { return }
            let peers = Array(self.connectionsByLinkID.values)
            for peer in peers {
                peer.closeOpenFileHandlesPreservingPartFiles()
                peer.tcpConnection?.stateUpdateHandler = nil
                peer.tcpConnection?.cancel()
            }
            for blePeer in self.bleBulkPeersByID.values {
                blePeer.closeOpenFileHandlesPreservingPartFiles()
            }
            self.connectionsByLinkID.removeAll()
            self.establishedByPeerID.removeAll()
            self.connectedOrder.removeAll()
            self.publishPeersSnapshotLocked()
            let listening = self.withLock { self._isListening }
            self.transition(listening ? .advertising : .idle)
            self.emitLog("已断开全部 Windows 局域网连接。")
        }
    }

    /// Initiates an outbound encrypted connection to a Windows agent listening at `host:port`.
    public func connectToAgent(
        host: String,
        port: UInt16 = LANWireProtocolConstants.defaultPort,
        pairingCode: String? = nil
    ) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            emitLog("无效的 Windows 助手地址：\(host):\(port)")
            return
        }

        queue.async { [weak self] in
            guard let self else { return }

            let mode: LANHandshakeMode
            let pairSecret: Data
            if let code = pairingCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
                mode = .pairWithCode
                pairSecret = LANCryptoPrimitives.derivePairSecret(pairingCode: code)
            } else if let ltk = self.knownLTKs.values.first {
                mode = .reconnectWithLTK
                pairSecret = ltk
            } else {
                self.emitLog("未找到已保存的配对密钥，请输入 6 位配对码连接 \(trimmedHost):\(port)。")
                return
            }

            let handshake: LANClientHandshake
            do {
                handshake = try LANClientHandshake(clientDeviceID: self.localDeviceID, mode: mode)
            } catch {
                self.emitLog("初始化局域网加密握手失败：\(error.localizedDescription)")
                return
            }

            let params = Self.makeTCPParameters()
            let connection = NWConnection(host: NWEndpoint.Host(trimmedHost), port: nwPort, using: params)
            let peer = PeerConnection(
                connection: connection,
                phase: .awaitingServerHello(handshake, pairSecret: pairSecret, host: trimmedHost, port: port),
                defaultName: trimmedHost
            )
            self.connectionsByLinkID[peer.linkID] = peer
            self.startHeartbeatTimerLocked()

            connection.stateUpdateHandler = { [weak self, weak peer] connState in
                guard let self, let peer else { return }
                switch connState {
                case .ready:
                    do {
                        let helloBytes = try handshake.clientHello.encode()
                        let framed = try LANRecordFramer.frameRecord(helloBytes)
                        self.sendRawBytes(framed, on: peer)
                        self.receiveNextChunk(from: peer)
                    } catch {
                        self.closePeer(peer, reason: "发送握手请求失败：\(error.localizedDescription)")
                    }
                case .failed(let error):
                    self.closePeer(peer, reason: "连接 \(trimmedHost):\(port) 失败：\(error.localizedDescription)")
                case .cancelled:
                    self.unregisterPeerLocked(peer)
                default:
                    break
                }
            }
            connection.start(queue: self.queue)
        }
    }

    // MARK: - HID Report Transmission (TCP LAN Only — BLE HID stays on P0 0x1812 HOGP)

    public func sendKeyboardReport(_ report: KeyboardReport) {
        queue.async { [weak self] in
            guard let self else { return }
            let targets = self.resolveTargetPeersLocked(isPointer: false)
            guard !targets.isEmpty else { return }
            let frame = LANWireFrame.keyboard(report)
            for peer in targets {
                self.sendEncryptedFrame(frame, to: peer)
            }
            self.onPacketSent?(.keyboard)
        }
    }

    public func sendPointerReport(_ report: PointerReport) {
        queue.async { [weak self] in
            guard let self else { return }
            let targets = self.resolveTargetPeersLocked(isPointer: true)
            guard !targets.isEmpty else { return }
            let frame = LANWireFrame.pointer(report)
            for peer in targets {
                self.sendEncryptedFrame(frame, to: peer)
            }
            self.onPacketSent?(.pointer)
        }
    }

    public func sendConsumerReport(_ report: ConsumerReport) {
        queue.async { [weak self] in
            guard let self else { return }
            let targets = self.resolveTargetPeersLocked(isPointer: false)
            guard !targets.isEmpty else { return }
            let frame = LANWireFrame.consumer(report)
            for peer in targets {
                self.sendEncryptedFrame(frame, to: peer)
            }
            self.onPacketSent?(.consumer)
        }
    }

    public func releaseAll() {
        queue.async { [weak self] in
            guard let self else { return }
            for peer in self.establishedByPeerID.values {
                self.sendEncryptedFrame(.releaseAll, to: peer)
            }
        }
    }

    public func updateTargetSelection(_ selection: HIDTargetSelection) {
        queue.async { [weak self] in
            guard let self else { return }
            let oldTargets = Set(self.targetSelection.keyboardTargetIDs(among: self.connectedOrder))
                .union(self.targetSelection.pointerTargetIDs(among: self.connectedOrder))
            self.targetSelection = selection
            let newTargets = Set(selection.keyboardTargetIDs(among: self.connectedOrder))
                .union(selection.pointerTargetIDs(among: self.connectedOrder))

            for removedID in oldTargets.subtracting(newTargets) {
                if let peer = self.establishedByPeerID[removedID] {
                    self.sendEncryptedFrame(.releaseAll, to: peer)
                }
            }
        }
    }

    // MARK: - Windows High-Res Pointer, Edge Sync, Clipboard & Resumable File Transfer

    /// Sends a 10-byte high-resolution relative pointer + smooth scroll report (`0x22`).
    public func sendHighResPointer(
        buttons: HIDMouseButtons,
        dx: Int16,
        dy: Int16,
        wheelV: Int16,
        wheelH: Int16,
        flags: UInt8 = 0
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let targets = self.resolveTargetPeersLocked(isPointer: true)
            guard !targets.isEmpty else { return }
            let frame = LANWireFrame.pointerHighRes(
                buttons: buttons.rawValue,
                dx: dx,
                dy: dy,
                wheelV: wheelV,
                wheelH: wheelH,
                flags: flags
            )
            for peer in targets {
                self.sendEncryptedFrame(frame, to: peer)
            }
            self.onPacketSent?(.pointer)
        }
    }

    /// Sends an authoritative `EnterEdge` (`0x13`) warp coordinate to a specific Windows LAN peer.
    public func sendEnterEdge(
        deviceID: String,
        edge: ScreenEdge,
        normalizedRatio: Double,
        displayIndex: UInt8 = 0
    ) {
        let clamped = Float(min(max(normalizedRatio, 0.0), 1.0))
        queue.async { [weak self] in
            guard let self, let peer = self.establishedByPeerID[deviceID] else { return }
            let frame = LANWireFrame.enterEdge(
                edge: edge,
                normalizedRatio: clamped,
                displayIndex: displayIndex
            )
            self.sendEncryptedFrame(frame, to: peer)
        }
    }

    /// Announces or inlines a UTF-8 clipboard payload to `deviceID` (Tier 2 TCP or Tier 1 BLE Bulk).
    public func sendClipboardText(_ text: String, to deviceID: String? = nil) {
        let utf8 = Data(text.utf8)
        guard !utf8.isEmpty, UInt64(utf8.count) <= Self.maxClipboardBytes else { return }
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else { return }
            let ticketUUID = UUID()
            let inline: String? = utf8.count <= Self.inlineUTF8Threshold ? text : nil
            if inline == nil {
                self.storeOutboundClipboardLocked(ticketID: ticketUUID, mimeType: "text/plain", data: utf8)
            }
            let payload = LANClipboardTicketPayload(
                ticketID: ticketUUID.uuidString,
                mimeTypes: ["text/plain"],
                byteLength: UInt64(utf8.count),
                inlineUTF8: inline
            )
            self.sendEncryptedFrame(.clipboardTicket(payload), to: peer)
        }
    }

    /// Stages a PNG clipboard image and announces a `ClipboardTicket` so the Windows peer pulls it on demand.
    /// When sending over Tier 1 BLE Bulk, automatically optimizes the image via `PayloadCompression.compressClipboardImageForBLE`.
    public func sendClipboardPNG(_ pngData: Data, to deviceID: String? = nil) {
        guard !pngData.isEmpty, UInt64(pngData.count) <= Self.maxClipboardBytes else { return }
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else { return }
            let ticketUUID = UUID()

            if peer.isBLEBulk {
                let optimized = PayloadCompression.compressClipboardImageForBLE(pngData)
                self.storeOutboundClipboardLocked(
                    ticketID: ticketUUID,
                    mimeType: optimized.mimeType,
                    data: optimized.data
                )
                let advertisedMimes = optimized.mimeType == "image/png"
                    ? ["image/png"]
                    : [optimized.mimeType, "image/png"]
                let payload = LANClipboardTicketPayload(
                    ticketID: ticketUUID.uuidString,
                    mimeTypes: advertisedMimes,
                    byteLength: UInt64(optimized.data.count),
                    inlineUTF8: nil,
                    originalByteLength: UInt64(pngData.count),
                    compression: optimized.compression
                )
                self.sendEncryptedFrame(.clipboardTicket(payload), to: peer)
            } else {
                self.storeOutboundClipboardLocked(ticketID: ticketUUID, mimeType: "image/png", data: pngData)
                let payload = LANClipboardTicketPayload(
                    ticketID: ticketUUID.uuidString,
                    mimeTypes: ["image/png"],
                    byteLength: UInt64(pngData.count),
                    inlineUTF8: nil
                )
                self.sendEncryptedFrame(.clipboardTicket(payload), to: peer)
            }
        }
    }

    /// Streams a local file to `deviceID` (Tier 2 TCP or Tier 1 BLE Bulk) with Wire v1.1 LZ4 chunk
    /// compression, SHA-256 verification, and 57-byte `FileAck(status=0x03)` mid-transfer resume support.
    @discardableResult
    public func sendFile(
        at fileURL: URL,
        to deviceID: String? = nil,
        transferID: UUID = UUID(),
        waitForResumeAckMs: Int = 0,
        maxBytesToSend: UInt64? = nil
    ) -> UUID {
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID),
                  let resolvedPeerID = peer.peerIDString else {
                self?.emitLog("发送文件失败：未找到已连接的 Windows 助手（TCP 或 BLE Bulk）。")
                return
            }

            let filename = fileURL.lastPathComponent
            guard !filename.isEmpty else { return }

            do {
                let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true else {
                    self.emitLog("跳过非普通文件：\(filename)")
                    return
                }
                let fileSize = UInt64(values.fileSize ?? 0)
                guard fileSize <= Self.maxFileBytes else {
                    self.emitLog("文件超过单次直传上限（512 MB）：\(filename)")
                    return
                }

                let sha256Hex = try Self.computeFileSHA256Hex(at: fileURL)
                let chunkSize = peer.isBLEBulk ? Self.bleStreamChunkSize : Self.tcpStreamChunkSize
                let peerSupportsLZ4 = peer.capabilities.contains("lz4")
                let useLZ4 = peerSupportsLZ4 && PayloadCompression.shouldCompressFile(filename: filename)

                let offer = LANFileOfferPayload(
                    transferID: transferID.uuidString,
                    filename: filename,
                    totalBytes: fileSize,
                    sha256Hex: sha256Hex,
                    resumeOffset: 0,
                    chunkSize: UInt32(chunkSize),
                    compression: useLZ4 ? ChunkCompressionAlgorithm.lz4.rawValue : ChunkCompressionAlgorithm.none.rawValue,
                    contentMime: Self.inferredMimeType(forFilename: filename)
                )

                var outbound = OutboundFileTransfer(
                    transferID: transferID,
                    fileURL: fileURL,
                    filename: filename,
                    fileSize: fileSize,
                    sha256Hex: sha256Hex,
                    peerID: resolvedPeerID,
                    chunkSize: chunkSize,
                    useLZ4: useLZ4,
                    maxBytesToSend: maxBytesToSend,
                    hasStartedStreaming: false,
                    isFinished: false,
                    fallbackTimer: nil
                )

                if let previous = self.outboundFiles.removeValue(forKey: transferID) {
                    previous.fallbackTimer?.cancel()
                }
                self.outboundFiles[transferID] = outbound
                self.sendEncryptedFrame(.fileOffer(offer), to: peer)

                if waitForResumeAckMs > 0 {
                    let timer = DispatchSource.makeTimerSource(queue: self.queue)
                    timer.schedule(deadline: .now() + .milliseconds(waitForResumeAckMs))
                    timer.setEventHandler { [weak self] in
                        guard let self,
                              let pending = self.outboundFiles[transferID],
                              !pending.hasStartedStreaming,
                              !pending.isFinished,
                              let currentPeer = self.resolveSinglePeerLocked(deviceID: pending.peerID) else {
                            return
                        }
                        self.streamOutboundFileLocked(
                            transferID: transferID,
                            fromOffset: 0,
                            sendResumeSyncOnFirstChunk: false,
                            to: currentPeer
                        )
                    }
                    timer.resume()
                    outbound.fallbackTimer = timer
                    self.outboundFiles[transferID] = outbound
                } else {
                    self.streamOutboundFileLocked(
                        transferID: transferID,
                        fromOffset: 0,
                        sendResumeSyncOnFirstChunk: false,
                        to: peer
                    )
                }
            } catch {
                self.emitLog("发送文件失败（\(filename)）：\(error.localizedDescription)")
            }
        }
        return transferID
    }

    /// Re-offers an interrupted file transfer using its original `transferID`, waiting up to
    /// `negotiationTimeoutMs` for a 57-byte `FileAck(status=0x03)` resume point before falling back to offset 0.
    @discardableResult
    public func resumeFile(
        at fileURL: URL,
        transferID: UUID,
        to deviceID: String? = nil,
        negotiationTimeoutMs: Int = 300
    ) -> UUID {
        sendFile(
            at: fileURL,
            to: deviceID,
            transferID: transferID,
            waitForResumeAckMs: max(20, negotiationTimeoutMs),
            maxBytesToSend: nil
        )
    }

    /// Immediately cancels an in-progress inbound file transfer and deletes its `.btscreen-part-<uuid>` file (V-06).
    public func cancelInboundFileTransfer(_ transferID: UUID, peerID: String? = nil) {
        queue.async { [weak self] in
            guard let self else { return }
            let targetPeers: [PeerConnection]
            if let peerID, let exact = self.resolveSinglePeerLocked(deviceID: peerID) {
                targetPeers = [exact]
            } else {
                targetPeers = Array(self.establishedByPeerID.values) + Array(self.bleBulkPeersByID.values)
            }

            var deletedPart = false
            for peer in targetPeers {
                if let transfer = peer.inboundFiles.removeValue(forKey: transferID) {
                    try? transfer.handle.close()
                    try? FileManager.default.removeItem(at: transfer.partURL)
                    self.sendEncryptedFrame(.fileAck(transferID: transferID, status: LANWireProtocolConstants.fileAckStatusRejected), to: peer)
                    deletedPart = true
                }
            }
            if !deletedPart {
                let orphanPartURL = self.resolvedDownloadDirectory()
                    .appendingPathComponent(".btscreen-part-\(transferID.uuidString)")
                try? FileManager.default.removeItem(at: orphanPartURL)
            }
        }
    }

    // MARK: - Listener & Connection Handling (Queue-Confined)

    private func handleListenerStateChange(_ state: NWListener.State, listener: NWListener) {
        switch state {
        case .ready:
            let boundPort = listener.port?.rawValue ?? withLock { _configuredPort }
            withLock {
                _listeningPort = boundPort
                _isListening = true
            }
            if establishedByPeerID.isEmpty {
                transition(.advertising)
            }
            emitLog("Windows 局域网助手监听已启动（端口 \(boundPort)，Bonjour \(LANWireProtocolConstants.bonjourServiceType)）")

        case .failed(let error):
            withLock {
                _isListening = false
            }
            emitLog("Windows 局域网监听异常：\(error.localizedDescription)")
            if establishedByPeerID.isEmpty {
                transition(.error(message: "Windows 局域网服务异常：\(error.localizedDescription)"))
            }

        case .cancelled:
            withLock {
                _isListening = false
            }

        default:
            break
        }
    }

    private func handleIncomingConnection(_ connection: NWConnection) {
        let peer = PeerConnection(connection: connection, phase: .awaitingClientHello)
        connectionsByLinkID[peer.linkID] = peer

        connection.stateUpdateHandler = { [weak self, weak peer] connState in
            guard let self, let peer else { return }
            switch connState {
            case .ready:
                self.receiveNextChunk(from: peer)
            case .failed(let error):
                self.closePeer(peer, reason: "连接中断：\(error.localizedDescription)")
            case .cancelled:
                self.unregisterPeerLocked(peer)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func receiveNextChunk(from peer: PeerConnection) {
        guard let conn = peer.tcpConnection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak peer] content, _, isComplete, error in
            guard let self, let peer else { return }
            if let data = content, !data.isEmpty {
                peer.lastActivityUptime = ProcessInfo.processInfo.systemUptime
                peer.framer.append(data)
                do {
                    let records = try peer.framer.drainRecords()
                    for record in records {
                        try self.processRecord(record, from: peer)
                    }
                } catch {
                    self.closePeer(peer, reason: "协议或加密校验失败：\(error.localizedDescription)")
                    return
                }
            }
            if let error {
                self.closePeer(peer, reason: "接收数据异常：\(error.localizedDescription)")
                return
            }
            if isComplete {
                self.closePeer(peer, reason: "远端设备已关闭连接")
                return
            }
            self.receiveNextChunk(from: peer)
        }
    }

    private func processRecord(_ recordBody: Data, from peer: PeerConnection) throws {
        switch peer.phase {
        case .awaitingClientHello:
            let frame = try LANWireFrame.decode(recordBody)
            guard case .clientHello(let hello) = frame else {
                throw LANWireError.invalidPayload("expected ClientHello (0x01)")
            }
            try handleServerClientHello(hello, from: peer)

        case .awaitingClientAuth(let serverHandshake):
            let frame = try LANWireFrame.decode(recordBody)
            guard case .clientAuth(let auth) = frame else {
                throw LANWireError.invalidPayload("expected ClientAuth (0x03)")
            }
            do {
                let session = try serverHandshake.verifyClientAuth(auth)
                failedPairingAttempts = 0
                if let clientUUID = serverHandshake.peerDeviceID {
                    peer.peerUUID = clientUUID
                    if serverHandshake.mode == .pairWithCode {
                        knownLTKs[clientUUID.uuidString.uppercased()] = session.longTermKey
                        persistStoredLTKs()
                        emitLog("Windows 助手配对成功，已保存长期会话密钥（LTK）。")
                    }
                }
                peer.phase = .established(session)
                registerEstablishedPeerLocked(peer)
                sendLocalDeviceInfo(to: peer)
            } catch {
                if serverHandshake.mode == .pairWithCode {
                    recordFailedPairingAttemptLocked()
                }
                throw error
            }

        case .awaitingServerHello(let clientHandshake, let pairSecret, _, _):
            let frame = try LANWireFrame.decode(recordBody)
            guard case .serverHello(let serverHello) = frame else {
                throw LANWireError.invalidPayload("expected ServerHello (0x02)")
            }
            let (clientAuth, session, _) = try clientHandshake.processServerHello(serverHello, pairSecret: pairSecret)
            let authBytes = try clientAuth.encode()
            let framed = try LANRecordFramer.frameRecord(authBytes)
            sendRawBytes(framed, on: peer)

            peer.peerUUID = serverHello.serverDeviceID
            if clientHandshake.mode == .pairWithCode {
                knownLTKs[serverHello.serverDeviceID.uuidString.uppercased()] = session.longTermKey
                persistStoredLTKs()
                emitLog("已与 Windows 助手完成首次配对并保存长期密钥。")
            }
            peer.phase = .established(session)
            registerEstablishedPeerLocked(peer)
            sendLocalDeviceInfo(to: peer)
            if let raceHook = peer.onRaceEstablished {
                peer.onRaceEstablished = nil
                peer.onRaceFailed = nil
                raceHook(peer)
            }

        case .established(let session):
            let frame = try session.openFrame(recordBody)
            handleEncryptedFrame(frame, from: peer)

        case .bleBulkEstablished:
            break
        }
    }

    private func handleServerClientHello(_ hello: LANClientHello, from peer: PeerConnection) throws {
        if hello.protocolVersion != LANWireProtocolConstants.protocolVersion {
            let errHello = LANServerHandshake.makeErrorServerHello(
                serverDeviceID: localDeviceID,
                status: .unsupportedVersion
            )
            try sendPlaintextFrameAndClose(.serverHello(errHello), on: peer, reason: "协议版本不兼容")
            return
        }

        let pairSecret: Data
        switch hello.mode {
        case .pairWithCode:
            if failedPairingAttempts >= Self.maxPairingFailuresBeforeRotation {
                let errHello = LANServerHandshake.makeErrorServerHello(
                    serverDeviceID: localDeviceID,
                    status: .rateLimited
                )
                try sendPlaintextFrameAndClose(.serverHello(errHello), on: peer, reason: "配对尝试过多已限流")
                return
            }

            // Check single-use 30s OOB bootstrap token scoped to this client first (§3.2).
            let clientKey = hello.clientDeviceID.uuidString.uppercased()
            pruneExpiredOOBBootstrapTokensLocked(now: Date())
            if let oobIdx = activeOOBBootstrapTokens.firstIndex(where: {
                $0.peerIDNormalized == nil || $0.peerIDNormalized == clientKey
            }) {
                let entry = activeOOBBootstrapTokens.remove(at: oobIdx)
                pairSecret = entry.pairSecret
            } else {
                let activeCode = withLock { _currentPairingCode }
                guard !activeCode.isEmpty else {
                    let errHello = LANServerHandshake.makeErrorServerHello(
                        serverDeviceID: localDeviceID,
                        status: .pairingNotActive
                    )
                    try sendPlaintextFrameAndClose(.serverHello(errHello), on: peer, reason: "当前未开启配对")
                    return
                }
                pairSecret = LANCryptoPrimitives.derivePairSecret(pairingCode: activeCode)
            }

        case .reconnectWithLTK:
            let key = hello.clientDeviceID.uuidString.uppercased()
            guard let ltk = knownLTKs[key] else {
                let errHello = LANServerHandshake.makeErrorServerHello(
                    serverDeviceID: localDeviceID,
                    status: .unknownDevice
                )
                try sendPlaintextFrameAndClose(.serverHello(errHello), on: peer, reason: "未知的设备 LTK，请重新配对")
                return
            }
            pairSecret = ltk
        }

        var serverHandshake = try LANServerHandshake(serverDeviceID: localDeviceID)
        let (serverHello, _) = try serverHandshake.acceptClientHello(hello, pairSecret: pairSecret)
        let helloBytes = try serverHello.encode()
        let framed = try LANRecordFramer.frameRecord(helloBytes)
        peer.phase = .awaitingClientAuth(serverHandshake)
        sendRawBytes(framed, on: peer)
    }

    private func recordFailedPairingAttemptLocked() {
        failedPairingAttempts += 1
        if failedPairingAttempts >= Self.maxPairingFailuresBeforeRotation {
            let rotated = LANCryptoPrimitives.generatePairingCode()
            withLock {
                _currentPairingCode = rotated
            }
            failedPairingAttempts = 0
            emitLog("配对码连续验证失败 5 次，已自动刷新新配对码。")
            let currentState = state
            onStateChanged?(currentState)
        } else {
            emitLog("配对码验证失败（第 \(failedPairingAttempts)/\(Self.maxPairingFailuresBeforeRotation) 次）。")
        }
    }

    // MARK: - Encrypted Frame Dispatch (Queue-Confined)

    private func handleEncryptedFrame(_ frame: LANWireFrame, from peer: PeerConnection) {
        guard let peerID = peer.peerIDString else { return }

        switch frame {
        case .deviceInfo(let info):
            if !info.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                peer.deviceName = info.name
            }
            peer.targetOS = info.os.lowercased() == "windows" ? .windows : .ios
            peer.remoteDisplays = info.displays
            peer.protocolMinor = info.effectiveProtocolMinor
            peer.capabilities = Set(info.capabilities ?? [])
            if !peer.isBLEBulk {
                publishPeersSnapshotLocked()
            }
            onPeerDeviceInfoReceived?(peerID, info)
            emitLog("已接收 \(peer.deviceName) 能力与显示器拓扑（v1.\(peer.protocolMinor)，\(info.displays.count) 块屏幕）")

        case .heartbeatPing(let timestampMS):
            sendEncryptedFrame(.heartbeatPong(timestampMS: timestampMS), to: peer)

        case .heartbeatPong:
            break

        case .returnEdge(let edge, let normalizedRatio, _):
            onRemoteReturnEdge?(peerID, edge, Double(normalizedRatio))

        case .enterEdge, .keyboard, .pointer, .pointerHighRes, .consumer, .releaseAll:
            onRemoteInputEvent?(peerID, frame)

        case .endpointCandidates(let payload):
            peer.remoteCandidatesPayload = payload
            peer.remoteCandidatesExpiresAt = Date().addingTimeInterval(Double(max(1000, payload.ttlMS)) / 1000.0)
            onRemoteEndpointCandidatesReceived?(peerID, payload)
            emitLog("收到对端候选直连地址表（\(payload.candidates.count) 条候选，generation=\(payload.generationID)）")

        case .channelUpgrade(let upgrade):
            handleIncomingChannelUpgrade(upgrade, from: peer, peerID: peerID)

        case .clipboardTicket(let ticket):
            handleIncomingClipboardTicket(ticket, from: peer, peerID: peerID)

        case .clipboardPullRequest(let request):
            handleIncomingClipboardPullRequest(request, from: peer)

        case .clipboardChunk(let ticketID, _, let isFinal, let chunkData, let flags):
            handleIncomingClipboardChunk(
                ticketID: ticketID,
                isFinal: isFinal,
                data: chunkData,
                flags: flags,
                from: peer,
                peerID: peerID
            )

        case .clipboardAck:
            break

        case .fileOffer(let offer):
            handleIncomingFileOffer(offer, from: peer)

        case .fileChunk(let transferID, _, let isFinal, let chunkData, let flags):
            handleIncomingFileChunk(
                transferID: transferID,
                isFinal: isFinal,
                data: chunkData,
                flags: flags,
                from: peer,
                peerID: peerID
            )

        case .fileAck(let transferID, let status, let confirmedOffset, let partialSHA256):
            handleIncomingFileAck(
                transferID: transferID,
                status: status,
                confirmedOffset: confirmedOffset,
                partialSHA256: partialSHA256,
                from: peer,
                peerID: peerID
            )

        case .clientHello, .serverHello, .clientAuth:
            break
        }
    }

    // MARK: - Tier 3 Channel Upgrade Single-Radio Zero-Drop Guard (Queue-Confined)

    private func handleIncomingChannelUpgrade(
        _ upgrade: LANChannelUpgradeFrame,
        from peer: PeerConnection,
        peerID: String
    ) {
        switch upgrade.action {
        case .req:
            let reqBody = try? upgrade.decodeReqBody()
            let localSTA = wifiSTAStatusProvider()
            let guardDecision = SingleRadioGuardDecision.evaluateTier3Upgrade(localSTA: localSTA)

            switch guardDecision {
            case .blockedSingleRadioDropRisk(let reason):
                let ack = LANChannelUpgradeAckBody(
                    status: "rejected_single_radio_drop",
                    operatingChannel: localSTA.channelNumber,
                    sccLocked: false
                )
                if let ackFrame = try? LANChannelUpgradeFrame(ack: ack, upgradeUUID: upgrade.upgradeUUID) {
                    sendEncryptedFrame(.channelUpgrade(ackFrame), to: peer)
                }
                emitLog(reason)

            case .allowed:
                if reqBody?.canJoinWithoutDrop == false {
                    let ack = LANChannelUpgradeAckBody(
                        status: "rejected_single_radio_drop",
                        operatingChannel: localSTA.channelNumber,
                        sccLocked: false
                    )
                    if let ackFrame = try? LANChannelUpgradeFrame(ack: ack, upgradeUUID: upgrade.upgradeUUID) {
                        sendEncryptedFrame(.channelUpgrade(ackFrame), to: peer)
                    }
                    emitLog("对端声明单射频不可无损切换，已返回 rejected_single_radio_drop。")
                } else {
                    let ack = LANChannelUpgradeAckBody(
                        status: "accepted",
                        operatingChannel: reqBody?.localSTAChannel,
                        sccLocked: true,
                        port: listeningPort > 0 ? listeningPort : withLock { _configuredPort },
                        idleTeardownSec: 5
                    )
                    if let ackFrame = try? LANChannelUpgradeFrame(ack: ack, upgradeUUID: upgrade.upgradeUUID) {
                        sendEncryptedFrame(.channelUpgrade(ackFrame), to: peer)
                    }
                    emitLog("单射频零断网审计通过（当前无关联 Wi‑Fi STA），允许通道升级协商。")
                }
            }
            onChannelUpgradeEvent?(peerID, upgrade)

        case .ack, .ready, .teardown:
            onChannelUpgradeEvent?(peerID, upgrade)
        }
    }

    // MARK: - Clipboard & Resumable Compressed File Handlers (Queue-Confined)

    private func handleIncomingClipboardTicket(
        _ ticket: LANClipboardTicketPayload,
        from peer: PeerConnection,
        peerID: String
    ) {
        guard let ticketUUID = UUID(uuidString: ticket.ticketID) else { return }
        if let inlineText = ticket.inlineUTF8 {
            onRemoteClipboardReceived?(peerID, inlineText, nil)
            sendEncryptedFrame(.clipboardAck(ticketID: ticketUUID, status: 0), to: peer)
            return
        }
        guard ticket.byteLength <= Self.maxClipboardBytes else {
            sendEncryptedFrame(.clipboardAck(ticketID: ticketUUID, status: 1), to: peer)
            return
        }

        let preferredMime: String?
        if ticket.mimeTypes.contains("image/webp") {
            preferredMime = "image/webp"
        } else if ticket.mimeTypes.contains("image/jpeg") {
            preferredMime = "image/jpeg"
        } else if ticket.mimeTypes.contains("image/png") {
            preferredMime = "image/png"
        } else if ticket.mimeTypes.contains("text/plain") {
            preferredMime = "text/plain"
        } else {
            preferredMime = nil
        }

        guard let chosenMime = preferredMime else { return }
        peer.inboundClipboards[ticketUUID] = InboundClipboardBuffer(
            mimeType: chosenMime,
            expectedBytes: ticket.byteLength,
            data: Data()
        )
        let pull = LANClipboardPullRequestPayload(ticketID: ticket.ticketID, preferredMime: chosenMime)
        sendEncryptedFrame(.clipboardPullRequest(pull), to: peer)
    }

    private func handleIncomingClipboardPullRequest(
        _ request: LANClipboardPullRequestPayload,
        from peer: PeerConnection
    ) {
        guard let ticketUUID = UUID(uuidString: request.ticketID) else { return }
        pruneExpiredOutboundClipboardsLocked()
        guard let entry = outboundClipboards[ticketUUID] else {
            sendEncryptedFrame(.clipboardAck(ticketID: ticketUUID, status: 1), to: peer)
            return
        }

        let chunkSize = peer.isBLEBulk ? Self.bleStreamChunkSize : Self.tcpStreamChunkSize
        let total = entry.data.count
        var offset = 0
        var seq: UInt32 = 0
        if total == 0 {
            sendEncryptedFrame(.clipboardChunk(ticketID: ticketUUID, seq: 0, isFinal: true, data: Data()), to: peer)
            return
        }
        while offset < total {
            let end = min(offset + chunkSize, total)
            let slice = Data(entry.data[(entry.data.startIndex + offset)..<(entry.data.startIndex + end)])
            let isFinal = end >= total
            sendEncryptedFrame(
                .clipboardChunk(ticketID: ticketUUID, seq: seq, isFinal: isFinal, data: slice),
                to: peer
            )
            offset = end
            seq &+= 1
        }
    }

    private func handleIncomingClipboardChunk(
        ticketID: UUID,
        isFinal: Bool,
        data: Data,
        flags: UInt8,
        from peer: PeerConnection,
        peerID: String
    ) {
        guard var buffer = peer.inboundClipboards[ticketID] else { return }

        let decodedBytes: Data
        let compressionAlg = LANWireFrame.chunkCompressionAlgorithm(fromFlags: flags)
        if compressionAlg != .none {
            do {
                decodedBytes = try PayloadCompression.decompressChunk(data, algorithm: compressionAlg)
            } catch {
                peer.inboundClipboards.removeValue(forKey: ticketID)
                sendEncryptedFrame(.clipboardAck(ticketID: ticketID, status: 1), to: peer)
                return
            }
        } else {
            decodedBytes = data
        }

        if UInt64(buffer.data.count + decodedBytes.count) > Self.maxClipboardBytes {
            peer.inboundClipboards.removeValue(forKey: ticketID)
            sendEncryptedFrame(.clipboardAck(ticketID: ticketID, status: 1), to: peer)
            return
        }
        buffer.data.append(decodedBytes)
        if isFinal {
            peer.inboundClipboards.removeValue(forKey: ticketID)
            sendEncryptedFrame(.clipboardAck(ticketID: ticketID, status: 0), to: peer)
            if buffer.mimeType == "text/plain" {
                if let text = String(data: buffer.data, encoding: .utf8) {
                    onRemoteClipboardReceived?(peerID, text, nil)
                }
            } else if buffer.mimeType == "image/png" {
                onRemoteClipboardReceived?(peerID, nil, buffer.data)
            } else if buffer.mimeType == "image/webp" || buffer.mimeType == "image/jpeg" {
                let pngBytes = Self.transcodeImageToPNG(buffer.data) ?? buffer.data
                onRemoteClipboardReceived?(peerID, nil, pngBytes)
            }
        } else {
            peer.inboundClipboards[ticketID] = buffer
        }
    }

    private func handleIncomingFileOffer(_ offer: LANFileOfferPayload, from peer: PeerConnection) {
        guard let transferUUID = UUID(uuidString: offer.transferID) else { return }
        let sanitized = Self.sanitizedFilename(offer.filename)
        guard !sanitized.isEmpty, offer.totalBytes <= Self.maxFileBytes else {
            sendEncryptedFrame(.fileAck(transferID: transferUUID, status: LANWireProtocolConstants.fileAckStatusRejected), to: peer)
            return
        }

        // If an earlier open handle for the same transferID existed on this peer, close it before inspecting disk.
        if let existingOpen = peer.inboundFiles.removeValue(forKey: transferUUID) {
            try? existingOpen.handle.close()
        }

        do {
            let destDir = resolvedDownloadDirectory()
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let partURL = destDir.appendingPathComponent(".btscreen-part-\(transferUUID.uuidString)")
            let fm = FileManager.default

            if fm.fileExists(atPath: partURL.path),
               let attrs = try? fm.attributesOfItem(atPath: partURL.path),
               let existingSize = (attrs[.size] as? NSNumber)?.uint64Value,
               existingSize > 0,
               existingSize <= offer.totalBytes {

                let (prefixHasher, partialDigest) = try Self.hashPrefix(of: partURL, byteCount: existingSize)

                if existingSize == offer.totalBytes {
                    let actualHex = partialDigest.map { String(format: "%02x", $0) }.joined()
                    if actualHex.caseInsensitiveCompare(offer.sha256Hex) == .orderedSame {
                        let finalURL = Self.uniqueDestinationURL(in: destDir, filename: sanitized)
                        try fm.moveItem(at: partURL, to: finalURL)
                        sendEncryptedFrame(.fileAck(transferID: transferUUID, status: LANWireProtocolConstants.fileAckStatusOK), to: peer)
                        if let peerID = peer.peerIDString {
                            onRemoteFileReceived?(peerID, finalURL)
                        }
                        return
                    }
                    // Full-size stale .part with mismatched hash: remove and restart clean.
                    try? fm.removeItem(at: partURL)
                } else {
                    let handle = try FileHandle(forUpdating: partURL)
                    try handle.seek(toOffset: existingSize)
                    peer.inboundFiles[transferUUID] = InboundFileTransfer(
                        offer: offer,
                        partURL: partURL,
                        finalFilename: sanitized,
                        handle: handle,
                        hasher: prefixHasher,
                        receivedBytes: existingSize
                    )
                    // Reply with 57-byte payload (`status=0x03`, `confirmedOffset`, `partialSHA256`) per §5.2.4!
                    sendEncryptedFrame(
                        .fileAck(
                            transferID: transferUUID,
                            status: LANWireProtocolConstants.fileAckStatusResumeAccepted,
                            confirmedOffset: existingSize,
                            partialSHA256: partialDigest
                        ),
                        to: peer
                    )
                    emitLog("检测到断点续传缓存（\(sanitized)，已确认 \(existingSize)/\(offer.totalBytes) 字节），已回传 FileAck(3)")
                    return
                }
            } else if fm.fileExists(atPath: partURL.path) {
                try? fm.removeItem(at: partURL)
            }

            fm.createFile(atPath: partURL.path, contents: nil)
            let handle = try FileHandle(forUpdating: partURL)
            peer.inboundFiles[transferUUID] = InboundFileTransfer(
                offer: offer,
                partURL: partURL,
                finalFilename: sanitized,
                handle: handle,
                hasher: SHA256(),
                receivedBytes: 0
            )
        } catch {
            emitLog("准备接收文件失败（\(sanitized)）：\(error.localizedDescription)")
            sendEncryptedFrame(.fileAck(transferID: transferUUID, status: LANWireProtocolConstants.fileAckStatusRejected), to: peer)
        }
    }

    private func handleIncomingFileChunk(
        transferID: UUID,
        isFinal: Bool,
        data: Data,
        flags: UInt8,
        from peer: PeerConnection,
        peerID: String
    ) {
        guard var transfer = peer.inboundFiles[transferID] else { return }

        // 1. Handle CHUNK_FLAG_RESUME_SYNC (8-byte BE byte_offset prefix, §5.2.3).
        var payloadAfterSync = data
        if (flags & LANWireProtocolConstants.chunkFlagResumeSync) != 0 {
            do {
                let (byteOffset, body) = try LANWireFrame.decodeResumeSyncPayload(data)
                if byteOffset == 0 && transfer.receivedBytes > 0 {
                    try transfer.handle.truncate(atOffset: 0)
                    try transfer.handle.seek(toOffset: 0)
                    transfer.hasher = SHA256()
                    transfer.receivedBytes = 0
                } else if byteOffset != transfer.receivedBytes {
                    abortInboundTransferAndDeletePart(
                        transferID: transferID,
                        transfer: transfer,
                        peer: peer,
                        status: LANWireProtocolConstants.fileAckStatusChecksumMismatch,
                        logMessage: "断点续传偏移不匹配（expected=\(transfer.receivedBytes), got=\(byteOffset)），已删除 .part 缓存"
                    )
                    return
                }
                payloadAfterSync = body
            } catch {
                abortInboundTransferAndDeletePart(
                    transferID: transferID,
                    transfer: transfer,
                    peer: peer,
                    status: LANWireProtocolConstants.fileAckStatusChecksumMismatch,
                    logMessage: "续传对齐头解码失败，已删除 .part 缓存：\(error.localizedDescription)"
                )
                return
            }
        }

        // 2. Decompress chunk if CHUNK_FLAG_COMPRESSED_LZ4 or CHUNK_FLAG_COMPRESSED_LZFSE is set.
        let rawChunkData: Data
        let compressionAlg = LANWireFrame.chunkCompressionAlgorithm(fromFlags: flags)
        if compressionAlg != .none {
            do {
                rawChunkData = try PayloadCompression.decompressChunk(payloadAfterSync, algorithm: compressionAlg)
            } catch {
                abortInboundTransferAndDeletePart(
                    transferID: transferID,
                    transfer: transfer,
                    peer: peer,
                    status: LANWireProtocolConstants.fileAckStatusChecksumMismatch,
                    logMessage: "文件分块解压失败（\(transfer.finalFilename)），已立即删除 .part 缓存：\(error.localizedDescription)"
                )
                return
            }
        } else {
            rawChunkData = payloadAfterSync
        }

        // 3. Validate bounds and write bytes to `.btscreen-part-<uuid>`.
        let nextTotal = transfer.receivedBytes + UInt64(rawChunkData.count)
        guard nextTotal <= Self.maxFileBytes, nextTotal <= transfer.offer.totalBytes else {
            abortInboundTransferAndDeletePart(
                transferID: transferID,
                transfer: transfer,
                peer: peer,
                status: LANWireProtocolConstants.fileAckStatusRejected,
                logMessage: "接收文件大小超限（\(transfer.finalFilename)），已立即删除 .part 缓存"
            )
            return
        }

        if !rawChunkData.isEmpty {
            do {
                try transfer.handle.write(contentsOf: rawChunkData)
            } catch {
                abortInboundTransferAndDeletePart(
                    transferID: transferID,
                    transfer: transfer,
                    peer: peer,
                    status: LANWireProtocolConstants.fileAckStatusRejected,
                    logMessage: "写入接收文件失败（\(transfer.finalFilename)）：\(error.localizedDescription)"
                )
                return
            }
            transfer.hasher.update(data: rawChunkData)
            transfer.receivedBytes = nextTotal
        }

        if isFinal {
            peer.inboundFiles.removeValue(forKey: transferID)
            try? transfer.handle.close()
            let digest = transfer.hasher.finalize()
            let actualHex = digest.map { String(format: "%02x", $0) }.joined()
            guard transfer.receivedBytes == transfer.offer.totalBytes,
                  actualHex.caseInsensitiveCompare(transfer.offer.sha256Hex) == .orderedSame else {
                // V-06 strict invariant: immediately delete `.btscreen-part-*` on checksum mismatch!
                try? FileManager.default.removeItem(at: transfer.partURL)
                sendEncryptedFrame(
                    .fileAck(transferID: transferID, status: LANWireProtocolConstants.fileAckStatusChecksumMismatch),
                    to: peer
                )
                emitLog("文件 SHA-256 校验失败，已立即删除 .part 临时文件：\(transfer.finalFilename)")
                return
            }

            let destDir = resolvedDownloadDirectory()
            let finalURL = Self.uniqueDestinationURL(in: destDir, filename: transfer.finalFilename)
            do {
                try FileManager.default.moveItem(at: transfer.partURL, to: finalURL)
                sendEncryptedFrame(
                    .fileAck(transferID: transferID, status: LANWireProtocolConstants.fileAckStatusOK),
                    to: peer
                )
                onRemoteFileReceived?(peerID, finalURL)
            } catch {
                try? FileManager.default.removeItem(at: transfer.partURL)
                sendEncryptedFrame(
                    .fileAck(transferID: transferID, status: LANWireProtocolConstants.fileAckStatusRejected),
                    to: peer
                )
                emitLog("保存接收文件失败：\(error.localizedDescription)")
            }
        } else {
            peer.inboundFiles[transferID] = transfer
        }
    }

    private func abortInboundTransferAndDeletePart(
        transferID: UUID,
        transfer: InboundFileTransfer,
        peer: PeerConnection,
        status: UInt8,
        logMessage: String
    ) {
        try? transfer.handle.close()
        try? FileManager.default.removeItem(at: transfer.partURL)
        peer.inboundFiles.removeValue(forKey: transferID)
        sendEncryptedFrame(.fileAck(transferID: transferID, status: status), to: peer)
        emitLog(logMessage)
    }

    private func handleIncomingFileAck(
        transferID: UUID,
        status: UInt8,
        confirmedOffset: UInt64?,
        partialSHA256: Data?,
        from peer: PeerConnection,
        peerID: String
    ) {
        onOutboundFileAckReceived?(peerID, transferID, status, confirmedOffset)

        if status == LANWireProtocolConstants.fileAckStatusResumeAccepted,
           let confirmedOffset,
           let partialSHA256 {
            guard var outbound = outboundFiles[transferID], !outbound.isFinished else { return }
            outbound.fallbackTimer?.cancel()
            outbound.fallbackTimer = nil
            outboundFiles[transferID] = outbound

            do {
                let (_, localPrefixDigest) = try Self.hashPrefix(of: outbound.fileURL, byteCount: confirmedOffset)
                if confirmedOffset <= outbound.fileSize,
                   LANCryptoPrimitives.constantTimeEqual(localPrefixDigest, partialSHA256) {
                    emitLog("本地前缀 SHA-256 匹配，从偏移 \(confirmedOffset) 字节续传：\(outbound.filename)")
                    streamOutboundFileLocked(
                        transferID: transferID,
                        fromOffset: confirmedOffset,
                        sendResumeSyncOnFirstChunk: true,
                        to: peer
                    )
                } else {
                    emitLog("续传前缀摘要不匹配，回退从 0 字节重传：\(outbound.filename)")
                    streamOutboundFileLocked(
                        transferID: transferID,
                        fromOffset: 0,
                        sendResumeSyncOnFirstChunk: true,
                        to: peer
                    )
                }
            } catch {
                emitLog("计算本地续传前缀摘要失败（\(outbound.filename)）：\(error.localizedDescription)")
                outboundFiles.removeValue(forKey: transferID)
            }
            return
        }

        if let finished = outboundFiles.removeValue(forKey: transferID) {
            finished.fallbackTimer?.cancel()
        }
        if status != LANWireProtocolConstants.fileAckStatusOK {
            emitLog("远端文件接收返回异常状态（transfer=\(transferID.uuidString.prefix(8)), status=\(status)）")
        }
    }

    private func streamOutboundFileLocked(
        transferID: UUID,
        fromOffset startOffset: UInt64,
        sendResumeSyncOnFirstChunk: Bool,
        to peer: PeerConnection
    ) {
        guard var outbound = outboundFiles[transferID], !outbound.isFinished else { return }
        outbound.fallbackTimer?.cancel()
        outbound.fallbackTimer = nil
        outbound.hasStartedStreaming = true
        outboundFiles[transferID] = outbound

        do {
            let handle = try FileHandle(forReadingFrom: outbound.fileURL)
            defer { try? handle.close() }

            if startOffset > 0 {
                try handle.seek(toOffset: startOffset)
            }

            let targetLimit = outbound.maxBytesToSend.map { min(outbound.fileSize, startOffset + $0) } ?? outbound.fileSize
            var currentOffset = startOffset
            var seq: UInt32 = 0
            var needsResumeSync = sendResumeSyncOnFirstChunk

            if outbound.fileSize == 0 || startOffset >= outbound.fileSize {
                var flags: UInt8 = 0
                var body = Data()
                if needsResumeSync {
                    body = LANWireFrame.encodeResumeSyncPayload(byteOffset: currentOffset, chunkPayload: body)
                    flags |= LANWireProtocolConstants.chunkFlagResumeSync
                }
                sendEncryptedFrame(
                    .fileChunk(transferID: transferID, seq: 0, isFinal: true, data: body, flags: flags),
                    to: peer
                )
                outbound.isFinished = true
                outboundFiles[transferID] = outbound
                return
            }

            while currentOffset < targetLimit {
                let remaining = Int(min(UInt64(outbound.chunkSize), targetLimit - currentOffset))
                guard remaining > 0, let rawChunk = try handle.read(upToCount: remaining), !rawChunk.isEmpty else {
                    break
                }

                let chunkStartOffset = currentOffset
                currentOffset += UInt64(rawChunk.count)
                let isFinal = (outbound.maxBytesToSend == nil) && (currentOffset >= outbound.fileSize)

                var flags: UInt8 = 0
                var body = rawChunk

                if outbound.useLZ4,
                   let compressed = PayloadCompression.compressChunk(rawChunk, algorithm: .lz4) {
                    body = compressed
                    flags |= LANWireProtocolConstants.chunkFlagCompressedLZ4
                }

                if needsResumeSync {
                    body = LANWireFrame.encodeResumeSyncPayload(byteOffset: chunkStartOffset, chunkPayload: body)
                    flags |= LANWireProtocolConstants.chunkFlagResumeSync
                    needsResumeSync = false
                }

                sendEncryptedFrame(
                    .fileChunk(transferID: transferID, seq: seq, isFinal: isFinal, data: body, flags: flags),
                    to: peer
                )
                seq &+= 1
            }

            if outbound.maxBytesToSend == nil {
                outbound.isFinished = true
                outboundFiles[transferID] = outbound
            }
        } catch {
            emitLog("流式发送文件失败（\(outbound.filename)）：\(error.localizedDescription)")
            outboundFiles.removeValue(forKey: transferID)
        }
    }

    // MARK: - Heartbeat & Peer Management (Queue-Confined)

    private func startHeartbeatTimerLocked() {
        guard heartbeatTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(
            deadline: .now() + Self.heartbeatIntervalSeconds,
            repeating: Self.heartbeatIntervalSeconds
        )
        timer.setEventHandler { [weak self] in
            self?.runHeartbeatTickLocked()
        }
        timer.resume()
        heartbeatTimer = timer
    }

    private func stopHeartbeatTimerLocked() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
    }

    private func runHeartbeatTickLocked() {
        let nowUptime = ProcessInfo.processInfo.systemUptime
        let timestampMS = UInt64(Date().timeIntervalSince1970 * 1000.0)
        let currentPeers = Array(establishedByPeerID.values)

        for peer in currentPeers {
            if (nowUptime - peer.lastActivityUptime) > Self.peerIdleTimeoutSeconds {
                closePeer(peer, reason: "心跳超时，断开连接")
                continue
            }
            sendEncryptedFrame(.heartbeatPing(timestampMS: timestampMS), to: peer)
        }
        pruneExpiredOutboundClipboardsLocked()
        pruneExpiredOOBBootstrapTokensLocked(now: Date())
    }

    private func registerEstablishedPeerLocked(_ peer: PeerConnection) {
        guard let peerID = peer.peerIDString else { return }
        if let existing = establishedByPeerID[peerID], existing !== peer {
            closePeer(existing, reason: "同一设备重新连接，替换旧会话")
        }
        establishedByPeerID[peerID] = peer
        if !connectedOrder.contains(peerID) {
            connectedOrder.append(peerID)
        }
        publishPeersSnapshotLocked()
        onPeerBearerChanged?(peerID, peer.bearerKind)
        emitLog("Windows 局域网助手已连接：\(peer.deviceName)")
    }

    private func unregisterPeerLocked(_ peer: PeerConnection) {
        connectionsByLinkID.removeValue(forKey: peer.linkID)
        peer.closeOpenFileHandlesPreservingPartFiles()
        if let failHook = peer.onRaceFailed {
            peer.onRaceFailed = nil
            peer.onRaceEstablished = nil
            failHook(peer)
        }
        if let peerID = peer.peerIDString, establishedByPeerID[peerID] === peer {
            establishedByPeerID.removeValue(forKey: peerID)
            connectedOrder.removeAll { $0 == peerID }
            publishPeersSnapshotLocked()
        }
    }

    private func closePeer(_ peer: PeerConnection, reason: String) {
        let wasEstablished = peer.peerIDString.flatMap { establishedByPeerID[$0] === peer ? true : nil } ?? false
        peer.tcpConnection?.stateUpdateHandler = nil
        peer.tcpConnection?.cancel()
        unregisterPeerLocked(peer)
        if wasEstablished {
            emitLog("Windows 局域网连接已断开（\(peer.deviceName)）：\(reason)")
        }
    }

    private func publishPeersSnapshotLocked() {
        let peers: [ConnectedHIDPeer] = connectedOrder.compactMap { id in
            guard let peer = establishedByPeerID[id] else { return nil }
            return ConnectedHIDPeer(
                id: id,
                mouseSubscribed: true,
                keyboardSubscribed: true,
                consumerSubscribed: true,
                isDescriptorFresh: true,
                connectedAt: peer.connectedAt,
                transportKind: .lan,
                targetOS: peer.targetOS,
                remoteDisplays: peer.remoteDisplays,
                displayName: peer.deviceName,
                hasResolvedOS: true,
                detectedFormFactor: peer.targetOS == .windows ? .windowsLaptop16 : nil
            )
        }

        let changed: Bool = withLock {
            guard _connectedPeers != peers else { return false }
            _connectedPeers = peers
            return true
        }
        if changed {
            onConnectedPeersChanged?(peers)
        }

        if let primaryID = targetSelection.resolvedPrimaryID(among: connectedOrder),
           let primaryPeer = peers.first(where: { $0.id == primaryID }) ?? peers.first {
            let info = BluetoothDeviceInfo(
                id: primaryPeer.id,
                name: primaryPeer.displayName ?? "Windows (\(primaryPeer.shortCode))",
                address: primaryPeer.id,
                isConnected: true,
                isLikelyIOS: false
            )
            transition(.connected(device: info))
        } else {
            let listening = withLock { _isListening }
            transition(listening ? .advertising : .idle)
        }
    }

    private func resolveTargetPeersLocked(isPointer: Bool) -> [PeerConnection] {
        guard !connectedOrder.isEmpty else { return [] }
        let ids = isPointer
            ? targetSelection.pointerTargetIDs(among: connectedOrder)
            : targetSelection.keyboardTargetIDs(among: connectedOrder)
        return ids.compactMap { establishedByPeerID[$0] }
    }

    private func resolveSinglePeerLocked(deviceID: String?) -> PeerConnection? {
        if let deviceID {
            if let exactTCP = establishedByPeerID[deviceID] {
                return exactTCP
            }
            let upper = deviceID.uppercased()
            if let matchedTCP = establishedByPeerID.values.first(where: { $0.peerIDString?.uppercased() == upper }) {
                return matchedTCP
            }
            if let blePeer = bleBulkPeersByID[upper] {
                return blePeer
            }
            return nil
        }

        if let primaryID = targetSelection.resolvedPrimaryID(among: connectedOrder),
           let primaryTCP = establishedByPeerID[primaryID] {
            return primaryTCP
        }
        if let firstTCP = establishedByPeerID.values.first {
            return firstTCP
        }
        if let primaryID = targetSelection.primaryDeviceID?.uppercased(),
           let primaryBLE = bleBulkPeersByID[primaryID] {
            return primaryBLE
        }
        return bleBulkPeersByID.values.first
    }

    private func sendLocalDeviceInfo(to peer: PeerConnection) {
        let info = LANDeviceInfoPayload(
            deviceID: localDeviceID.uuidString,
            name: withLock { _deviceName },
            os: "macos",
            protocolVersion: LANWireProtocolConstants.protocolVersion,
            displays: localDisplays,
            protocolMinor: LANWireProtocolConstants.protocolMinorVersion,
            capabilities: LANWireProtocolConstants.defaultV11Capabilities
        )
        sendEncryptedFrame(.deviceInfo(info), to: peer)
    }

    private func sendEncryptedFrame(_ frame: LANWireFrame, to peer: PeerConnection) {
        switch peer.link {
        case .tcp:
            guard let session = peer.session else { return }
            do {
                let framed = try session.sealFramed(frame)
                sendRawBytes(framed, on: peer)
            } catch {
                closePeer(peer, reason: "加密发送失败：\(error.localizedDescription)")
            }

        case .bleBulk(let sendRecord, _):
            let channelID = Self.bleBulkChannelID(for: frame)
            do {
                let session = try bleSessionLocked(for: peer, channelID: channelID)
                let plaintext = try frame.encode()
                let sealedRecord = try session.encrypt(plaintext)
                if !sendRecord(sealedRecord, channelID) {
                    emitLog("Tier 1 蓝牙离线发送被流控或通道未就绪拒绝（channel=\(channelID)）")
                }
            } catch {
                emitLog("Tier 1 蓝牙离线加密发送失败：\(error.localizedDescription)")
            }
        }
    }

    private func bleSessionLocked(for peer: PeerConnection, channelID: UInt8) throws -> LANCryptoSession {
        if let existing = peer.bleChannelSessions[channelID] {
            return existing
        }
        guard let ltk = peer.bleBulkLTK, let role = peer.bleBulkRole else {
            throw LANCryptoError.handshakeNotReady
        }
        let created = try Self.deriveBLEBulkChannelSession(ltk: ltk, role: role, channelID: channelID)
        peer.bleChannelSessions[channelID] = created
        return created
    }

    private static func bleBulkChannelID(for frame: LANWireFrame) -> UInt8 {
        switch frame {
        case .clipboardTicket, .clipboardPullRequest, .clipboardChunk, .clipboardAck:
            return BLEBulkChannelID.clipboard
        case .fileOffer, .fileChunk, .fileAck:
            return BLEBulkChannelID.file
        default:
            return BLEBulkChannelID.control
        }
    }

    private func sendPlaintextFrameAndClose(_ frame: LANWireFrame, on peer: PeerConnection, reason: String) throws {
        guard let conn = peer.tcpConnection else { return }
        let raw = try frame.encode()
        let framed = try LANRecordFramer.frameRecord(raw)
        conn.send(content: framed, completion: .contentProcessed { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            self.closePeer(peer, reason: reason)
        })
    }

    private func sendRawBytes(_ data: Data, on peer: PeerConnection) {
        guard let conn = peer.tcpConnection else { return }
        conn.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
            guard let self, let peer, let error else { return }
            self.closePeer(peer, reason: "网络发送失败：\(error.localizedDescription)")
        })
    }

    private func storeOutboundClipboardLocked(ticketID: UUID, mimeType: String, data: Data) {
        outboundClipboards[ticketID] = OutboundClipboardEntry(
            ticketID: ticketID,
            mimeType: mimeType,
            data: data,
            createdAt: Date()
        )
        pruneExpiredOutboundClipboardsLocked()
    }

    private func pruneExpiredOutboundClipboardsLocked() {
        let cutoff = Date().addingTimeInterval(-120.0)
        outboundClipboards = outboundClipboards.filter { $0.value.createdAt >= cutoff }
        if outboundClipboards.count > 8 {
            let sorted = outboundClipboards.values.sorted { $0.createdAt > $1.createdAt }
            outboundClipboards = Dictionary(uniqueKeysWithValues: sorted.prefix(8).map { ($0.ticketID, $0) })
        }
    }

    private func pruneExpiredOOBBootstrapTokensLocked(now: Date) {
        activeOOBBootstrapTokens.removeAll { $0.expiresAt <= now }
    }

    // MARK: - Persistence & Static Utilities

    private static func makeTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 10
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        return params
    }

    private static func loadOrCreateLocalDeviceID(in defaults: UserDefaults) -> UUID {
        if let raw = defaults.string(forKey: localDeviceIDDefaultsKey),
           let existing = UUID(uuidString: raw) {
            return existing
        }
        let created = UUID()
        defaults.set(created.uuidString, forKey: localDeviceIDDefaultsKey)
        return created
    }

    private static func loadStoredLTKs(in defaults: UserDefaults) -> [String: Data] {
        guard let dict = defaults.dictionary(forKey: pairedLTKsDefaultsKey) as? [String: String] else {
            return [:]
        }
        var out: [String: Data] = [:]
        for (k, base64) in dict {
            if let data = Data(base64Encoded: base64), data.count == 32 {
                out[k.uppercased()] = data
            }
        }
        return out
    }

    private func persistStoredLTKs() {
        var encoded: [String: String] = [:]
        for (k, data) in knownLTKs where data.count == 32 {
            encoded[k.uppercased()] = data.base64EncodedString()
        }
        userDefaults.set(encoded, forKey: Self.pairedLTKsDefaultsKey)
    }

    private static func computeFileSHA256Hex(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try handle.read(upToCount: tcpStreamChunkSize), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func hashPrefix(of url: URL, byteCount: UInt64) throws -> (hasher: SHA256, digest: Data) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining = byteCount
        while remaining > 0 {
            let toRead = Int(min(UInt64(tcpStreamChunkSize), remaining))
            guard let chunk = try handle.read(upToCount: toRead), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
            remaining -= UInt64(chunk.count)
        }
        let copyForDigest = hasher
        let digestData = Data(copyForDigest.finalize())
        return (hasher: hasher, digest: digestData)
    }

    private static func transcodeImageToPNG(_ imageData: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest), out.length > 0 else {
            return nil
        }
        return out as Data
    }

    private static func inferredMimeType(forFilename filename: String) -> String? {
        let ext = URL(fileURLWithPath: filename).pathExtension.lowercased()
        guard !ext.isEmpty, let ut = UTType(filenameExtension: ext) else { return nil }
        return ut.preferredMIMEType
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        let cleaned = URL(fileURLWithPath: raw.replacingOccurrences(of: "\\", with: "/")).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "" }
        return cleaned
    }

    private func resolvedDownloadDirectory() -> URL {
        if let override = withLock({ _downloadDirectoryOverride }) {
            return override
        }
        return Self.defaultDownloadDirectory()
    }

    private static func defaultDownloadDirectory() -> URL {
        let fm = FileManager.default
        if let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first {
            return downloads.appendingPathComponent("btScreen", isDirectory: true)
        }
        return fm.temporaryDirectory.appendingPathComponent("btScreen", isDirectory: true)
    }

    private static func uniqueDestinationURL(in dir: URL, filename: String) -> URL {
        let fm = FileManager.default
        let baseURL = dir.appendingPathComponent(filename)
        guard fm.fileExists(atPath: baseURL.path) else { return baseURL }

        let stem = baseURL.deletingPathExtension().lastPathComponent
        let ext = baseURL.pathExtension
        for index in 1...999 {
            let candidateName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidate = dir.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return dir.appendingPathComponent("\(UUID().uuidString)-\(filename)")
    }

    private func transition(_ newState: TransportConnectionState) {
        let changed: Bool = withLock {
            guard _state != newState else { return false }
            _state = newState
            return true
        }
        if changed {
            onStateChanged?(newState)
        }
    }

    private func emitLog(_ message: String) {
        logger.notice("\(message, privacy: .public)")
        onDiagnosticLog?(message)
    }

    private func withLock<T>(_ body: () -> T) -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return body()
    }
}
