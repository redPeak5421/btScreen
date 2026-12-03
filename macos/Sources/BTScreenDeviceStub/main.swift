import AppKit
import Foundation
import BTScreenCore

private enum StubConstants {
    static let infoPlistDeviceIndexKey = "BTScreenDeviceIndex"
    static let launchGraceInterval: TimeInterval = 0.6
    static let activationDebounceInterval: TimeInterval = 0.12
}

struct StubConfiguration {
    let deviceID: String
    let alias: String
    let index: Int

    static func resolve() -> StubConfiguration? {
        let args = CommandLine.arguments

        func cliValue(flag: String) -> String? {
            if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
                let val = args[idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                return val.isEmpty ? nil : val
            }
            let prefix = flag + "="
            if let match = args.first(where: { $0.hasPrefix(prefix) }) {
                let val = String(match.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return val.isEmpty ? nil : val
            }
            return nil
        }

        let plistID = (Bundle.main.object(forInfoDictionaryKey: DeviceStubIPC.infoPlistDeviceIDKey) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedID = (plistID?.isEmpty == false ? plistID : nil) ?? cliValue(flag: "--device-id")
        guard let deviceID = resolvedID, !deviceID.isEmpty else {
            return nil
        }

        let plistAlias = (Bundle.main.object(forInfoDictionaryKey: DeviceStubIPC.infoPlistDeviceAliasKey) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleDisplayName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = (Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAlias = [plistAlias, cliValue(flag: "--alias"), bundleDisplayName, bundleName]
            .compactMap { $0 }
            .first(where: { !$0.isEmpty }) ?? "iOS Device"

        let resolvedIndex: Int = {
            if let num = Bundle.main.object(forInfoDictionaryKey: StubConstants.infoPlistDeviceIndexKey) as? Int {
                return max(num, 1)
            }
            if let numObj = Bundle.main.object(forInfoDictionaryKey: StubConstants.infoPlistDeviceIndexKey) as? NSNumber {
                return max(numObj.intValue, 1)
            }
            if let str = Bundle.main.object(forInfoDictionaryKey: StubConstants.infoPlistDeviceIndexKey) as? String,
               let parsed = Int(str) {
                return max(parsed, 1)
            }
            if let cliStr = cliValue(flag: "--index"), let parsed = Int(cliStr) {
                return max(parsed, 1)
            }
            return 1
        }()

        return StubConfiguration(deviceID: deviceID, alias: resolvedAlias, index: resolvedIndex)
    }
}

private enum StubIconRenderer {
    static func makeApplicationIcon(index: Int, alias: String) -> NSImage {
        let canvasSize = NSSize(width: 512, height: 512)
        return NSImage(size: canvasSize, flipped: false) { _ in
            // 1. macOS squircle card with sleek deep-ocean -> azure gradient
            let cardRect = NSRect(x: 40, y: 40, width: 432, height: 432)
            let cardPath = NSBezierPath(roundedRect: cardRect, xRadius: 96, yRadius: 96)

            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowOffset = NSSize(width: 0, height: -10)
            shadow.shadowBlurRadius = 24
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.set()
            NSColor(calibratedRed: 0.08, green: 0.16, blue: 0.42, alpha: 1.0).setFill()
            cardPath.fill()
            NSGraphicsContext.restoreGraphicsState()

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

            // Subtle ambient top-left glow
            let glowColor = NSColor(calibratedRed: 0.42, green: 0.78, blue: 1.0, alpha: 0.28)
            if let glow = NSGradient(starting: glowColor, ending: .clear) {
                glow.draw(
                    fromCenter: NSPoint(x: 150, y: 390),
                    radius: 10,
                    toCenter: NSPoint(x: 150, y: 390),
                    radius: 260,
                    options: []
                )
            }

            let borderPath = NSBezierPath(roundedRect: cardRect.insetBy(dx: 2, dy: 2), xRadius: 94, yRadius: 94)
            borderPath.lineWidth = 4
            NSColor.white.withAlphaComponent(0.22).setStroke()
            borderPath.stroke()
            NSGraphicsContext.restoreGraphicsState()

            // 2. Crisp white SF Symbol ("iphone", or "ipad" if alias indicates iPad)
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

            // 3. Crisp index badge ("1" / "2" / "3") in bottom-right corner
            if index >= 1 {
                let badgeRect = NSRect(x: 320, y: 60, width: 130, height: 130)
                let outerRingRect = badgeRect.insetBy(dx: -6, dy: -6)

                NSColor(calibratedRed: 0.06, green: 0.12, blue: 0.32, alpha: 0.94).setFill()
                NSBezierPath(ovalIn: outerRingRect).fill()

                let badgePath = NSBezierPath(ovalIn: badgeRect)
                NSGraphicsContext.saveGraphicsState()
                badgePath.addClip()
                let badgeTop = NSColor(calibratedRed: 0.06, green: 0.78, blue: 0.96, alpha: 1.0)
                let badgeBottom = NSColor(calibratedRed: 0.04, green: 0.48, blue: 0.94, alpha: 1.0)
                if let badgeGrad = NSGradient(starting: badgeTop, ending: badgeBottom) {
                    badgeGrad.draw(
                        from: NSPoint(x: badgeRect.midX, y: badgeRect.maxY),
                        to: NSPoint(x: badgeRect.midX, y: badgeRect.minY),
                        options: []
                    )
                } else {
                    badgeBottom.setFill()
                    badgePath.fill()
                }
                NSGraphicsContext.restoreGraphicsState()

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

            return true
        }
    }
}

final class StubApplicationDelegate: NSObject, NSApplicationDelegate {
    private let config: StubConfiguration
    private let launchUptime: TimeInterval
    private var lastActivationNotificationUptime: TimeInterval = 0
    private var terminateObserver: NSObjectProtocol?

    init(config: StubConfiguration) {
        self.config = config
        self.launchUptime = ProcessInfo.processInfo.systemUptime
        super.init()
    }

    deinit {
        if let obs = terminateObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMinimalMenuBar()
        installTerminateObserver()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        let now = ProcessInfo.processInfo.systemUptime
        // Ignore background-launch activation noise during the initial 0.6s grace window.
        guard now - launchUptime >= StubConstants.launchGraceInterval else {
            return
        }
        postStubActivationAndYieldFocus()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Explicit Dock click always triggers activation, even within the initial 0.6s window.
        postStubActivationAndYieldFocus()
        return false
    }

    private func postStubActivationAndYieldFocus() {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastActivationNotificationUptime >= StubConstants.activationDebounceInterval else {
            return
        }
        lastActivationNotificationUptime = now

        if let hostApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.btscreen.app")
            .first(where: { !$0.isTerminated }) {
            NSApplication.shared.yieldActivation(to: hostApp)
        }

        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(DeviceStubIPC.stubActivatedNotification),
            object: nil,
            userInfo: [DeviceStubIPC.deviceIDKey: config.deviceID],
            deliverImmediately: true
        )

        // Yield cleanly after 60ms: `btScreen` calls `NSApp.activate()` to claim capture focus.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(60)) {}
    }

    private func installTerminateObserver() {
        terminateObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(DeviceStubIPC.stubTerminateNotification),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            guard let targetID = notification.userInfo?[DeviceStubIPC.deviceIDKey] as? String else {
                return
            }
            if targetID == self.config.deviceID || targetID == "*" {
                NSApplication.shared.terminate(nil)
            }
        }
    }

    private func installMinimalMenuBar() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: config.alias)
        let quitTitle = "退出 \(config.alias)"
        let quitItem = NSMenuItem(
            title: quitTitle,
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appMenu.addItem(quitItem)
        appMenuItem.submenu = appMenu

        NSApplication.shared.mainMenu = mainMenu
    }
}

guard let stubConfig = StubConfiguration.resolve() else {
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
app.applicationIconImage = StubIconRenderer.makeApplicationIcon(
    index: stubConfig.index,
    alias: stubConfig.alias
)

let delegate = StubApplicationDelegate(config: stubConfig)
app.delegate = delegate
withExtendedLifetime(delegate) {
    app.run()
}
