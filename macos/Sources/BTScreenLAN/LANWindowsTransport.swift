import Foundation
import CryptoKit
import Network
import os
import BTScreenCore

// MARK: - LAN Windows Transport (Network.framework + CryptoKit)

/// Encrypted, zero-PKI LAN companion transport for Windows `btScreen-WinAgent` peers.
///
/// Implements `protocol/wire_v1.md`:
/// - `NWListener` advertising Bonjour `_btscreen._tcp` on TCP (`TCP_NODELAY = true`, keepalive enabled).
/// - 3-flight X25519 + HKDF-SHA256 + HMAC-SHA256 handshake with 6-digit pairing code (max 5 failed attempts
///   before automatic code rotation) and persistent 32-byte LTK storage in `UserDefaults`.
/// - Full-duplex ChaCha20-Poly1305 encrypted transport for sub-2ms HID input, edge warp sync,
///   heartbeats, bidirectional clipboard, and SHA-256 verified file transfer.
/// - Privacy: never logs keystrokes, clipboard text, or image/file contents.
public final class LANWindowsTransport: HIDTransport, @unchecked Sendable {

    // MARK: - Internal Peer Session Types

    private enum HandshakePhase {
        case awaitingClientHello
        case awaitingClientAuth(LANServerHandshake)
        case awaitingServerHello(LANClientHandshake, pairSecret: Data, host: String, port: UInt16)
        case established(LANCryptoSession)
    }

    private struct InboundClipboardBuffer {
        let mimeType: String
        let expectedBytes: UInt64
        var data: Data
    }

    private struct InboundFileTransfer {
        let offer: LANFileOfferPayload
        let tempURL: URL
        let finalFilename: String
        let handle: FileHandle
        var hasher: SHA256
        var receivedBytes: UInt64
    }

    private final class PeerConnection {
        let connectionID: ObjectIdentifier
        let connection: NWConnection
        var framer = LANRecordFramer()
        var phase: HandshakePhase
        var peerUUID: UUID?
        var deviceName: String
        var targetOS: TargetOperatingSystem = .windows
        var remoteDisplays: [RemoteDisplayDescriptor] = []
        let connectedAt = Date()
        var lastActivityUptime: TimeInterval = ProcessInfo.processInfo.systemUptime
        var inboundClipboards: [UUID: InboundClipboardBuffer] = [:]
        var inboundFiles: [UUID: InboundFileTransfer] = [:]

        init(connection: NWConnection, phase: HandshakePhase, defaultName: String = "Windows PC") {
            self.connectionID = ObjectIdentifier(connection)
            self.connection = connection
            self.phase = phase
            self.deviceName = defaultName
        }

        var peerIDString: String? {
            peerUUID?.uuidString
        }

        var session: LANCryptoSession? {
            if case .established(let s) = phase { return s }
            return nil
        }

