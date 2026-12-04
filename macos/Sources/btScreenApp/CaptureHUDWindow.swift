import AppKit
import QuartzCore
import SwiftUI
import BTScreenCore

// MARK: - Floating HUD Activity Pulse Model

@MainActor
public final class CaptureHUDPulseModel: ObservableObject {
    @Published public var pulseToken: Int = 0
    public init() {}
}

// MARK: - Floating HUD SwiftUI Capsule

public struct CaptureHUDCapsuleView: View {
    public let deviceName: String
    public let hotkey: HotkeyCombo
    public let switchDeviceHotkey: HotkeyCombo?
    public let enableTripleEsc: Bool
    @ObservedObject public var pulseModel: CaptureHUDPulseModel

    @State private var flashActivity = false

    private var displayDeviceName: String {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 22 else { return trimmed }
        return String(trimmed.prefix(20)) + "…"
    }

    public var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                StatusPulseDot(color: BTScreenTheme.captureEmerald, isPulsing: true, size: 7)
                    .frame(width: 14, height: 14)

                Text("正在控制 \(displayDeviceName)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)

            if let switchCombo = switchDeviceHotkey {
                Rectangle()
                    .fill(Color.white.opacity(0.20))
                    .frame(width: 1, height: 14)

                HStack(spacing: 5) {
                    HotkeyKeycapsView(combo: switchCombo, style: .darkHUD, compact: true)
                        .fixedSize(horizontal: true, vertical: false)
                    Text("切换设备")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.90))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .fixedSize(horizontal: true, vertical: false)
            }

            Rectangle()
                .fill(Color.white.opacity(0.20))
                .frame(width: 1, height: 14)

            HStack(spacing: 6) {
                HotkeyKeycapsView(combo: hotkey, style: .darkHUD, compact: true)
                    .fixedSize(horizontal: true, vertical: false)
                Text("返回电脑")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.92))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .fixedSize(horizontal: true, vertical: false)

            if enableTripleEsc {
                Text("· 连按3次Esc")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }

            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { idx in
                    Capsule(style: .continuous)
                        .fill(flashActivity ? BTScreenTheme.captureEmerald : Color.white.opacity(0.30))
                        .frame(width: 2.5, height: barHeight(index: idx, active: flashActivity))
                }
            }
            .frame(width: 12, height: 12)
            .animation(.easeOut(duration: 0.14), value: flashActivity)
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .fixedSize(horizontal: true, vertical: true)
        .background {
            RoundedRectangle(cornerRadius: 19, style: .circular)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay {
                    RoundedRectangle(cornerRadius: 19, style: .circular)
                        .fill(Color.black.opacity(0.66))
                }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 19, style: .circular)
                .strokeBorder(BTScreenTheme.captureEmerald.opacity(0.58), lineWidth: 1.0)
        }
        .shadow(color: Color.black.opacity(0.32), radius: 12, x: 0, y: 4)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .fixedSize(horizontal: true, vertical: true)
        .onChange(of: pulseModel.pulseToken) { _, _ in
            flashActivity = true
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(150))
                flashActivity = false
            }
        }
    }

    private func barHeight(index: Int, active: Bool) -> CGFloat {
        if active { return index == 1 ? 11 : 7.5 }
        return index == 1 ? 5.5 : 3.5
    }
}

// MARK: - Floating Non-Activating NSPanel Controller

@MainActor
public final class CaptureHUDController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<CaptureHUDCapsuleView>?
    private let pulseModel = CaptureHUDPulseModel()
    private var currentSwitchHotkey: HotkeyCombo? = nil
    private var isVisible = false

    public init() {}

    public func show(
        deviceName: String,
        hotkey: HotkeyCombo,
        switchDeviceHotkey: HotkeyCombo? = nil,
        enableTripleEsc: Bool,
        isSimulated: Bool
    ) {
        currentSwitchHotkey = switchDeviceHotkey
        let root = CaptureHUDCapsuleView(
            deviceName: deviceName,
            hotkey: hotkey,
            switchDeviceHotkey: switchDeviceHotkey,
            enableTripleEsc: enableTripleEsc,
            pulseModel: pulseModel
        )

        let panel = ensurePanel(initialRoot: root)
        hostingView?.rootView = root
        reposition(panel: panel)

        if !isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
            }
            isVisible = true
        }

        // Re-verify geometry on next RunLoop tick after AppKit / SwiftUI font layout settles
        DispatchQueue.main.async { [weak self, weak panel] in
            guard let self, self.isVisible, let panel else { return }
            self.reposition(panel: panel)
        }
    }

    public func update(
        deviceName: String,
        hotkey: HotkeyCombo,
        enableTripleEsc: Bool,
        isSimulated: Bool
    ) {
        let root = CaptureHUDCapsuleView(
            deviceName: deviceName,
            hotkey: hotkey,
            switchDeviceHotkey: currentSwitchHotkey,
            enableTripleEsc: enableTripleEsc,
            pulseModel: pulseModel
        )
        hostingView?.rootView = root
        if isVisible, let panel {
            reposition(panel: panel)
        }
    }

    public func pulseActivity() {
        guard isVisible else { return }
        pulseModel.pulseToken &+= 1
    }

    public func hide() {
        guard isVisible, let panel else { return }
        isVisible = false
        NSAnimationContext.runAnimationGroup(
            { context in
                context.duration = 0.14
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                panel.animator().alphaValue = 0
            },
            completionHandler: { [weak self, weak panel] in
                Task { @MainActor [weak self, weak panel] in
                    guard let self, !self.isVisible else { return }
                    panel?.orderOut(nil)
                }
            }
        )
    }

    private func ensurePanel(initialRoot: CaptureHUDCapsuleView) -> NSPanel {
        if let existing = panel {
            return existing
        }

        let hosting = NSHostingView(rootView: initialRoot)
        hosting.sizingOptions = [.intrinsicContentSize]

        let ideal = hosting.fittingSize
        let initWidth = max(ceil(ideal.width) + 8, 320)
        let initHeight = max(ceil(ideal.height) + 4, 62)

        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: initWidth, height: initHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 2)
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.ignoresMouseEvents = true
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .ignoresCycle,
            .stationary
        ]
        newPanel.contentView = hosting

        self.panel = newPanel
        self.hostingView = hosting
        return newPanel
    }

    private func reposition(panel: NSPanel) {
        guard let hosting = hostingView else { return }
        hosting.invalidateIntrinsicContentSize()
        hosting.layoutSubtreeIfNeeded()
        let fittingSize = hosting.fittingSize

        let screen = NSScreen.main ?? NSScreen.screens.first
        let maxAllowedWidth = (screen?.visibleFrame.width ?? 1280) - 32
        let width = min(max(ceil(fittingSize.width) + 8, 300), maxAllowedWidth)
        let height = max(ceil(fittingSize.height) + 4, 62)

        hosting.frame = NSRect(x: 0, y: 0, width: width, height: height)
        guard let visibleFrame = screen?.visibleFrame else { return }

        let x = round(visibleFrame.midX - width / 2.0)
        let y = round(visibleFrame.maxY - height - 8.0)
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}
