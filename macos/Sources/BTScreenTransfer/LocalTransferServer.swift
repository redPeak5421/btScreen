import AppKit
import BTScreenCore
import Darwin
import Foundation
import Network
import SystemConfiguration
import UniformTypeIdentifiers

// MARK: - Shortcut & Transfer Public Types

/// Identifies one of the two companion Apple Shortcuts triggered via BLE HID Mouse Buttons 4 & 5.
public enum ShortcutKind: String, CaseIterable, Sendable {
    case fileDrop = "file"
    case clipboardPaste = "clip"

    public var shortcutDisplayName: String {
        switch self {
        case .fileDrop:
            return "btScreen收文件"
        case .clipboardPaste:
            return "btScreen跨机粘贴"
        }
    }

    public var resourceFileName: String {
        switch self {
        case .fileDrop:
            return "btscreen_file.shortcut"
        case .clipboardPaste:
            return "btscreen_clip.shortcut"
        }
    }

    public var mouseButtonHint: String {
        switch self {
        case .fileDrop:
            return "按钮 4"
        case .clipboardPaste:
            return "按钮 5"
        }
    }
}

/// Live lifecycle status of the local ephemeral transfer server.
public enum TransferStatus: Equatable, Sendable {
    case idle
    case readyWaitingPull(title: String, expiresAt: Date)
    case transferring(title: String, bytesSent: Int64, totalBytes: Int64)
    case completed(title: String)
    case failed(message: String)
}

/// Detailed metadata produced when staging a macOS pasteboard snapshot for cross-device paste.
public struct StagedPasteboardSummary: Equatable, Sendable {
    public let title: String
    public let totalBytes: Int64
    public let contentType: String
    public let plainASCIIFallback: String?
    public let offlineBase64Frame: String?
    public let imagePNGData: Data?
    public let originalFileURLs: [URL]

    public init(
        title: String,
        totalBytes: Int64,
        contentType: String,
        plainASCIIFallback: String?,
        offlineBase64Frame: String?,
        imagePNGData: Data? = nil,
        originalFileURLs: [URL] = []
    ) {
        self.title = title
        self.totalBytes = totalBytes
        self.contentType = contentType
        self.plainASCIIFallback = plainASCIIFallback
        self.offlineBase64Frame = offlineBase64Frame
        self.imagePNGData = imagePNGData
        self.originalFileURLs = originalFileURLs
    }
}

/// Errors thrown when staging payloads or starting the local transfer listener.
public enum LocalTransferServerError: LocalizedError, Sendable {
    case emptyFileList
    case fileNotFound(String)
    case archiveFailed(String)
    case emptyPasteboard
    case listenerStartFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyFileList:
            return "未选择任何待发送文件"
        case .fileNotFound(let name):
            return "找不到待发送文件：\(name)"
        case .archiveFailed(let reason):
            return "打包目录或多文件归档失败：\(reason)"
        case .emptyPasteboard:
            return "当前 Mac 剪贴板为空或不包含可传输内容"
        case .listenerStartFailed(let reason):
            return "无法启动局域网传输服务：\(reason)"
        }
    }
}

// MARK: - Internal Thread-Safe Primitives

private enum ListenerBindOutcome: Sendable {
    case bound(UInt16)
    case failed
}

private final class OnceResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?

    var value: T? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func setIfNil(_ newValue: T) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard stored == nil else { return false }
        stored = newValue
        return true
    }
}

// MARK: - LocalTransferServer

/// Ephemeral, token-authenticated local HTTP/1.1 streaming server powered purely by Apple `Network.framework`.
///
/// Privacy & Security Iron Rules:
/// - Never logs file contents, clipboard text, or image bytes.
/// - Every endpoint strictly requires `key=<pairKey>` (or `X-BTScreen-Key: <pairKey>`); mismatches immediately receive `403 Forbidden`.
/// - Staged files and clipboard snapshots auto-expire (阅后即焚) and clean up any temporary archives.
public final class LocalTransferServer: @unchecked Sendable {

    private static let streamChunkSize = 64 * 1024 // 64 KB
    private static let maxHTTPHeaderBytes = 16 * 1024 // 16 KB
    private static let repullGraceSeconds: TimeInterval = 15.0
    public static let maxPlainASCIIFallbackLength = 512
    public static let maxOfflineBase64UTF8Bytes = 500
    private static let bonjourHTTPServiceType = "_btscreen-http._tcp"

    private enum StagedPayload: Sendable {
        case file(url: URL, isTempArchive: Bool)
        case memory(data: Data)
    }

    private final class StagedTicket: @unchecked Sendable {
        let id = UUID()
        let title: String
        let filename: String
        let contentType: String
        let dispositionType: String
        let totalBytes: Int64
        let payload: StagedPayload
        let originalFileURLs: [URL]
        var expiresAt: Date
        var timer: DispatchSourceTimer?

        init(
            title: String,
            filename: String,
            contentType: String,
            dispositionType: String,
            totalBytes: Int64,
            payload: StagedPayload,
            originalFileURLs: [URL] = [],
            expiresAt: Date
        ) {
            self.title = title
            self.filename = filename
            self.contentType = contentType
            self.dispositionType = dispositionType
            self.totalBytes = totalBytes
            self.payload = payload
            self.originalFileURLs = originalFileURLs
            self.expiresAt = expiresAt
        }

        func cleanupTempFiles() {
            if case .file(let url, let isTempArchive) = payload, isTempArchive {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private let lifecycleLock = NSLock()
    private let stateLock = NSLock()
    private let listenerQueue = DispatchQueue(label: "com.btscreen.transfer.listener", qos: .userInitiated)
    private let connectionQueue = DispatchQueue(label: "com.btscreen.transfer.connection", qos: .userInitiated, attributes: .concurrent)
    private let timerQueue = DispatchQueue(label: "com.btscreen.transfer.timer", qos: .utility)

    private var preferredPort: UInt16
    private var pairKey: String
    private var listener: NWListener?
    private var boundPort: UInt16 = 0
    private var running: Bool = false
    private var currentStatus: TransferStatus = .idle

    private var fileTicket: StagedTicket?
    private var clipTicket: StagedTicket?
    private var activeConnections: [ObjectIdentifier: NWConnection] = [:]
    private var signedShortcutProvider: (@Sendable (ShortcutKind) -> Data?)?
    private var statusHandler: (@Sendable (TransferStatus) -> Void)?
    private var pullActivityHandler: (@Sendable (_ kind: ShortcutKind, _ method: String) -> Void)?

    public var onStatusChanged: (@Sendable (TransferStatus) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return statusHandler
        }
        set {
            stateLock.lock()
            statusHandler = newValue
            stateLock.unlock()
        }
    }

    /// Invoked immediately whenever an authenticated `HEAD` or `GET` request arrives on `/pull/file` or `/pull/clip`.
    public var onPullActivity: (@Sendable (_ kind: ShortcutKind, _ method: String) -> Void)? {
        get {
            stateLock.lock()
            defer { stateLock.unlock() }
            return pullActivityHandler
        }
        set {
            stateLock.lock()
            pullActivityHandler = newValue
            stateLock.unlock()
        }
    }

    public init(port: UInt16 = 58220, pairKey: String) {
        self.preferredPort = port
        self.pairKey = pairKey
    }

    deinit {
        stop()
    }

    // MARK: - Configuration & Lifecycle

    public func updateConfig(port: UInt16, pairKey: String) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        let shouldRestart: Bool = {
            stateLock.lock()
            defer { stateLock.unlock() }
            let portChanged = (self.preferredPort != port) && self.running
            self.preferredPort = port
            self.pairKey = pairKey
            return portChanged
        }()

        if shouldRestart {
            stopLocked()
            _ = try? startIfNeededLocked()
        }
    }

    public func setSignedShortcutProvider(_ provider: @escaping @Sendable (ShortcutKind) -> Data?) {
        stateLock.lock()
        self.signedShortcutProvider = provider
        stateLock.unlock()
    }

    public var actualPort: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running ? boundPort : 0
    }

