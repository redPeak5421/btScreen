import AppKit
import Foundation
import BTScreenCore

/// Manages lightweight per-device `.app` stub bundles in `~/Library/Application Support/btScreen/DeviceApps/`
/// so each connected iPhone/iPad appears natively in macOS `⌘+Tab` and the Dock for closed-loop switching.
@MainActor
public final class DeviceStubManager {

    // MARK: - Private Types

    private struct ManagedStub {
        let deviceID: String
        let shortCode: String
        let bundleIdentifier: String
        var alias: String
        var index: Int
        var appBundleURL: URL
        var runningApp: NSRunningApplication?
        var launchInFlight: Bool
        var revision: UInt64
    }

    private final class DistributedObserverBox {
        var token: NSObjectProtocol?

        deinit {
            if let token {
                DistributedNotificationCenter.default().removeObserver(token)
            }
        }
    }

    private nonisolated static let infoPlistDeviceIndexKey = "BTScreenDeviceIndex"
    private nonisolated static let bundleIDPrefix = "com.btscreen.device."

    // MARK: - Public Callbacks

    public var onDeviceStubActivated: ((_ deviceID: String) -> Void)?
    public var onDiagnosticLog: ((String) -> Void)?

    // MARK: - State

    private var managedStubs: [String: ManagedStub] = [:]
    private var revisionCounter: UInt64 = 0
    private let activationObserverBox = DistributedObserverBox()

    // MARK: - Lifecycle