        func cleanupOpenTransfers() {
            for (_, transfer) in inboundFiles {
                try? transfer.handle.close()
                try? FileManager.default.removeItem(at: transfer.tempURL)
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
    private static let inlineUTF8Threshold = 65_536          // 64 KiB
    private static let streamChunkSize = 64 * 1024           // 64 KiB
    private static let maxClipboardBytes: UInt64 = 32 * 1024 * 1024 // 32 MiB
    private static let maxFileBytes: UInt64 = 512 * 1024 * 1024     // 512 MiB
    private static let heartbeatIntervalSeconds: TimeInterval = 5.0
    private static let peerIdleTimeoutSeconds: TimeInterval = 25.0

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

    /// Fires when clipboard text or PNG image data is received from a Windows LAN peer.
    public var onRemoteClipboardReceived: ((_ deviceID: String, _ text: String?, _ pngData: Data?) -> Void)?

    /// Fires when a SHA-256 verified file transfer from a Windows LAN peer completes and is saved to disk.
    public var onRemoteFileReceived: ((_ deviceID: String, _ savedURL: URL) -> Void)?

    /// Currently active 6-digit pairing code displayed in the macOS UI.
    public var currentPairingCode: String {
        withLock { _currentPairingCode }
    }

    /// Actual TCP listening port once `NWListener` is bound (or configured target port before bind).
    public var listeningPort: UInt16 {
        withLock { _listeningPort }
    }

    /// Snapshot of currently authenticated LAN peers.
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

    // Queue-confined state
    private var listener: NWListener?
    private var heartbeatTimer: DispatchSourceTimer?
    private var connectionsByObjID: [ObjectIdentifier: PeerConnection] = [:]
    private var establishedByPeerID: [String: PeerConnection] = [:]
    private var connectedOrder: [String] = []
    private var targetSelection: HIDTargetSelection = .default
    private var failedPairingAttempts: Int = 0
    private var knownLTKs: [String: Data] = [:] // UUID string (uppercased) -> 32B LTK
    private var localDisplays: [RemoteDisplayDescriptor] = []
    private var outboundClipboards: [UUID: OutboundClipboardEntry] = [:]

    // MARK: - Init

    public init(
        deviceName: String = Host.current().localizedName ?? "btScreen",
        port: UInt16 = LANWireProtocolConstants.defaultPort,
        userDefaults: UserDefaults = .standard
    ) {
        self.userDefaults = userDefaults
        self._deviceName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "btScreen"
            : deviceName
        self._configuredPort = port
        self._listeningPort = port
        self._currentPairingCode = LANCryptoPrimitives.generatePairingCode()
        self.localDeviceID = Self.loadOrCreateLocalDeviceID(in: userDefaults)
        self.knownLTKs = Self.loadStoredLTKs(in: userDefaults)
    }

    deinit {
        heartbeatTimer?.cancel()
        listener?.cancel()
        for peer in connectionsByObjID.values {
            peer.cleanupOpenTransfers()
            peer.connection.cancel()
        }
    }

    // MARK: - Pairing & Configuration Controls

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

        createdListener.service = NWListener.Service(
            name: nameToAdvertise,
            type: LANWireProtocolConstants.bonjourServiceType
        )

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
            let peers = Array(self.connectionsByObjID.values)
            for peer in peers {
                peer.cleanupOpenTransfers()
                peer.connection.stateUpdateHandler = nil
                peer.connection.cancel()
            }
            self.connectionsByObjID.removeAll()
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
            self.connectionsByObjID[peer.connectionID] = peer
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

    // MARK: - HID Report Transmission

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

    // MARK: - Windows LAN High-Res Pointer, Edge Sync, Clipboard & File Transfer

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

    /// Announces or inlines a UTF-8 clipboard payload to `deviceID` (or the active primary LAN peer).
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
    public func sendClipboardPNG(_ pngData: Data, to deviceID: String? = nil) {
        guard !pngData.isEmpty, UInt64(pngData.count) <= Self.maxClipboardBytes else { return }
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else { return }
            let ticketUUID = UUID()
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

    /// Streams a local file to `deviceID` (or the active primary LAN peer) with SHA-256 verification.
    public func sendFile(at fileURL: URL, to deviceID: String? = nil) {
        queue.async { [weak self] in
            guard let self, let peer = self.resolveSinglePeerLocked(deviceID: deviceID) else {
                self?.emitLog("局域网发送文件失败：未找到已连接的 Windows 助手。")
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
                let transferID = UUID()
                let offer = LANFileOfferPayload(
                    transferID: transferID.uuidString,
                    filename: filename,
                    totalBytes: fileSize,
                    sha256Hex: sha256Hex
                )
                self.sendEncryptedFrame(.fileOffer(offer), to: peer)

                let handle = try FileHandle(forReadingFrom: fileURL)
                defer { try? handle.close() }

                var seq: UInt32 = 0
                var sentBytes: UInt64 = 0
                if fileSize == 0 {
                    let finalFrame = LANWireFrame.fileChunk(
                        transferID: transferID,
                        seq: 0,
                        isFinal: true,
                        data: Data()
                    )
                    self.sendEncryptedFrame(finalFrame, to: peer)
                } else {
                    while sentBytes < fileSize {
                        guard let chunk = try handle.read(upToCount: Self.streamChunkSize), !chunk.isEmpty else { break }
                        sentBytes += UInt64(chunk.count)
                        let isFinal = sentBytes >= fileSize
                        let frame = LANWireFrame.fileChunk(
                            transferID: transferID,
                            seq: seq,
                            isFinal: isFinal,
                            data: chunk
                        )
                        self.sendEncryptedFrame(frame, to: peer)
                        seq &+= 1
                    }
                }
            } catch {
                self.emitLog("局域网发送文件失败（\(filename)）：\(error.localizedDescription)")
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
        connectionsByObjID[peer.connectionID] = peer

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
        peer.connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self, weak peer] content, _, isComplete, error in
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

        case .established(let session):
            let frame = try session.openFrame(recordBody)
            handleEncryptedFrame(frame, from: peer)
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
            publishPeersSnapshotLocked()
            emitLog("已接收 \(peer.deviceName) 显示器拓扑（\(info.displays.count) 块屏幕）")

        case .heartbeatPing(let timestampMS):
            sendEncryptedFrame(.heartbeatPong(timestampMS: timestampMS), to: peer)

        case .heartbeatPong:
            break

        case .returnEdge(let edge, let normalizedRatio, _):
            onRemoteReturnEdge?(peerID, edge, Double(normalizedRatio))

        case .enterEdge, .keyboard, .pointer, .pointerHighRes, .consumer, .releaseAll:
            onRemoteInputEvent?(peerID, frame)

        case .clipboardTicket(let ticket):
            handleIncomingClipboardTicket(ticket, from: peer, peerID: peerID)

        case .clipboardPullRequest(let request):
            handleIncomingClipboardPullRequest(request, from: peer)

        case .clipboardChunk(let ticketID, _, let isFinal, let chunkData, _):
            handleIncomingClipboardChunk(ticketID: ticketID, isFinal: isFinal, data: chunkData, from: peer, peerID: peerID)

        case .clipboardAck:
            break

        case .fileOffer(let offer):
            handleIncomingFileOffer(offer, from: peer)

        case .fileChunk(let transferID, _, let isFinal, let chunkData, _):
            handleIncomingFileChunk(transferID: transferID, isFinal: isFinal, data: chunkData, from: peer, peerID: peerID)

        case .fileAck(let transferID, let status, _, _):
            if status != 0 {
                emitLog("远端文件接收返回异常状态（transfer=\(transferID.uuidString.prefix(8)), status=\(status)）")
            }

        case .endpointCandidates, .channelUpgrade:
            break

        case .clientHello, .serverHello, .clientAuth:
            break
        }
    }

    // MARK: - Clipboard & File Handlers (Queue-Confined)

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
        if ticket.mimeTypes.contains("image/png") {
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

        let total = entry.data.count
        var offset = 0
        var seq: UInt32 = 0
        if total == 0 {
            sendEncryptedFrame(.clipboardChunk(ticketID: ticketUUID, seq: 0, isFinal: true, data: Data()), to: peer)
            return
        }
        while offset < total {
            let end = min(offset + Self.streamChunkSize, total)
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
        from peer: PeerConnection,
        peerID: String
    ) {
        guard var buffer = peer.inboundClipboards[ticketID] else { return }
        if UInt64(buffer.data.count + data.count) > Self.maxClipboardBytes {
            peer.inboundClipboards.removeValue(forKey: ticketID)
            sendEncryptedFrame(.clipboardAck(ticketID: ticketID, status: 1), to: peer)
            return
        }
        buffer.data.append(data)
        if isFinal {
            peer.inboundClipboards.removeValue(forKey: ticketID)
            sendEncryptedFrame(.clipboardAck(ticketID: ticketID, status: 0), to: peer)
            if buffer.mimeType == "text/plain" {
                if let text = String(data: buffer.data, encoding: .utf8) {
                    onRemoteClipboardReceived?(peerID, text, nil)
                }
            } else if buffer.mimeType == "image/png" {
                onRemoteClipboardReceived?(peerID, nil, buffer.data)
            }
        } else {
            peer.inboundClipboards[ticketID] = buffer
        }
    }

    private func handleIncomingFileOffer(_ offer: LANFileOfferPayload, from peer: PeerConnection) {
        guard let transferUUID = UUID(uuidString: offer.transferID) else { return }
        let sanitized = Self.sanitizedFilename(offer.filename)
        guard !sanitized.isEmpty, offer.totalBytes <= Self.maxFileBytes else {
            sendEncryptedFrame(.fileAck(transferID: transferUUID, status: 1), to: peer)
            return
        }

        do {
            let destDir = Self.defaultDownloadDirectory()
            try FileManager.default.createDirectory(at: destDir, withIntermediateDirectories: true)
            let tempURL = destDir.appendingPathComponent(".btscreen-tmp-\(transferUUID.uuidString)")
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tempURL)
            peer.inboundFiles[transferUUID] = InboundFileTransfer(
                offer: offer,
                tempURL: tempURL,
                finalFilename: sanitized,
                handle: handle,
                hasher: SHA256(),
                receivedBytes: 0
            )
        } catch {
            emitLog("准备接收文件失败（\(sanitized)）：\(error.localizedDescription)")
            sendEncryptedFrame(.fileAck(transferID: transferUUID, status: 1), to: peer)
        }
    }

    private func handleIncomingFileChunk(
        transferID: UUID,
        isFinal: Bool,
        data: Data,
        from peer: PeerConnection,
        peerID: String
    ) {
        guard var transfer = peer.inboundFiles[transferID] else { return }
        let nextTotal = transfer.receivedBytes + UInt64(data.count)
        guard nextTotal <= Self.maxFileBytes, nextTotal <= transfer.offer.totalBytes else {
            try? transfer.handle.close()
            try? FileManager.default.removeItem(at: transfer.tempURL)
            peer.inboundFiles.removeValue(forKey: transferID)
            sendEncryptedFrame(.fileAck(transferID: transferID, status: 1), to: peer)
            return
        }

        if !data.isEmpty {
            do {
                try transfer.handle.write(contentsOf: data)
            } catch {
                try? transfer.handle.close()
                try? FileManager.default.removeItem(at: transfer.tempURL)
                peer.inboundFiles.removeValue(forKey: transferID)
                sendEncryptedFrame(.fileAck(transferID: transferID, status: 1), to: peer)
                emitLog("写入接收文件失败（\(transfer.finalFilename)）：\(error.localizedDescription)")
                return
            }
            transfer.hasher.update(data: data)
            transfer.receivedBytes = nextTotal
        }

        if isFinal {
            peer.inboundFiles.removeValue(forKey: transferID)
            try? transfer.handle.close()
            let digest = transfer.hasher.finalize()
            let actualHex = digest.map { String(format: "%02x", $0) }.joined()
            guard actualHex.caseInsensitiveCompare(transfer.offer.sha256Hex) == .orderedSame else {
                try? FileManager.default.removeItem(at: transfer.tempURL)
                sendEncryptedFrame(.fileAck(transferID: transferID, status: 2), to: peer)
                emitLog("文件 SHA-256 校验失败，已丢弃：\(transfer.finalFilename)")
                return
            }

            let destDir = Self.defaultDownloadDirectory()
            let finalURL = Self.uniqueDestinationURL(in: destDir, filename: transfer.finalFilename)
            do {
                try FileManager.default.moveItem(at: transfer.tempURL, to: finalURL)
                sendEncryptedFrame(.fileAck(transferID: transferID, status: 0), to: peer)
                onRemoteFileReceived?(peerID, finalURL)
            } catch {
                try? FileManager.default.removeItem(at: transfer.tempURL)
                sendEncryptedFrame(.fileAck(transferID: transferID, status: 1), to: peer)
                emitLog("保存接收文件失败：\(error.localizedDescription)")
            }
        } else {
            peer.inboundFiles[transferID] = transfer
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
        emitLog("Windows 局域网助手已连接：\(peer.deviceName)")
    }

    private func unregisterPeerLocked(_ peer: PeerConnection) {
        connectionsByObjID.removeValue(forKey: peer.connectionID)
        peer.cleanupOpenTransfers()
        if let peerID = peer.peerIDString, establishedByPeerID[peerID] === peer {
            establishedByPeerID.removeValue(forKey: peerID)
            connectedOrder.removeAll { $0 == peerID }
            publishPeersSnapshotLocked()
        }
    }

    private func closePeer(_ peer: PeerConnection, reason: String) {
        let wasEstablished = peer.peerIDString.flatMap { establishedByPeerID[$0] === peer ? true : nil } ?? false
        peer.connection.stateUpdateHandler = nil
        peer.connection.cancel()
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
                displayName: peer.deviceName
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
        if let deviceID, let exact = establishedByPeerID[deviceID] {
            return exact
        }
        if let primaryID = targetSelection.resolvedPrimaryID(among: connectedOrder) {
            return establishedByPeerID[primaryID]
        }
        return nil
    }

    private func sendLocalDeviceInfo(to peer: PeerConnection) {
        let info = LANDeviceInfoPayload(
            deviceID: localDeviceID.uuidString,
            name: withLock { _deviceName },
            os: "macos",
            protocolVersion: LANWireProtocolConstants.protocolVersion,
            displays: localDisplays
        )
        sendEncryptedFrame(.deviceInfo(info), to: peer)
    }

    private func sendEncryptedFrame(_ frame: LANWireFrame, to peer: PeerConnection) {
        guard let session = peer.session else { return }
        do {
            let framed = try session.sealFramed(frame)
            sendRawBytes(framed, on: peer)
        } catch {
            closePeer(peer, reason: "加密发送失败：\(error.localizedDescription)")
        }
    }

    private func sendPlaintextFrameAndClose(_ frame: LANWireFrame, on peer: PeerConnection, reason: String) throws {
        let raw = try frame.encode()
        let framed = try LANRecordFramer.frameRecord(raw)
        peer.connection.send(content: framed, completion: .contentProcessed { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            self.closePeer(peer, reason: reason)
        })
    }

    private func sendRawBytes(_ data: Data, on peer: PeerConnection) {
        peer.connection.send(content: data, completion: .contentProcessed { [weak self, weak peer] error in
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
            guard let chunk = try handle.read(upToCount: streamChunkSize), !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        let cleaned = URL(fileURLWithPath: raw.replacingOccurrences(of: "\\", with: "/")).lastPathComponent
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != ".", cleaned != ".." else { return "" }
        return cleaned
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