    public var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running && listener != nil && boundPort > 0
    }

    /// Indicates whether the active `NWListener` has `includePeerToPeer` enabled (USB/P2P support).
    public var isPeerToPeerEnabled: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return running && (listener?.parameters.includePeerToPeer ?? false)
    }

    /// Original file URLs stored in the currently active (non-expired) file drop ticket,
    /// enabling the 1.5s AirDrop watchdog fallback to hand raw `[URL]` directly to AirDrop
    /// without forcing iOS to unzip a temporary archive.
    public var stagedOriginalFileURLs: [URL] {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let ticket = fileTicket, Date() < ticket.expiresAt else {
            return []
        }
        return ticket.originalFileURLs
    }

    /// PNG bytes of the currently staged clipboard ticket when the staged payload is an image.
    public var stagedClipboardPNGData: Data? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let ticket = clipTicket,
              Date() < ticket.expiresAt,
              ticket.contentType == "image/png",
              case .memory(let data) = ticket.payload else {
            return nil
        }
        return data
    }

    internal var stagedFileStreamURL: URL? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let ticket = fileTicket,
              case .file(let url, _) = ticket.payload else {
            return nil
        }
        return url
    }

    @discardableResult
    public func startIfNeeded() throws -> UInt16 {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return try startIfNeededLocked()
    }

    public func stop() {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        stopLocked()
    }

    private func startIfNeededLocked() throws -> UInt16 {
        stateLock.lock()
        if running, listener != nil, boundPort > 0 {
            let existingPort = boundPort
            stateLock.unlock()
            return existingPort
        }
        let targetPort = preferredPort
        stateLock.unlock()

        if targetPort > 0, let nwPort = NWEndpoint.Port(rawValue: targetPort) {
            if let (startedListener, resolvedPort) = tryBindListener(on: nwPort, advertiseBonjour: true) {
                installRunningListener(startedListener, port: resolvedPort)
                return resolvedPort
            }
        }

        if let (fallbackListener, resolvedPort) = tryBindListener(on: .any, advertiseBonjour: targetPort > 0) {
            installRunningListener(fallbackListener, port: resolvedPort)
            return resolvedPort
        }

        throw LocalTransferServerError.listenerStartFailed("端口绑定超时或被系统拒绝")
    }

    private func installRunningListener(_ newListener: NWListener, port: UInt16) {
        stateLock.lock()
        self.listener = newListener
        self.boundPort = port
        self.running = true
        stateLock.unlock()
    }

    private func tryBindListener(on endpointPort: NWEndpoint.Port, advertiseBonjour: Bool) -> (NWListener, UInt16)? {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.includePeerToPeer = true

        guard let candidate = try? NWListener(using: params, on: endpointPort) else {
            return nil
        }

        if advertiseBonjour {
            candidate.service = NWListener.Service(type: Self.bonjourHTTPServiceType)
        }

        let semaphore = DispatchSemaphore(value: 0)
        let outcome = OnceResultBox<ListenerBindOutcome>()

        candidate.stateUpdateHandler = { [weak self, weak candidate] state in
            switch state {
            case .ready:
                let assigned = candidate?.port?.rawValue ?? 0
                if assigned > 0 {
                    if outcome.setIfNil(.bound(assigned)) {
                        semaphore.signal()
                    }
                }
            case .failed:
                if outcome.setIfNil(.failed) {
                    semaphore.signal()
                }
                if let candidate {
                    self?.handleUnexpectedListenerFailure(candidate)
                }
            case .cancelled:
                if outcome.setIfNil(.failed) {
                    semaphore.signal()
                }
            default:
                break
            }
        }

        candidate.newConnectionHandler = { [weak self] connection in
            self?.handleIncomingConnection(connection)
        }

        candidate.start(queue: listenerQueue)

        let waitStatus = semaphore.wait(timeout: .now() + .seconds(2))
        if waitStatus == .timedOut {
            candidate.stateUpdateHandler = nil
            candidate.newConnectionHandler = nil
            candidate.cancel()
            return nil
        }

        if case .bound(let validPort) = outcome.value, validPort > 0 {
            return (candidate, validPort)
        }

        candidate.stateUpdateHandler = nil
        candidate.newConnectionHandler = nil
        candidate.cancel()
        return nil
    }

    private func handleUnexpectedListenerFailure(_ failedListener: NWListener) {
        stateLock.lock()
        guard let current = listener, current === failedListener else {
            stateLock.unlock()
            return
        }
        listener = nil
        boundPort = 0
        running = false
        stateLock.unlock()
        failedListener.cancel()
    }

    private func stopLocked() {
        let (oldListener, connectionsToCancel, oldFile, oldClip): (NWListener?, [NWConnection], StagedTicket?, StagedTicket?) = {
            stateLock.lock()
            defer { stateLock.unlock() }
            let l = listener
            let conns = Array(activeConnections.values)
            let f = fileTicket
            let c = clipTicket
            listener = nil
            boundPort = 0
            running = false
            currentStatus = .idle
            activeConnections.removeAll()
            fileTicket = nil
            clipTicket = nil
            return (l, conns, f, c)
        }()

        oldListener?.stateUpdateHandler = nil
        oldListener?.newConnectionHandler = nil
        oldListener?.cancel()

        for conn in connectionsToCancel {
            conn.cancel()
        }

        oldFile?.timer?.cancel()
        oldFile?.cleanupTempFiles()
        oldClip?.timer?.cancel()
        oldClip?.cleanupTempFiles()
    }

    // MARK: - Host & Endpoint Discovery

    public func bonjourHostName() -> String {
        if let rawHost = SCDynamicStoreCopyLocalHostName(nil) as String? {
            let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                return trimmed.hasSuffix(".local") ? trimmed : "\(trimmed).local"
            }
        }
        return lanIPv4Address() ?? "127.0.0.1"
    }

    public func lanIPv4Address() -> String? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return nil
        }
        defer { freeifaddrs(firstAddr) }

        var candidates: [(priority: Int, ip: String)] = []

        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }

            let ifName = String(cString: current.pointee.ifa_name)
            if ifName.hasPrefix("utun") || ifName.hasPrefix("awdl") || ifName.hasPrefix("llw") || ifName.hasPrefix("lo") {
                continue
            }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }

            let ip = String(cString: hostBuffer)
            if ip.hasPrefix("127.") || ip.hasPrefix("169.254.") {
                continue
            }

            let isPrivateLAN = Self.isPrivateIPv4(ip)
            let priority: Int
            if ifName == "en0" && isPrivateLAN {
                priority = 0
            } else if ifName == "en1" && isPrivateLAN {
                priority = 1
            } else if ifName.hasPrefix("en") && isPrivateLAN {
                priority = 2
            } else if ifName.hasPrefix("bridge") && isPrivateLAN {
                priority = 3
            } else if isPrivateLAN {
                priority = 4
            } else {
                priority = 5
            }

            candidates.append((priority, ip))
        }

        return candidates.sorted { $0.priority < $1.priority }.first?.ip
    }

    private static func isPrivateIPv4(_ ip: String) -> Bool {
        if ip.hasPrefix("192.168.") || ip.hasPrefix("10.") {
            return true
        }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        return false
    }

    /// Enumerates active, non-loopback USB/link-local addresses (`169.254.x.x` and `fe80::...%<iface>`)
    /// on `en*` and `bridge*` interfaces for `/setup` diagnostics without altering `lanIPv4Address()`.
    public func enumerateUSBAndLinkLocalAddresses() -> [String] {
        Self.filterUSBAndLinkLocalAddresses(from: NetworkCandidateEnumerator.collectLiveInterfaces())
    }

    /// Pure deterministic filter extracting active non-loopback `169.254.x.x` and `fe80::`
    /// link-local addresses on `en*` and `bridge*` interfaces.
    public static func filterUSBAndLinkLocalAddresses(from rawInterfaces: [RawNetworkInterfaceAddress]) -> [String] {
        struct Entry {
            let formatted: String
            let isBridge: Bool
            let isIPv6: Bool
            let interfaceName: String
        }

        var entries: [Entry] = []
        var seen = Set<String>()

        for raw in rawInterfaces {
            guard raw.isUp, raw.isRunning, !raw.isLoopback else { continue }
            let trimmedName = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else { continue }
            let lowerName = trimmedName.lowercased()
            guard lowerName.hasPrefix("en") || lowerName.hasPrefix("bridge") else { continue }
            if NetworkCandidateEnumerator.isDeniedInterfaceName(lowerName) { continue }

            let cleanIP = NetworkCandidateEnumerator.stripIPv6Zone(from: raw.ip)
            guard !cleanIP.isEmpty else { continue }

            let formatted: String
            if raw.isIPv6 {
                guard NetworkCandidateEnumerator.isIPv6LinkLocal(cleanIP) else { continue }
                formatted = "\(cleanIP)%\(trimmedName)"
            } else {
                guard cleanIP.hasPrefix("169.254.") else { continue }
                formatted = cleanIP
            }

            let dedupeKey = formatted.lowercased()
            guard seen.insert(dedupeKey).inserted else { continue }
            entries.append(
                Entry(
                    formatted: formatted,
                    isBridge: lowerName.hasPrefix("bridge"),
                    isIPv6: raw.isIPv6,
                    interfaceName: lowerName
                )
            )
        }

        entries.sort { lhs, rhs in
            if lhs.isBridge != rhs.isBridge {
                return lhs.isBridge && !rhs.isBridge
            }
            if lhs.isIPv6 != rhs.isIPv6 {
                return lhs.isIPv6 && !rhs.isIPv6
            }
            if lhs.interfaceName != rhs.interfaceName {
                return lhs.interfaceName < rhs.interfaceName
            }
            return lhs.formatted < rhs.formatted
        }

        return entries.map(\.formatted)
    }

    public func endpointURLString(for kind: ShortcutKind, useIPAddress: Bool = true) -> String {
        let (port, key) = snapshotPortAndKey()
        let host = useIPAddress ? (lanIPv4Address() ?? bonjourHostName()) : bonjourHostName()
        let encodedKey = Self.percentEncodeQueryValue(key)
        return "http://\(host):\(port)/pull/\(kind.rawValue)?key=\(encodedKey)"
    }

    public func setupPageURLString(useIPAddress: Bool = true) -> String {
        let (port, key) = snapshotPortAndKey()
        let host = useIPAddress ? (lanIPv4Address() ?? bonjourHostName()) : bonjourHostName()
        let encodedKey = Self.percentEncodeQueryValue(key)
        return "http://\(host):\(port)/setup?key=\(encodedKey)"
    }

    /// Preferred `.local` Bonjour endpoint URL (`http://<Mac>.local:<port>/pull/<kind>?key=...`)
    /// so iOS Shortcuts work across Wi-Fi IP changes and USB charging cable (`fe80::`) links while iPhone stays on 5G.
    public func preferredShortcutEndpointURLString(for kind: ShortcutKind) -> String {
        endpointURLString(for: kind, useIPAddress: false)
    }

    /// Preferred `.local` Bonjour setup guide URL (`http://<Mac>.local:<port>/setup?key=...`).
    public func preferredSetupPageURLString() -> String {
        setupPageURLString(useIPAddress: false)
    }

    private func snapshotPortAndKey() -> (port: UInt16, key: String) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let resolvedPort: UInt16
        if running && boundPort > 0 {
            resolvedPort = boundPort
        } else if preferredPort > 0 {
            resolvedPort = preferredPort
        } else {
            resolvedPort = 58220
        }
        return (resolvedPort, pairKey)
    }

    // MARK: - Staging Files & Pasteboard

    public func stageFiles(_ fileURLs: [URL], ttlSeconds: TimeInterval = 90) throws -> (title: String, totalBytes: Int64) {
        guard !fileURLs.isEmpty else {
            throw LocalTransferServerError.emptyFileList
        }

        _ = try startIfNeeded()

        let prepared = try Self.prepareFilePayload(from: fileURLs)
        let expiresAt = Date().addingTimeInterval(max(1, ttlSeconds))

        let ticket = StagedTicket(
            title: prepared.title,
            filename: prepared.filename,
            contentType: prepared.contentType,
            dispositionType: "attachment",
            totalBytes: prepared.totalBytes,
            payload: .file(url: prepared.streamURL, isTempArchive: prepared.isTempArchive),
            originalFileURLs: fileURLs,
            expiresAt: expiresAt
        )

        installTicket(ticket, for: .fileDrop, ttlSeconds: max(1, ttlSeconds))
        emitStatus(.readyWaitingPull(title: prepared.title, expiresAt: expiresAt))
        return (title: prepared.title, totalBytes: prepared.totalBytes)
    }

    public func stageCurrentPasteboard(ttlSeconds: TimeInterval = 60) throws -> (title: String, totalBytes: Int64, plainASCIIFallback: String?) {
        let detail = try stageCurrentPasteboardDetailed(ttlSeconds: ttlSeconds)
        return (
            title: detail.title,
            totalBytes: detail.totalBytes,
            plainASCIIFallback: detail.plainASCIIFallback
        )
    }

    /// Captures and stages the current macOS pasteboard with expanded 512-char ASCII fallback,
    /// `BTS1:<Base64>:<CRC16>` offline clipboard frame (when UTF-8 payload <= 500 bytes),
    /// and raw PNG / file metadata for watchdog fallback handoff.
    public func stageCurrentPasteboardDetailed(ttlSeconds: TimeInterval = 60) throws -> StagedPasteboardSummary {
        _ = try startIfNeeded()
        let snapshot = try Self.capturePasteboardSnapshot()
        return installClipboardSnapshot(snapshot, ttlSeconds: ttlSeconds)
    }

    /// Directly stages UTF-8 clipboard text (for offline/testable flows without mutating `NSPasteboard.general`).
    public func stageClipboardText(_ text: String, ttlSeconds: TimeInterval = 60) throws -> StagedPasteboardSummary {
        guard !text.isEmpty else {
            throw LocalTransferServerError.emptyPasteboard
        }
        _ = try startIfNeeded()
        let snapshot = Self.buildTextPasteboardSnapshot(text)
        return installClipboardSnapshot(snapshot, ttlSeconds: ttlSeconds)
    }

    /// Directly stages PNG clipboard bytes (for offline/testable flows without mutating `NSPasteboard.general`).
    public func stageClipboardPNG(_ pngData: Data, ttlSeconds: TimeInterval = 60) throws -> StagedPasteboardSummary {
        guard !pngData.isEmpty else {
            throw LocalTransferServerError.emptyPasteboard
        }
        _ = try startIfNeeded()
        let snapshot = Self.buildPNGPasteboardSnapshot(pngData)
        return installClipboardSnapshot(snapshot, ttlSeconds: ttlSeconds)
    }

    /// Immediately cancels a staged ticket's expiry timer, clears it from the server, deletes any
    /// temporary `.zip` archive (leaving original user files untouched), and resets status to `.idle`
    /// if the server was still waiting for that ticket to be pulled.
    public func cancelStagedTicket(for kind: ShortcutKind) {
        let (removed, shouldResetToIdle): (StagedTicket?, Bool) = {
            stateLock.lock()
            defer { stateLock.unlock() }
            let existing: StagedTicket?
            switch kind {
            case .fileDrop:
                existing = fileTicket
                fileTicket = nil
            case .clipboardPaste:
                existing = clipTicket
                clipTicket = nil
            }
            guard let existing else {
                return (nil, false)
            }
            let wasWaitingOnThisTicket: Bool
            if case .readyWaitingPull(let waitingTitle, _) = currentStatus, waitingTitle == existing.title {
                wasWaitingOnThisTicket = true
            } else {
                wasWaitingOnThisTicket = false
            }
            return (existing, wasWaitingOnThisTicket)
        }()

        guard let removed else { return }
        removed.timer?.cancel()
        removed.cleanupTempFiles()
        if shouldResetToIdle {
            emitStatus(.idle)
        }
    }

    /// Sanitizes short pure-ASCII text for direct BLE HID typing:
    /// - Returns `nil` if any scalar is non-ASCII (`> 0x7F`).
    /// - Preserves printable ASCII (`0x20...0x7E`), `\n` (`0x0A`), and `\t` (`0x09`).
    /// - Strips other ASCII control characters (`0x00..<0x20` except `\t`/`\n`, plus `0x7F`).
    /// - Returns `nil` if the cleaned result is empty or exceeds `maxLength` (default `512`).
    public static func sanitizePlainASCIIFallback(
        _ text: String,
        maxLength: Int = maxPlainASCIIFallbackLength
    ) -> String? {
        guard maxLength > 0, !text.isEmpty else {
            return nil
        }

        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(text.unicodeScalars.count, maxLength))

        for scalar in text.unicodeScalars {
            let value = scalar.value
            if value > 0x7F {
                return nil
            }
            if (value >= 0x20 && value <= 0x7E) || value == 0x0A || value == 0x09 {
                scalars.append(scalar)
                if scalars.count > maxLength {
                    return nil
                }
            }
        }

        guard !scalars.isEmpty else {
            return nil
        }
        return String(scalars)
    }

    private func installClipboardSnapshot(_ snapshot: PasteboardSnapshot, ttlSeconds: TimeInterval) -> StagedPasteboardSummary {
        let effectiveTTL = max(1, ttlSeconds)
        let expiresAt = Date().addingTimeInterval(effectiveTTL)

        let ticket = StagedTicket(
            title: snapshot.title,
            filename: snapshot.filename,
            contentType: snapshot.contentType,
            dispositionType: snapshot.dispositionType,
            totalBytes: snapshot.totalBytes,
            payload: snapshot.payload,
            originalFileURLs: snapshot.originalFileURLs,
            expiresAt: expiresAt
        )

        installTicket(ticket, for: .clipboardPaste, ttlSeconds: effectiveTTL)
        emitStatus(.readyWaitingPull(title: snapshot.title, expiresAt: expiresAt))
        return StagedPasteboardSummary(
            title: snapshot.title,
            totalBytes: snapshot.totalBytes,
            contentType: snapshot.contentType,
            plainASCIIFallback: snapshot.plainASCIIFallback,
            offlineBase64Frame: snapshot.offlineBase64Frame,
            imagePNGData: snapshot.imagePNGData,
            originalFileURLs: snapshot.originalFileURLs
        )
    }

    private func installTicket(_ newTicket: StagedTicket, for kind: ShortcutKind, ttlSeconds: TimeInterval) {
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        let ticketID = newTicket.id
        timer.schedule(deadline: .now() + ttlSeconds)
        timer.setEventHandler { [weak self] in
            self?.expireTicket(id: ticketID, kind: kind)
        }
        newTicket.timer = timer

        let previousTicket: StagedTicket? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            switch kind {
            case .fileDrop:
                let prev = fileTicket
                fileTicket = newTicket
                return prev
            case .clipboardPaste:
                let prev = clipTicket
                clipTicket = newTicket
                return prev
            }
        }()

        previousTicket?.timer?.cancel()
        previousTicket?.cleanupTempFiles()
        timer.resume()
    }

    private func rescheduleTicketGracePeriod(id ticketID: UUID, kind: ShortcutKind, graceSeconds: TimeInterval) {
        stateLock.lock()
        let target: StagedTicket?
        switch kind {
        case .fileDrop:
            target = (fileTicket?.id == ticketID) ? fileTicket : nil
        case .clipboardPaste:
            target = (clipTicket?.id == ticketID) ? clipTicket : nil
        }

        guard let ticket = target else {
            stateLock.unlock()
            return
        }

        let now = Date()
        let remaining = ticket.expiresAt.timeIntervalSince(now)
        guard remaining > 0 else {
            stateLock.unlock()
            expireTicket(id: ticketID, kind: kind)
            return
        }

        let effectiveDelay = min(remaining, graceSeconds)
        ticket.expiresAt = now.addingTimeInterval(effectiveDelay)
        let oldTimer = ticket.timer

        let newTimer = DispatchSource.makeTimerSource(queue: timerQueue)
        newTimer.schedule(deadline: .now() + effectiveDelay)
        newTimer.setEventHandler { [weak self] in
            self?.expireTicket(id: ticketID, kind: kind)
        }
        ticket.timer = newTimer
        stateLock.unlock()

        oldTimer?.cancel()
        newTimer.resume()
    }

    private func expireTicket(id ticketID: UUID, kind: ShortcutKind) {
        let removed: StagedTicket? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            switch kind {
            case .fileDrop:
                guard fileTicket?.id == ticketID else { return nil }
                let old = fileTicket
                fileTicket = nil
                return old
            case .clipboardPaste:
                guard clipTicket?.id == ticketID else { return nil }
                let old = clipTicket
                clipTicket = nil
                return old
            }
        }()

        guard let removed else { return }
        removed.timer?.cancel()
        removed.cleanupTempFiles()
    }

    private func emitStatus(_ status: TransferStatus) {
        let callback: (@Sendable (TransferStatus) -> Void)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            currentStatus = status
            return statusHandler
        }()
        callback?(status)
    }

    private func emitPullActivity(kind: ShortcutKind, method: String) {
        let callback: (@Sendable (_ kind: ShortcutKind, _ method: String) -> Void)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return pullActivityHandler
        }()
        callback?(kind, method)
    }

    // MARK: - File & Pasteboard Preparation Helpers

    private struct PreparedFilePayload {
        let streamURL: URL
        let title: String
        let filename: String
        let contentType: String
        let totalBytes: Int64
        let isTempArchive: Bool
    }

    private static func prepareFilePayload(from fileURLs: [URL]) throws -> PreparedFilePayload {
        let fm = FileManager.default
        for url in fileURLs {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else {
                throw LocalTransferServerError.fileNotFound(url.lastPathComponent)
            }
        }

        if fileURLs.count == 1 {
            let singleURL = fileURLs[0]
            var isDir: ObjCBool = false
            _ = fm.fileExists(atPath: singleURL.path, isDirectory: &isDir)

            if !isDir.boolValue {
                let attrs = try fm.attributesOfItem(atPath: singleURL.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let filename = singleURL.lastPathComponent
                let mime = mimeType(forFilename: filename)
                return PreparedFilePayload(
                    streamURL: singleURL,
                    title: filename,
                    filename: filename,
                    contentType: mime,
                    totalBytes: size,
                    isTempArchive: false
                )
            } else {
                let zipURL = URL(fileURLWithPath: "/tmp/btscreen-drop-\(UUID().uuidString).zip")
                try runDittoZip(sourceURL: singleURL, destinationZipURL: zipURL, keepParent: true)
                let attrs = try fm.attributesOfItem(atPath: zipURL.path)
                let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
                let archiveName = "\(singleURL.lastPathComponent).zip"
                return PreparedFilePayload(
                    streamURL: zipURL,
                    title: archiveName,
                    filename: archiveName,
                    contentType: "application/zip",
                    totalBytes: size,
                    isTempArchive: true
                )
            }
        } else {
            let stagingDir = URL(fileURLWithPath: "/tmp/btscreen-stage-\(UUID().uuidString)", isDirectory: true)
            let zipURL = URL(fileURLWithPath: "/tmp/btscreen-drop-\(UUID().uuidString).zip")
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: stagingDir) }

            for (idx, srcURL) in fileURLs.enumerated() {
                var destName = srcURL.lastPathComponent
                var destURL = stagingDir.appendingPathComponent(destName)
                if fm.fileExists(atPath: destURL.path) {
                    let ext = srcURL.pathExtension
                    let stem = srcURL.deletingPathExtension().lastPathComponent
                    destName = ext.isEmpty ? "\(stem)-\(idx + 1)" : "\(stem)-\(idx + 1).\(ext)"
                    destURL = stagingDir.appendingPathComponent(destName)
                }
                do {
                    try fm.linkItem(at: srcURL, to: destURL)
                } catch {
                    try fm.copyItem(at: srcURL, to: destURL)
                }
            }

            try runDittoZip(sourceURL: stagingDir, destinationZipURL: zipURL, keepParent: false)
            let attrs = try fm.attributesOfItem(atPath: zipURL.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let title = "\(fileURLs[0].lastPathComponent) 等 \(fileURLs.count) 个文件"
            let archiveName = "btscreen-\(fileURLs.count)files.zip"
            return PreparedFilePayload(
                streamURL: zipURL,
                title: title,
                filename: archiveName,
                contentType: "application/zip",
                totalBytes: size,
                isTempArchive: true
            )
        }
    }

    private static func runDittoZip(sourceURL: URL, destinationZipURL: URL, keepParent: Bool) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        var args = ["-c", "-k", "--sequesterRsrc"]
        if keepParent {
            args.append("--keepParent")
        }
        args.append(sourceURL.path)
        args.append(destinationZipURL.path)
        process.arguments = args
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            try? FileManager.default.removeItem(at: destinationZipURL)
            throw LocalTransferServerError.archiveFailed(error.localizedDescription)
        }

        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: destinationZipURL.path) else {
            try? FileManager.default.removeItem(at: destinationZipURL)
            throw LocalTransferServerError.archiveFailed("ditto 退出码 \(process.terminationStatus)")
        }
    }

    private struct PasteboardSnapshot {
        let title: String
        let filename: String
        let contentType: String
        let dispositionType: String
        let totalBytes: Int64
        let payload: StagedPayload
        let plainASCIIFallback: String?
        let offlineBase64Frame: String?
        let imagePNGData: Data?
        let originalFileURLs: [URL]
    }

    private enum RawPasteboardCapture {
        case fileURLs([URL])
        case pngData(Data)
        case text(String)
        case empty
    }

    private static func buildPNGPasteboardSnapshot(_ pngBytes: Data) -> PasteboardSnapshot {
        let filename = "Mac剪贴板图片.png"
        return PasteboardSnapshot(
            title: filename,
            filename: filename,
            contentType: "image/png",
            dispositionType: "inline",
            totalBytes: Int64(pngBytes.count),
            payload: .memory(data: pngBytes),
            plainASCIIFallback: nil,
            offlineBase64Frame: nil,
            imagePNGData: pngBytes,
            originalFileURLs: []
        )
    }

    private static func buildTextPasteboardSnapshot(_ string: String) -> PasteboardSnapshot {
        let utf8Data = Data(string.utf8)
        let asciiFallback = sanitizePlainASCIIFallback(string, maxLength: maxPlainASCIIFallbackLength)
        let offlineFrame = ShortcutProvisioner.encodeOfflineClipboardFrame(
            string,
            maxUTF8Bytes: maxOfflineBase64UTF8Bytes
        )
        return PasteboardSnapshot(
            title: "Mac 剪贴板文本（\(utf8Data.count) 字节）",
            filename: "clipboard.txt",
            contentType: "text/plain; charset=utf-8",
            dispositionType: "inline",
            totalBytes: Int64(utf8Data.count),
            payload: .memory(data: utf8Data),
            plainASCIIFallback: asciiFallback,
            offlineBase64Frame: offlineFrame,
            imagePNGData: nil,
            originalFileURLs: []
        )
    }

    private static func capturePasteboardSnapshot() throws -> PasteboardSnapshot {
        let rawCapture: RawPasteboardCapture = {
            if Thread.isMainThread {
                return readGeneralPasteboardOnMain()
            } else {
                return DispatchQueue.main.sync {
                    readGeneralPasteboardOnMain()
                }
            }
        }()

        switch rawCapture {
        case .fileURLs(let urls):
            let filePayload = try prepareFilePayload(from: urls)
            return PasteboardSnapshot(
                title: filePayload.title,
                filename: filePayload.filename,
                contentType: filePayload.contentType,
                dispositionType: "attachment",
                totalBytes: filePayload.totalBytes,
                payload: .file(url: filePayload.streamURL, isTempArchive: filePayload.isTempArchive),
                plainASCIIFallback: nil,
                offlineBase64Frame: nil,
                imagePNGData: nil,
                originalFileURLs: urls
            )

        case .pngData(let pngBytes):
            return buildPNGPasteboardSnapshot(pngBytes)

        case .text(let string):
            return buildTextPasteboardSnapshot(string)

        case .empty:
            throw LocalTransferServerError.emptyPasteboard
        }
    }

    private static func readGeneralPasteboardOnMain() -> RawPasteboardCapture {
        let pb = NSPasteboard.general

        // 1. Check file URLs on pasteboard first
        if let urls = pb.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] {
            let validFiles = urls.filter { $0.isFileURL && FileManager.default.fileExists(atPath: $0.path) }
            if !validFiles.isEmpty {
                return .fileURLs(validFiles)
            }
        }

        // 2. Check PNG / TIFF / NSImage on pasteboard
        if let directPNG = pb.data(forType: .png), !directPNG.isEmpty {
            return .pngData(directPNG)
        }
        if let tiffData = pb.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]),
           !pngData.isEmpty {
            return .pngData(pngData)
        }
        if let images = pb.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage],
           let firstImage = images.first,
           let tiffData = firstImage.tiffRepresentation,
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]),
           !pngData.isEmpty {
            return .pngData(pngData)
        }

        // 3. Check UTF-8 string
        if let text = pb.string(forType: .string), !text.isEmpty {
            return .text(text)
        }

        return .empty
    }

    private static func mimeType(forFilename filename: String) -> String {
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let utType = UTType(filenameExtension: ext), let mime = utType.preferredMIMEType {
            return mime
        }
        return "application/octet-stream"
    }

    // MARK: - HTTP Connection Handling

    private struct ParsedHTTPRequest {
        let method: String
        let path: String
        let queryItems: [URLQueryItem]
        let headers: [String: String]
    }

    private func handleIncomingConnection(_ connection: NWConnection) {
        let connID = ObjectIdentifier(connection)
        stateLock.lock()
        activeConnections[connID] = connection
        stateLock.unlock()

        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                if let connection {
                    self?.unregisterConnection(connection)
                }
            default:
                break
            }
        }

        connection.start(queue: connectionQueue)
        receiveHTTPHeader(on: connection, accumulated: Data())
    }

    private func unregisterConnection(_ connection: NWConnection) {
        let connID = ObjectIdentifier(connection)
        stateLock.lock()
        activeConnections.removeValue(forKey: connID)
        stateLock.unlock()
    }

    private func closeConnection(_ connection: NWConnection) {
        unregisterConnection(connection)
        connection.cancel()
    }

    /// Allows the kernel TCP stack to complete its graceful FIN/ACK flush before cancelling the descriptor,
    /// preventing premature TCP RST packets that cause Safari / Chrome to render a blank page over Wi-Fi.
    private func gracefulCloseConnection(_ connection: NWConnection, delayMs: Int = 1200) {
        connectionQueue.asyncAfter(deadline: .now() + .milliseconds(delayMs)) { [weak self] in
            self?.closeConnection(connection)
        }
    }

    private func receiveHTTPHeader(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            if error != nil {
                self.closeConnection(connection)
                return
            }

            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            if let headerEndRange = Self.findHeaderTerminator(in: buffer) {
                let headerData = buffer.subdata(in: 0..<headerEndRange.lowerBound)
                guard let request = Self.parseHTTPRequest(from: headerData) else {
                    self.sendSimpleResponse(
                        on: connection,
                        statusLine: "HTTP/1.1 400 Bad Request",
                        contentType: "text/plain; charset=utf-8",
                        body: Data("400 Bad Request".utf8),
                        isHead: false
                    )
                    return
                }
                self.routeRequest(request, on: connection)
                return
            }

            if buffer.count > Self.maxHTTPHeaderBytes || isComplete {
                self.sendSimpleResponse(
                    on: connection,
                    statusLine: "HTTP/1.1 400 Bad Request",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("400 Header Too Large or Incomplete".utf8),
                    isHead: false
                )
                return
            }

            self.receiveHTTPHeader(on: connection, accumulated: buffer)
        }
    }

    private static func findHeaderTerminator(in data: Data) -> Range<Data.Index>? {
        let crlfcrlf = Data([0x0D, 0x0A, 0x0D, 0x0A])
        if let range = data.range(of: crlfcrlf) {
            return range
        }
        let lflf = Data([0x0A, 0x0A])
        return data.range(of: lflf)
    }

    private static func parseHTTPRequest(from headerData: Data) -> ParsedHTTPRequest? {
        guard let rawText = String(data: headerData, encoding: .utf8)
                ?? String(data: headerData, encoding: .isoLatin1) else {
            return nil
        }

        let lines = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first, !requestLine.isEmpty else { return nil }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty, let colonIdx = line.firstIndex(of: ":") else { continue }
            let name = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let components = URLComponents(string: rawTarget)
        let path = components?.path.isEmpty == false ? components!.path : rawTarget
        let queryItems = components?.queryItems ?? []

        return ParsedHTTPRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            headers: headers
        )
    }

    private func routeRequest(_ request: ParsedHTTPRequest, on connection: NWConnection) {
        let isHead = (request.method == "HEAD")
        guard request.method == "GET" || isHead else {
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 405 Method Not Allowed",
                contentType: "text/plain; charset=utf-8",
                body: Data("405 Method Not Allowed".utf8),
                isHead: isHead
            )
            return
        }

        // Strict token verification on EVERY endpoint
        let expectedKey: String = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return pairKey
        }()

        let queryKey = request.queryItems.first(where: { $0.name == "key" })?.value
        let headerKey = request.headers["x-btscreen-key"]
        let providedKey = queryKey ?? headerKey

        guard !expectedKey.isEmpty,
              let providedKey,
              Self.constantTimeEquals(providedKey, expectedKey) else {
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 403 Forbidden",
                contentType: "text/plain; charset=utf-8",
                body: Data("403 Forbidden".utf8),
                isHead: isHead
            )
            return
        }

        switch request.path {
        case "/pull/file":
            emitPullActivity(kind: .fileDrop, method: request.method)
            handlePullFile(request: request, key: expectedKey, isHead: isHead, on: connection)
        case "/pull/clip":
            emitPullActivity(kind: .clipboardPaste, method: request.method)
            handlePullClip(request: request, key: expectedKey, isHead: isHead, on: connection)
        case "/shortcut/file.shortcut":
            handleShortcutDownload(kind: .fileDrop, key: expectedKey, isHead: isHead, on: connection)
        case "/shortcut/clip.shortcut":
            handleShortcutDownload(kind: .clipboardPaste, key: expectedKey, isHead: isHead, on: connection)
        case "/setup", "/":
            handleSetupPage(request: request, key: expectedKey, isHead: isHead, on: connection)
        default:
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 404 Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("404 Not Found".utf8),
                isHead: isHead
            )
        }
    }

    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count {
            diff |= (a[i] ^ b[i])
        }
        return diff == 0
    }

    private static func isInteractiveBrowserHTMLRequest(_ request: ParsedHTTPRequest) -> Bool {
        if request.queryItems.contains(where: { $0.name == "raw" && $0.value == "1" }) {
            return false
        }
        guard let accept = request.headers["accept"]?.lowercased() else {
            return false
        }
        return accept.contains("text/html")
    }

    private func handlePullFile(request: ParsedHTTPRequest, key: String, isHead: Bool, on connection: NWConnection) {
        let activeTicket: StagedTicket? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard let t = fileTicket, Date() < t.expiresAt else { return nil }
            return t
        }()

        let isBrowser = Self.isInteractiveBrowserHTMLRequest(request)

        guard let ticket = activeTicket else {
            if isBrowser {
                let html = Self.buildBrowserEndpointStatusHTML(
                    title: "收文件接口连通正常",
                    badge: "服务在线 · 当前暂无待接收文件",
                    detail: "此地址专供 iPhone 快捷指令「btScreen收文件」自动拉取文件。当您在 Mac 端拖入文件后，这里会自动提供待传文件流。",
                    key: key,
                    rawDownloadHref: nil
                )
                sendSimpleResponse(
                    on: connection,
                    statusLine: "HTTP/1.1 200 OK",
                    contentType: "text/html; charset=utf-8",
                    body: Data(html.utf8),
                    isHead: isHead
                )
                return
            }
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 404 Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("暂无待接收文件或链接已过期".utf8),
                isHead: isHead
            )
            return
        }

        if isBrowser {
            let encodedKey = Self.percentEncodeQueryValue(key)
            let html = Self.buildBrowserEndpointStatusHTML(
                title: "待接收文件已就绪：\(ticket.title)",
                badge: "服务在线 · 文件待拉取",
                detail: "大小：\(ticket.totalBytes) 字节。手机触发侧键快捷指令会自动高速拉取，您也可以点击下方按钮直接在浏览器下载验证。",
                key: key,
                rawDownloadHref: "/pull/file?key=\(encodedKey)&raw=1"
            )
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8),
                isHead: isHead
            )
            return
        }

        streamTicket(ticket, kind: .fileDrop, isStagedTicket: true, isHead: isHead, on: connection)
    }

    private func handlePullClip(request: ParsedHTTPRequest, key: String, isHead: Bool, on connection: NWConnection) {
        if Self.isInteractiveBrowserHTMLRequest(request) {
            let encodedKey = Self.percentEncodeQueryValue(key)
            let html = Self.buildBrowserEndpointStatusHTML(
                title: "跨机粘贴接口连通正常",
                badge: "服务在线 · 剪贴板通道就绪",
                detail: "此地址专供 iPhone 快捷指令「btScreen跨机粘贴」调用。配置完成后，在接管手机时按 Mac 的 ⌘+⇧+V 即可自动同步 Mac 剪贴板（文字/截图）并粘贴。",
                key: key,
                rawDownloadHref: "/pull/clip?key=\(encodedKey)&raw=1"
            )
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8),
                isHead: isHead
            )
            return
        }

        let stagedTicket: StagedTicket? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            guard let t = clipTicket, Date() < t.expiresAt else { return nil }
            return t
        }()

        if let ticket = stagedTicket {
            streamTicket(ticket, kind: .clipboardPaste, isStagedTicket: true, isHead: isHead, on: connection)
            return
        }

        // Live pasteboard snapshot fallback if none explicitly staged
        do {
            let liveSnapshot = try Self.capturePasteboardSnapshot()
            let transientTicket = StagedTicket(
                title: liveSnapshot.title,
                filename: liveSnapshot.filename,
                contentType: liveSnapshot.contentType,
                dispositionType: liveSnapshot.dispositionType,
                totalBytes: liveSnapshot.totalBytes,
                payload: liveSnapshot.payload,
                expiresAt: Date().addingTimeInterval(Self.repullGraceSeconds)
            )
            streamTicket(transientTicket, kind: .clipboardPaste, isStagedTicket: false, isHead: isHead, on: connection)
        } catch {
            sendSimpleResponse(
                on: connection,
                statusLine: "HTTP/1.1 404 Not Found",
                contentType: "text/plain; charset=utf-8",
                body: Data("当前剪贴板为空".utf8),
                isHead: isHead
            )
        }
    }

    private func handleShortcutDownload(kind: ShortcutKind, key: String, isHead: Bool, on connection: NWConnection) {
        let provider: (@Sendable (ShortcutKind) -> Data?)? = {
            stateLock.lock()
            defer { stateLock.unlock() }
            return signedShortcutProvider
        }()

        guard let data = provider?(kind), !data.isEmpty else {
            let redirectLocation = "/setup?key=\(Self.percentEncodeQueryValue(key))&manual=1#manual-guide"
            let redirectHeaders = [
                "HTTP/1.1 302 Found",
                "Location: \(redirectLocation)",
                "Content-Length: 0",
                "Cache-Control: no-store",
                "Connection: close",
                "",
                ""
            ].joined(separator: "\r\n")
            connection.send(content: Data(redirectHeaders.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.gracefulCloseConnection(connection)
            })
            return
        }

        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: application/octet-stream",
            "Content-Length: \(data.count)",
            "Content-Disposition: attachment; filename=\"\(kind.resourceFileName)\"",
            "Cache-Control: no-store",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        let headerData = Data(headers.utf8)
        if isHead {
            connection.send(content: headerData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.gracefulCloseConnection(connection)
            })
        } else {
            var fullPayload = headerData
            fullPayload.append(data)
            connection.send(content: fullPayload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.gracefulCloseConnection(connection)
            })
        }
    }

    private func handleSetupPage(request: ParsedHTTPRequest, key: String, isHead: Bool, on connection: NWConnection) {
        let (port, _) = snapshotPortAndKey()
        let hostHeader = request.headers["host"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseAuthority: String
        if let hostHeader, !hostHeader.isEmpty {
            if hostHeader.hasPrefix("[") {
                baseAuthority = hostHeader.hasSuffix("]") ? "\(hostHeader):\(port)" : hostHeader
            } else {
                baseAuthority = hostHeader.contains(":") ? hostHeader : "\(hostHeader):\(port)"
            }
        } else {
            let host = bonjourHostName()
            baseAuthority = "\(host):\(port)"
        }

        let encodedKey = Self.percentEncodeQueryValue(key)
        let filePullURL = "http://\(baseAuthority)/pull/file?key=\(encodedKey)"
        let clipPullURL = "http://\(baseAuthority)/pull/clip?key=\(encodedKey)"
        let fileShortcutURL = "/shortcut/file.shortcut?key=\(encodedKey)"
        let clipShortcutURL = "/shortcut/clip.shortcut?key=\(encodedKey)"
        let usbLinkLocalAddresses = enumerateUSBAndLinkLocalAddresses()

        let isManualHint = request.queryItems.contains(where: { $0.name == "manual" && $0.value == "1" })
        let html = Self.buildSetupHTML(
            filePullURL: filePullURL,
            clipPullURL: clipPullURL,
            fileShortcutHref: fileShortcutURL,
            clipShortcutHref: clipShortcutURL,
            showManualBanner: isManualHint,
            usbLinkLocalAddresses: usbLinkLocalAddresses
        )

        sendSimpleResponse(
            on: connection,
            statusLine: "HTTP/1.1 200 OK",
            contentType: "text/html; charset=utf-8",
            body: Data(html.utf8),
            isHead: isHead
        )
    }

    // MARK: - Chunked Disk & Memory Streaming

    private func streamTicket(
        _ ticket: StagedTicket,
        kind: ShortcutKind,
        isStagedTicket: Bool,
        isHead: Bool,
        on connection: NWConnection
    ) {
        switch ticket.payload {
        case .file(let fileURL, _):
            let fileHandle: FileHandle
            let actualBytes: Int64
            do {
                fileHandle = try FileHandle(forReadingFrom: fileURL)
                let endOffset = try fileHandle.seekToEnd()
                try fileHandle.seek(toOffset: 0)
                actualBytes = Int64(endOffset)
            } catch {
                if !isStagedTicket {
                    ticket.cleanupTempFiles()
                }
                emitStatus(.failed(message: "无法读取待发送文件"))
                sendSimpleResponse(
                    on: connection,
                    statusLine: "HTTP/1.1 404 Not Found",
                    contentType: "text/plain; charset=utf-8",
                    body: Data("404 File Unavailable".utf8),
                    isHead: isHead
                )
                return
            }

            let headerData = Self.buildDownloadResponseHeader(
                contentType: ticket.contentType,
                contentLength: actualBytes,
                dispositionType: ticket.dispositionType,
                filename: ticket.filename
            )

            if isHead {
                try? fileHandle.close()
                if !isStagedTicket {
                    ticket.cleanupTempFiles()
                }
                connection.send(content: headerData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    self?.gracefulCloseConnection(connection)
                })
                return
            }

            emitStatus(.transferring(title: ticket.title, bytesSent: 0, totalBytes: actualBytes))
            connection.send(content: headerData, isComplete: false, completion: .contentProcessed { [weak self] error in
                guard let self else {
                    try? fileHandle.close()
                    connection.cancel()
                    return
                }
                if error != nil {
                    try? fileHandle.close()
                    if !isStagedTicket { ticket.cleanupTempFiles() }
                    self.emitStatus(.failed(message: "网络连接中断"))
                    self.closeConnection(connection)
                    return
                }
                self.streamNextFileChunk(
                    fileHandle: fileHandle,
                    ticket: ticket,
                    kind: kind,
                    isStagedTicket: isStagedTicket,
                    bytesSent: 0,
                    totalBytes: actualBytes,
                    on: connection
                )
            })

        case .memory(let data):
            let totalBytes = Int64(data.count)
            let includeDisposition = !ticket.contentType.hasPrefix("text/plain")
            let headerData = Self.buildDownloadResponseHeader(
                contentType: ticket.contentType,
                contentLength: totalBytes,
                dispositionType: includeDisposition ? ticket.dispositionType : nil,
                filename: includeDisposition ? ticket.filename : nil
            )

            if isHead {
                connection.send(content: headerData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    self?.gracefulCloseConnection(connection)
                })
                return
            }

            emitStatus(.transferring(title: ticket.title, bytesSent: 0, totalBytes: totalBytes))
            connection.send(content: headerData, isComplete: false, completion: .contentProcessed { [weak self] error in
                guard let self else {
                    connection.cancel()
                    return
                }
                if error != nil {
                    self.emitStatus(.failed(message: "网络连接中断"))
                    self.closeConnection(connection)
                    return
                }
                self.streamNextMemoryChunk(
                    data: data,
                    offset: 0,
                    ticket: ticket,
                    kind: kind,
                    isStagedTicket: isStagedTicket,
                    on: connection
                )
            })
        }
    }

    private func streamNextFileChunk(
        fileHandle: FileHandle,
        ticket: StagedTicket,
        kind: ShortcutKind,
        isStagedTicket: Bool,
        bytesSent: Int64,
        totalBytes: Int64,
        on connection: NWConnection
    ) {
        let chunk: Data?
        do {
            chunk = try fileHandle.read(upToCount: Self.streamChunkSize)
        } catch {
            try? fileHandle.close()
            if !isStagedTicket { ticket.cleanupTempFiles() }
            emitStatus(.failed(message: "读取本地文件块失败"))
            closeConnection(connection)
            return
        }

        guard let chunk, !chunk.isEmpty else {
            try? fileHandle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if !isStagedTicket {
                    ticket.cleanupTempFiles()
                } else {
                    self.rescheduleTicketGracePeriod(id: ticket.id, kind: kind, graceSeconds: Self.repullGraceSeconds)
                }
                if error == nil {
                    self.emitStatus(.completed(title: ticket.title))
                } else {
                    self.emitStatus(.failed(message: "完成传输时连接中断"))
                }
                self.gracefulCloseConnection(connection)
            })
            return
        }

        let updatedSent = bytesSent + Int64(chunk.count)
        emitStatus(.transferring(title: ticket.title, bytesSent: updatedSent, totalBytes: totalBytes))

        connection.send(content: chunk, isComplete: false, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            if error != nil {
                try? fileHandle.close()
                if !isStagedTicket { ticket.cleanupTempFiles() }
                self.emitStatus(.failed(message: "传输中断"))
                self.closeConnection(connection)
                return
            }
            self.streamNextFileChunk(
                fileHandle: fileHandle,
                ticket: ticket,
                kind: kind,
                isStagedTicket: isStagedTicket,
                bytesSent: updatedSent,
                totalBytes: totalBytes,
                on: connection
            )
        })
    }

    private func streamNextMemoryChunk(
        data: Data,
        offset: Int,
        ticket: StagedTicket,
        kind: ShortcutKind,
        isStagedTicket: Bool,
        on connection: NWConnection
    ) {
        let totalCount = data.count
        guard offset < totalCount else {
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if isStagedTicket {
                    self.rescheduleTicketGracePeriod(id: ticket.id, kind: kind, graceSeconds: Self.repullGraceSeconds)
                }
                if error == nil {
                    self.emitStatus(.completed(title: ticket.title))
                } else {
                    self.emitStatus(.failed(message: "完成传输时连接中断"))
                }
                self.gracefulCloseConnection(connection)
            })
            return
        }

        let end = min(offset + Self.streamChunkSize, totalCount)
        let slice = data.subdata(in: offset..<end)
        let sent = Int64(end)
        emitStatus(.transferring(title: ticket.title, bytesSent: sent, totalBytes: Int64(totalCount)))

        connection.send(content: slice, isComplete: false, completion: .contentProcessed { [weak self] error in
            guard let self else {
                connection.cancel()
                return
            }
            if error != nil {
                self.emitStatus(.failed(message: "传输中断"))
                self.closeConnection(connection)
                return
            }
            self.streamNextMemoryChunk(
                data: data,
                offset: end,
                ticket: ticket,
                kind: kind,
                isStagedTicket: isStagedTicket,
                on: connection
            )
        })
    }

    private func sendSimpleResponse(
        on connection: NWConnection,
        statusLine: String,
        contentType: String,
        body: Data,
        isHead: Bool
    ) {
        let headerText = [
            statusLine,
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")

        var packet = Data(headerText.utf8)
        if !isHead {
            packet.append(body)
        }
        connection.send(content: packet, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.gracefulCloseConnection(connection)
        })
    }

    private static func buildDownloadResponseHeader(
        contentType: String,
        contentLength: Int64,
        dispositionType: String?,
        filename: String?
    ) -> Data {
        var lines: [String] = [
            "HTTP/1.1 200 OK",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLength)"
        ]

        if let dispositionType, let filename, !filename.isEmpty {
            let asciiSafe = sanitizeASCIIFilename(filename)
            let rfc5987Encoded = percentEncodeRFC5987(filename)
            lines.append("Content-Disposition: \(dispositionType); filename=\"\(asciiSafe)\"; filename*=UTF-8''\(rfc5987Encoded)")
        }

        lines.append("Cache-Control: no-store")
        lines.append("Connection: close")
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    // MARK: - Encoding & Setup HTML Helpers

    private static func sanitizeASCIIFilename(_ filename: String) -> String {
        var chars: [Character] = []
        for scalar in filename.unicodeScalars {
            if scalar.value >= 0x20 && scalar.value <= 0x7E && scalar != "\"" && scalar != "\\" {
                chars.append(Character(scalar))
            } else {
                chars.append("_")
            }
        }
        let cleaned = String(chars)
        return cleaned.isEmpty ? "download" : cleaned
    }

    private static func percentEncodeRFC5987(_ string: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "!#$&+-.^_`|~")
        return string.addingPercentEncoding(withAllowedCharacters: allowed) ?? "download"
    }

    private static func percentEncodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func escapeHTML(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func buildSetupHTML(
        filePullURL: String,
        clipPullURL: String,
        fileShortcutHref: String,
        clipShortcutHref: String,
        showManualBanner: Bool = false,
        usbLinkLocalAddresses: [String] = []
    ) -> String {
        let escapedFileURL = escapeHTML(filePullURL)
        let escapedClipURL = escapeHTML(clipPullURL)
        let escapedFileHref = escapeHTML(fileShortcutHref)
        let escapedClipHref = escapeHTML(clipShortcutHref)
        let diagnosticHTML: String
        if !usbLinkLocalAddresses.isEmpty {
            let items = usbLinkLocalAddresses.map { escapeHTML($0) }.joined(separator: "<br>")
            diagnosticHTML = """
            <div class="card">
                <span class="step">USB / 点对点链路诊断（不断 5G / 免同 Wi‑Fi）</span>
                <h2>已检测到的链路本地直连地址</h2>
                <p>插入 USB-C / Lightning 充电线或雷电桥接时，系统会自动通过 <code>.local</code> 解析以下链路本地通道，全程不影响手机 5G 或电脑外网：</p>
                <div class="url-box">\(items)</div>
            </div>
            """
        } else {
            diagnosticHTML = ""
        }
        let bannerHTML = showManualBanner
            ? """
            <div class="card" style="border-color: var(--accent);">
                <span class="step">免 Apple ID 快速配置</span>
                <h2>请使用下方「复制地址 + 新建快捷指令」完成配置</h2>
                <p style="margin-bottom:0;">点击下方按钮直接复制地址，无需手动输入，避免输入法影响。</p>
            </div>
            """
            : ""

        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover">
        <title>btScreen 手机传文件与粘贴设置</title>
        <style>
        :root {
            color-scheme: light dark;
            --bg: #f5f5f7;
            --card: #ffffff;
            --text: #1d1d1f;
            --sub: #6e6e73;
            --border: rgba(0,0,0,0.09);
            --accent: #0071e3;
            --accent-hover: #0077ed;
            --code-bg: #f0f1f5;
            --ok: #1d8348;
        }
        @media (prefers-color-scheme: dark) {
            :root {
                --bg: #000000;
                --card: #1c1c1e;
                --text: #f5f5f7;
                --sub: #98989d;
                --border: rgba(255,255,255,0.12);
                --accent: #0a84ff;
                --accent-hover: #409cff;
                --code-bg: #2c2c2e;
                --ok: #30d158;
            }
        }
        * { box-sizing: border-box; }
        body {
            margin: 0;
            padding: 20px 16px 40px;
            font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
            background: var(--bg);
            color: var(--text);
            line-height: 1.5;
        }
        .wrap { max-width: 540px; margin: 0 auto; }
        h1 { font-size: 22px; margin: 4px 0 6px; font-weight: 700; }
        .lead { color: var(--sub); font-size: 14px; margin: 0 0 18px; }
        .card {
            background: var(--card);
            border: 1px solid var(--border);
            border-radius: 16px;
            padding: 16px;
            margin-bottom: 14px;
        }
        .step {
            display: inline-block;
            font-size: 12px;
            font-weight: 600;
            color: var(--accent);
            margin-bottom: 6px;
        }
        h2 { font-size: 16px; margin: 0 0 8px; }
        p { font-size: 13px; color: var(--sub); margin: 0 0 12px; }
        .btn-row { display: flex; flex-direction: column; gap: 10px; }
        a.btn, button.btn {
            display: block;
            width: 100%;
            text-align: center;
            text-decoration: none;
            border: none;
            border-radius: 12px;
            padding: 12px 14px;
            font-size: 15px;
            font-weight: 600;
            background: var(--accent);
            color: #fff;
            cursor: pointer;
        }
        button.btn.secondary {
            background: var(--code-bg);
            color: var(--text);
            border: 1px solid var(--border);
        }
        .url-box {
            font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
            font-size: 12px;
            word-break: break-all;
            background: var(--code-bg);
            padding: 10px;
            border-radius: 10px;
            margin-bottom: 8px;
        }
        .toast {
            font-size: 12px;
            color: var(--ok);
            min-height: 18px;
            margin-top: 4px;
        }
        </style>
        </head>
        <body>
        <div class="wrap">
            <h1>btScreen 传文件与跨机粘贴</h1>
            <p class="lead">首次配置两条快捷指令后，即可在电脑上直接拖入文件或按 ⌘⇧V 粘贴到手机。</p>
            \(bannerHTML)

            <div class="card">
                <span class="step">步骤 1 · 一键导入快捷指令</span>
                <h2>下载并添加两条快捷指令</h2>
                <p>若添加时弹出地址输入框，请先在下方点「复制地址」再粘贴进去：</p>
                <div class="btn-row">
                    <a class="btn" href="\(escapedFileHref)">下载「btScreen收文件」</a>
                    <a class="btn" href="\(escapedClipHref)">下载「btScreen跨机粘贴」</a>
                </div>
            </div>

            <div class="card" id="manual-guide">
                <span class="step">备用方式 · 免 Apple ID 复制地址或手动新建</span>
                <h2>一键复制连接地址（无需手打）</h2>
                <p>1. <strong>btScreen收文件</strong>（新建快捷指令：动作①「获取 URL 内容」粘贴此地址 → 动作②「存储文件」关闭询问存储位置）：</p>
                <div class="url-box" id="file-url">\(escapedFileURL)</div>
                <button class="btn secondary" type="button" onclick="copyText('file-url', 'toast-file')">复制「btScreen收文件」地址</button>
                <div class="toast" id="toast-file"></div>

                <p style="margin-top:10px;">2. <strong>btScreen跨机粘贴</strong>（新建快捷指令：动作①「获取 URL 内容」粘贴此地址 → 动作②「拷贝至剪贴板」开启仅本地）：</p>
                <div class="url-box" id="clip-url">\(escapedClipURL)</div>
                <button class="btn secondary" type="button" onclick="copyText('clip-url', 'toast-clip')">复制「btScreen跨机粘贴」地址</button>
                <div class="toast" id="toast-clip"></div>

                <div class="btn-row" style="margin-top:10px;">
                    <a class="btn" href="shortcuts://create-shortcut">打开「快捷指令」新建</a>
                </div>
            </div>

            <div class="card">
                <span class="step">步骤 2 · 绑定鼠标侧键</span>
                <h2>设置一次，后续自动触发</h2>
                <p><strong>iOS 26 / 27：</strong>设置 › 无障碍 › 触控 › 辅助触控 › 设备<br>
                <strong>iOS 15 – 18：</strong>设置 › 辅助功能 › 触控 › 辅助触控 › 设备<br>
                点进当前连接的电脑（或「自定义更多按钮…」）：<br>
                • <strong>按钮 4</strong> 选「<strong>btScreen收文件</strong>」<br>
                • <strong>按钮 5</strong> 选「<strong>btScreen跨机粘贴</strong>」</p>
            </div>
            \(diagnosticHTML)
        </div>
        <script>
        function copyText(sourceId, toastId) {
            var text = document.getElementById(sourceId).textContent;
            var toast = document.getElementById(toastId);
            function showOk() {
                toast.textContent = "已复制到剪贴板";
                setTimeout(function() { toast.textContent = ""; }, 2200);
            }
            if (navigator.clipboard && navigator.clipboard.writeText) {
                navigator.clipboard.writeText(text).then(showOk).catch(function() { fallbackCopy(text, showOk); });
            } else {
                fallbackCopy(text, showOk);
            }
        }
        function fallbackCopy(text, onDone) {
            var ta = document.createElement("textarea");
            ta.value = text;
            ta.setAttribute("readonly", "");
            ta.style.position = "fixed";
            ta.style.opacity = "0";
            document.body.appendChild(ta);
            ta.focus();
            ta.select();
            ta.setSelectionRange(0, text.length);
            try { document.execCommand("copy"); } catch (e) {}
            document.body.removeChild(ta);
            onDone();
        }
        </script>
        </body>
        </html>
        """
    }

    private static func buildBrowserEndpointStatusHTML(
        title: String,
        badge: String,
        detail: String,
        key: String,
        rawDownloadHref: String?
    ) -> String {
        let escapedTitle = escapeHTML(title)
        let escapedBadge = escapeHTML(badge)
        let escapedDetail = escapeHTML(detail)
        let setupHref = "/setup?key=\(percentEncodeQueryValue(key))"
        let downloadButtonHTML: String
        if let rawDownloadHref {
            downloadButtonHTML = """
            <a class="btn" href="\(escapeHTML(rawDownloadHref))" style="margin-bottom:10px;">直接下载 / 拉取当前内容</a>
            """
        } else {
            downloadButtonHTML = ""
        }

        return """
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>btScreen 接口状态</title>
        <style>
        :root { color-scheme: light dark; --bg:#f5f5f7; --card:#fff; --text:#1d1d1f; --sub:#6e6e73; --accent:#0071e3; --ok:#1d8348; --border:rgba(0,0,0,0.09); }
        @media (prefers-color-scheme: dark) { :root { --bg:#000; --card:#1c1c1e; --text:#f5f5f7; --sub:#98989d; --accent:#0a84ff; --ok:#30d158; --border:rgba(255,255,255,0.14); } }
        body { margin:0; padding:28px 16px; font-family:-apple-system,BlinkMacSystemFont,"PingFang SC",sans-serif; background:var(--bg); color:var(--text); }
        .wrap { max-width:480px; margin:0 auto; background:var(--card); border:1px solid var(--border); border-radius:16px; padding:20px; }
        .pill { display:inline-block; font-size:12px; font-weight:600; color:var(--ok); margin-bottom:8px; }
        h1 { font-size:19px; margin:0 0 10px; }
        p { font-size:14px; color:var(--sub); line-height:1.55; margin:0 0 16px; }
        a.btn { display:block; text-align:center; text-decoration:none; border-radius:12px; padding:12px; font-size:15px; font-weight:600; background:var(--accent); color:#fff; }
        a.btn.secondary { background:transparent; color:var(--accent); border:1px solid var(--border); }
        </style>
        </head>
        <body>
        <div class="wrap">
            <span class="pill">● \(escapedBadge)</span>
            <h1>\(escapedTitle)</h1>
            <p>\(escapedDetail)</p>
            \(downloadButtonHTML)
            <a class="btn secondary" href="\(escapeHTML(setupHref))">前往快捷指令安装向导页</a>
        </div>
        </body>
        </html>
        """
    }
}