    public init() {
        activationObserverBox.token = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(DeviceStubIPC.stubActivatedNotification),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let deviceID = notification.userInfo?[DeviceStubIPC.deviceIDKey] as? String,
                  !deviceID.isEmpty
            else {
                return
            }
            Task { @MainActor [weak self] in
                self?.onDeviceStubActivated?(deviceID)
            }
        }
    }

    // MARK: - Public API

    /// Synchronizes running `BTScreenDeviceStub` `.app` processes with currently online devices.
    public func syncOnlineDevices(_ devices: [(id: String, alias: String, index: Int)], enabled: Bool) {
        guard enabled, !devices.isEmpty else {
            terminateAllStubs()
            return
        }

        guard let stubBinaryURL = Self.locateStubExecutableURL() else {
            onDiagnosticLog?("DeviceStubManager: BTScreenDeviceStub helper binary not found; skipping ⌘+Tab stubs.")
            return
        }

        guard let baseAppsDirURL = Self.deviceAppsRootDirectoryURL() else {
            return
        }

        // Deduplicate online device specs preserving order
        var seenIDs = Set<String>()
        var uniqueDevices: [(id: String, alias: String, index: Int)] = []
        for item in devices where !item.id.isEmpty {
            if seenIDs.insert(item.id).inserted {
                uniqueDevices.append(item)
            }
        }

        guard !uniqueDevices.isEmpty else {
            terminateAllStubs()
            return
        }

        let onlineIDs = Set(uniqueDevices.map(\.id))
        var activeShortCodes = Set<String>()
        for (idx, item) in uniqueDevices.enumerated() {
            activeShortCodes.insert(Self.shortCode(for: item.id, fallbackIndex: idx + 1))
        }

        // 1. Terminate & clean up previously managed devices that went offline
        let offlineIDs = managedStubs.keys.filter { !onlineIDs.contains($0) }
        for offlineID in offlineIDs {
            if let removed = managedStubs.removeValue(forKey: offlineID) {
                terminateStubInstance(removed, removeDirectory: true, baseAppsDirURL: baseAppsDirURL)
            }
        }

        // 2. Clean up any stale <shortCode> directories left over on disk from prior sessions
        cleanupOrphanedShortCodeDirectories(in: baseAppsDirURL, keeping: activeShortCodes)

        // 3. Ensure each online device has an up-to-date, ad-hoc signed, running `.app` stub
        for (offset, item) in uniqueDevices.enumerated() {
            let resolvedAlias = item.alias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "iOS Device \(item.index)"
                : item.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedIndex = max(item.index, 1)
            let code = Self.shortCode(for: item.id, fallbackIndex: offset + 1)
            let bundleID = Self.bundleIDPrefix + code.lowercased()
            let sanitizedAppName = Self.sanitizeAppBundleFilename(resolvedAlias, fallbackIndex: resolvedIndex)
            let deviceSlotDirURL = baseAppsDirURL.appendingPathComponent(code, isDirectory: true)
            let appBundleURL = deviceSlotDirURL.appendingPathComponent("\(sanitizedAppName).app", isDirectory: true)

            if var existing = managedStubs[item.id] {
                let specUnchanged = existing.alias == resolvedAlias
                    && existing.index == resolvedIndex
                    && existing.appBundleURL == appBundleURL

                if specUnchanged {
                    if existing.launchInFlight {
                        continue
                    }
                    if let proc = existing.runningApp, !proc.isTerminated {
                        continue
                    }
                    if let live = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                        .first(where: { !$0.isTerminated }) {
                        existing.runningApp = live
                        managedStubs[item.id] = existing
                        continue
                    }
                } else {
                    // Alias or index changed: terminate old stub process and remove stale `.app` bundle
                    terminateStubInstance(
                        existing,
                        removeDirectory: existing.appBundleURL != appBundleURL,
                        baseAppsDirURL: baseAppsDirURL
                    )
                }
            }

            revisionCounter &+= 1
            let rev = revisionCounter
            let stubRecord = ManagedStub(
                deviceID: item.id,
                shortCode: code,
                bundleIdentifier: bundleID,
                alias: resolvedAlias,
                index: resolvedIndex,
                appBundleURL: appBundleURL,
                runningApp: nil,
                launchInFlight: true,
                revision: rev
            )
            managedStubs[item.id] = stubRecord

            // Render ICNS data on MainActor (<1.5ms, thread-safe with AppKit SF Symbols/fonts),
            // then run filesystem updates & `/usr/bin/codesign` off the main thread.
            let icnsData = Self.makeICNSData(index: resolvedIndex, alias: resolvedAlias)
            let deviceID = item.id

            Task.detached(priority: .userInitiated) { [weak self] in
                let prepared = Self.prepareAndSignBundleIfNeeded(
                    appBundleURL: appBundleURL,
                    deviceSlotDirURL: deviceSlotDirURL,
                    stubBinaryURL: stubBinaryURL,
                    bundleIdentifier: bundleID,
                    deviceID: deviceID,
                    alias: resolvedAlias,
                    index: resolvedIndex,
                    icnsData: icnsData
                )

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    guard var current = self.managedStubs[deviceID], current.revision == rev else {
                        return
                    }
                    guard prepared else {
                        current.launchInFlight = false
                        self.managedStubs[deviceID] = current
                        self.onDiagnosticLog?("DeviceStubManager: Failed preparing stub bundle at \(appBundleURL.path)")
                        return
                    }
                    self.launchStubApplication(for: deviceID, revision: rev, appURL: appBundleURL, bundleID: bundleID)
                }
            }
        }
    }

    /// Terminates all managed stub processes and cleans up stale `.app` bundles.
    public func terminateAllStubs() {
        revisionCounter &+= 1
        let existingStubs = Array(managedStubs.values)
        managedStubs.removeAll()

        postTerminateNotification(deviceID: "*")

        for stub in existingStubs {
            stub.runningApp?.terminate()
        }
        terminateAllRunningDeviceStubProcesses()

        if let baseAppsDirURL = Self.deviceAppsRootDirectoryURL() {
            cleanupOrphanedShortCodeDirectories(in: baseAppsDirURL, keeping: [])
        }
    }

    /// Terminates all managed `NSRunningApplication` instances and broadcasts wildcard `stubTerminateNotification`.
    public func shutdownAll() {
        revisionCounter &+= 1
        let existingStubs = Array(managedStubs.values)
        managedStubs.removeAll()

        postTerminateNotification(deviceID: "*")

        for stub in existingStubs {
            if let app = stub.runningApp, !app.isTerminated {
                app.terminate()
            }
        }
        terminateAllRunningDeviceStubProcesses()
    }

    // MARK: - Private Helpers

    private func launchStubApplication(for deviceID: String, revision: UInt64, appURL: URL, bundleID: String) {
        if let alreadyRunning = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { !$0.isTerminated && $0.bundleURL?.standardizedFileURL == appURL.standardizedFileURL }) {
            if var current = managedStubs[deviceID], current.revision == revision {
                current.launchInFlight = false
                current.runningApp = alreadyRunning
                managedStubs[deviceID] = current
            }
            return
        }

        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.createsNewApplicationInstance = false
        config.addsToRecentItems = false

        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { [weak self] runningApp, error in
            let launchErrorDescription = error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self else {
                    runningApp?.terminate()
                    return
                }
                guard var current = self.managedStubs[deviceID], current.revision == revision else {
                    // Device went offline, alias changed, or shutdownAll() ran while LaunchServices was opening.
                    runningApp?.terminate()
                    return
                }
                current.launchInFlight = false
                current.runningApp = runningApp
                self.managedStubs[deviceID] = current

                if let launchErrorDescription {
                    self.onDiagnosticLog?("DeviceStubManager: Failed launching \(appURL.lastPathComponent): \(launchErrorDescription)")
                }
            }
        }
    }

    private func terminateStubInstance(
        _ stub: ManagedStub,
        removeDirectory: Bool,
        baseAppsDirURL: URL
    ) {
        postTerminateNotification(deviceID: stub.deviceID)

        if let proc = stub.runningApp, !proc.isTerminated {
            proc.terminate()
        }
        for app in NSRunningApplication.runningApplications(withBundleIdentifier: stub.bundleIdentifier) where !app.isTerminated {
            app.terminate()
        }

        if removeDirectory {
            let fm = FileManager.default
            try? fm.removeItem(at: stub.appBundleURL)
            let slotDir = baseAppsDirURL.appendingPathComponent(stub.shortCode, isDirectory: true)
            if let remaining = try? fm.contentsOfDirectory(atPath: slotDir.path), remaining.isEmpty {
                try? fm.removeItem(at: slotDir)
            }
        }
    }

    private func terminateAllRunningDeviceStubProcesses() {
        for app in NSWorkspace.shared.runningApplications {
            if let bundleID = app.bundleIdentifier,
               bundleID.hasPrefix(Self.bundleIDPrefix),
               !app.isTerminated {
                app.terminate()
            }
        }
    }

    private func cleanupOrphanedShortCodeDirectories(in baseDirURL: URL, keeping validShortCodes: Set<String>) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: baseDirURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        for dirURL in children {
            let folderName = dirURL.lastPathComponent
            guard !validShortCodes.contains(folderName) else { continue }
            let orphanBundleID = Self.bundleIDPrefix + folderName.lowercased()
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: orphanBundleID) where !app.isTerminated {
                app.terminate()
            }
            try? fm.removeItem(at: dirURL)
        }
    }

    private func postTerminateNotification(deviceID: String) {
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(DeviceStubIPC.stubTerminateNotification),
            object: nil,
            userInfo: [DeviceStubIPC.deviceIDKey: deviceID],
            deliverImmediately: true
        )
    }

    // MARK: - Paths, Bundle Generation & Ad-Hoc Signing

    private static func locateStubExecutableURL() -> URL? {
        let fm = FileManager.default
        let bundledHelperURL = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/BTScreenDeviceStub", isDirectory: false)
        if fm.isExecutableFile(atPath: bundledHelperURL.path) {
            return bundledHelperURL
        }

        if let siblingExecutableURL = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("BTScreenDeviceStub", isDirectory: false),
           fm.isExecutableFile(atPath: siblingExecutableURL.path) {
            return siblingExecutableURL
        }

        return nil
    }

    private static func deviceAppsRootDirectoryURL() -> URL? {
        guard let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("btScreen", isDirectory: true)
            .appendingPathComponent("DeviceApps", isDirectory: true)
    }

    private static func shortCode(for deviceID: String, fallbackIndex: Int) -> String {
        let cleanedScalars = deviceID.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
        let cleaned = String(String.UnicodeScalarView(cleanedScalars)).uppercased()
        if cleaned.isEmpty {
            return "DEV\(fallbackIndex)"
        }
        return String(cleaned.suffix(8))
    }

    private static func sanitizeAppBundleFilename(_ rawAlias: String, fallbackIndex: Int) -> String {
        let forbidden = CharacterSet(charactersIn: "\u{0000}/:\\\"*?<>|").union(.controlCharacters)
        let filteredScalars = rawAlias.unicodeScalars.map { forbidden.contains($0) ? UnicodeScalar(45)! : $0 }
        var sanitized = String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)

        while sanitized.hasPrefix(".") {
            sanitized.removeFirst()
        }
        sanitized = sanitized.trimmingCharacters(in: .whitespacesAndNewlines)

        if sanitized.isEmpty {
            return "iOS Device \(fallbackIndex)"
        }
        if sanitized.count > 64 {
            sanitized = String(sanitized.prefix(64)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return sanitized.isEmpty ? "iOS Device \(fallbackIndex)" : sanitized
    }

    private nonisolated static func prepareAndSignBundleIfNeeded(
        appBundleURL: URL,
        deviceSlotDirURL: URL,
        stubBinaryURL: URL,
        bundleIdentifier: String,
        deviceID: String,
        alias: String,
        index: Int,
        icnsData: Data?
    ) -> Bool {
        let fm = FileManager.default
        let contentsURL = appBundleURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSDirURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let resourcesDirURL = contentsURL.appendingPathComponent("Resources", isDirectory: true)
        let targetBinaryURL = macOSDirURL.appendingPathComponent("BTScreenDeviceStub", isDirectory: false)
        let infoPlistURL = contentsURL.appendingPathComponent("Info.plist", isDirectory: false)
        let iconFileURL = resourcesDirURL.appendingPathComponent("AppIcon.icns", isDirectory: false)

        // Remove any stale `.app` sibling inside `deviceSlotDirURL` with a previous alias name
        if let siblings = try? fm.contentsOfDirectory(at: deviceSlotDirURL, includingPropertiesForKeys: nil) {
            for sibling in siblings where sibling.standardizedFileURL != appBundleURL.standardizedFileURL {
                try? fm.removeItem(at: sibling)
            }
        }

        let desiredPlist: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": alias,
            "CFBundleDisplayName": alias,
            "CFBundleExecutable": "BTScreenDeviceStub",
            "CFBundlePackageType": "APPL",
            "CFBundleVersion": "1",
            "CFBundleShortVersionString": "1.0",
            "CFBundleIconFile": "AppIcon",
            "LSMinimumSystemVersion": "14.0",
            "NSHighResolutionCapable": true,
            DeviceStubIPC.infoPlistDeviceIDKey: deviceID,
            DeviceStubIPC.infoPlistDeviceAliasKey: alias,
            infoPlistDeviceIndexKey: index
        ]

        let isAlreadyUpToDate: Bool = {
            guard fm.isExecutableFile(atPath: targetBinaryURL.path),
                  fm.fileExists(atPath: infoPlistURL.path),
                  (icnsData == nil || fm.fileExists(atPath: iconFileURL.path)),
                  let srcAttrs = try? fm.attributesOfItem(atPath: stubBinaryURL.path),
                  let dstAttrs = try? fm.attributesOfItem(atPath: targetBinaryURL.path),
                  let srcSize = srcAttrs[.size] as? NSNumber,
                  let dstSize = dstAttrs[.size] as? NSNumber,
                  srcSize == dstSize,
                  let existingData = try? Data(contentsOf: infoPlistURL),
                  let existingPlist = (try? PropertyListSerialization.propertyList(from: existingData, format: nil)) as? [String: Any]
            else {
                return false
            }

            if let srcMod = srcAttrs[.modificationDate] as? Date,
               let dstMod = dstAttrs[.modificationDate] as? Date,
               srcMod > dstMod.addingTimeInterval(1.0) {
                return false
            }

            return (existingPlist["CFBundleIdentifier"] as? String) == bundleIdentifier
                && (existingPlist["CFBundleName"] as? String) == alias
                && (existingPlist["CFBundleDisplayName"] as? String) == alias
                && (existingPlist[DeviceStubIPC.infoPlistDeviceIDKey] as? String) == deviceID
                && (existingPlist[DeviceStubIPC.infoPlistDeviceAliasKey] as? String) == alias
                && (existingPlist[infoPlistDeviceIndexKey] as? Int) == index
        }()

        if isAlreadyUpToDate {
            return true
        }

        do {
            try fm.createDirectory(at: macOSDirURL, withIntermediateDirectories: true)
            try fm.createDirectory(at: resourcesDirURL, withIntermediateDirectories: true)

            if fm.fileExists(atPath: targetBinaryURL.path) {
                try fm.removeItem(at: targetBinaryURL)
            }
            try fm.copyItem(at: stubBinaryURL, to: targetBinaryURL)
            try fm.setAttributes([.posixPermissions: NSNumber(value: Int16(0o755))], ofItemAtPath: targetBinaryURL.path)

            if let icnsData {
                try icnsData.write(to: iconFileURL, options: .atomic)
            }

            let plistData = try PropertyListSerialization.data(
                fromPropertyList: desiredPlist,
                format: .xml,
                options: 0
            )
            try plistData.write(to: infoPlistURL, options: .atomic)

            return adHocCodesign(appBundleURL: appBundleURL)
        } catch {
            return false
        }
    }

    private nonisolated static func adHocCodesign(appBundleURL: URL) -> Bool {
        let codesignPath = "/usr/bin/codesign"
        guard FileManager.default.isExecutableFile(atPath: codesignPath) else {
            return true
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: codesignPath)
        process.arguments = ["--force", "--sign", "-", appBundleURL.path]
        process.standardOutput = Pipe()
        process.standardError = Pipe()

        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    // MARK: - Crisp In-Memory `.icns` Icon Generation

    private static func makeICNSData(index: Int, alias: String) -> Data? {
        let pixelDim = 256
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelDim,
            pixelsHigh: pixelDim,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return nil
        }

        rep.size = NSSize(width: 512, height: 512)

        NSGraphicsContext.saveGraphicsState()
        if let context = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = context
            drawStubBundleIcon(index: index, alias: alias)
            context.flushGraphics()
        }
        NSGraphicsContext.restoreGraphicsState()

        guard let pngData = rep.representation(using: .png, properties: [:]) else {
            return nil
        }

        // Standard Apple ICNS container header ('icns' + big-endian length + 'ic08' 256x256 PNG + big-endian length)
        let elementLength = UInt32(8 + pngData.count)
        let totalLength = UInt32(8 + elementLength)
        var icns = Data(capacity: Int(totalLength))
        icns.append(contentsOf: [0x69, 0x63, 0x6E, 0x73]) // "icns"
        var totalBE = totalLength.bigEndian
        withUnsafeBytes(of: &totalBE) { icns.append(contentsOf: $0) }
        icns.append(contentsOf: [0x69, 0x63, 0x30, 0x38]) // "ic08"
        var elemBE = elementLength.bigEndian
        withUnsafeBytes(of: &elemBE) { icns.append(contentsOf: $0) }
        icns.append(pngData)
        return icns
    }

    private static func drawStubBundleIcon(index: Int, alias: String) {
        let cardRect = NSRect(x: 40, y: 40, width: 432, height: 432)
        let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 96, yRadius: 96)

        NSGraphicsContext.saveGraphicsState()
        cardPath.addClip()
        let topColor = NSColor(calibratedRed: 0.18, green: 0.52, blue: 0.98, alpha: 1.0)
        let bottomColor = NSColor(calibratedRed: 0.07, green: 0.15, blue: 0.40, alpha: 1.0)
        if let gradient = NSGradient(starting: topColor, ending: bottomColor) {
            gradient.draw(
                from: NSPoint(x: cardRect.midX, y: cardRect.maxY),
                to: NSPoint(x: cardRect.midX, y: cardRect.minY),
                options: []
            )
        }
        let borderPath = NSBezierPath(roundedRect: cardRect.insetBy(dx: 2, dy: 2), xRadius: 94, yRadius: 94)
        borderPath.lineWidth = 4
        NSColor.white.withAlphaComponent(0.22).setStroke()
        borderPath.stroke()
        NSGraphicsContext.restoreGraphicsState()

        let preferredSymbol = alias.localizedCaseInsensitiveContains("ipad") ? "ipad" : "iphone"
        if let rawSymbol = NSImage(systemSymbolName: preferredSymbol, accessibilityDescription: alias)
            ?? NSImage(systemSymbolName: "iphone", accessibilityDescription: alias) {
            let symbolConfig = NSImage.SymbolConfiguration(pointSize: 224, weight: .regular)
            let configured = rawSymbol.withSymbolConfiguration(symbolConfig) ?? rawSymbol
            let rawSize = configured.size
            let maxDimension: CGFloat = 256
            let scale = (rawSize.width > 0 && rawSize.height > 0)
                ? min(maxDimension / rawSize.width, maxDimension / rawSize.height)
                : 1.0
            let drawWidth = max(rawSize.width * scale, 1)
            let drawHeight = max(rawSize.height * scale, 1)
            let symbolRect = NSRect(
                x: (512 - drawWidth) * 0.5,
                y: (512 - drawHeight) * 0.5 + 8,
                width: drawWidth,
                height: drawHeight
            )
            let whiteSymbol = NSImage(size: NSSize(width: drawWidth, height: drawHeight), flipped: false) { localRect in
                configured.draw(in: localRect)
                NSColor.white.setFill()
                localRect.fill(using: .sourceAtop)
                return true
            }
            whiteSymbol.draw(in: symbolRect)
        }

        if index >= 1 {
            let badgeRect = NSRect(x: 320, y: 60, width: 130, height: 130)
            NSColor(calibratedRed: 0.06, green: 0.12, blue: 0.32, alpha: 0.94).setFill()
            NSBezierPath(ovalIn: badgeRect.insetBy(dx: -6, dy: -6)).fill()

            NSColor(calibratedRed: 0.05, green: 0.62, blue: 0.95, alpha: 1.0).setFill()
            NSBezierPath(ovalIn: badgeRect).fill()

            let ringStroke = NSBezierPath(ovalIn: badgeRect.insetBy(dx: 2, dy: 2))
            ringStroke.lineWidth = 4
            NSColor.white.withAlphaComponent(0.92).setStroke()
            ringStroke.stroke()

            let badgeLabel = "\(index)" as NSString
            let fontSize: CGFloat = index >= 10 ? 58 : 72
            let font = NSFont.monospacedDigitSystemFont(ofSize: fontSize, weight: .bold)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.white
            ]
            let textSize = badgeLabel.size(withAttributes: attributes)
            let textOrigin = NSPoint(
                x: badgeRect.midX - textSize.width * 0.5,
                y: badgeRect.midY - textSize.height * 0.5
            )
            badgeLabel.draw(at: textOrigin, withAttributes: attributes)
        }
    }
}
