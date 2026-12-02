import AppKit
import QuartzCore
import SwiftUI
import BTScreenCore

// MARK: - Floating HUD State

@MainActor
public final class CaptureHUDState: ObservableObject {
    @Published public var deviceName: String = "iPhone"
    @Published public var hotkey: HotkeyCombo = .defaultToggle
    @Published public var switchDeviceHotkey: HotkeyCombo? = nil
    @Published public var enableTripleEsc: Bool = true
    @Published public var isSimulated: Bool = false
    @Published public var pulseToken: Int = 0
}

// MARK: - Floating HUD SwiftUI Capsule

private struct CaptureHUDCapsuleView: View {
    @ObservedObject var state: CaptureHUDState
    @State private var flashActivity = false

    var body: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                StatusPulseDot(color: BTScreenTheme.captureEmerald, isPulsing: true, size: 7)
                    .frame(width: 14, height: 14)

                Text("控制 \(state.deviceName)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }

            if let switchCombo = state.switchDeviceHotkey {
                Rectangle()
                    .fill(Color.white.opacity(0.18))
                    .frame(width: 1, height: 14)

                HStack(spacing: 4) {
                    HotkeyKeycapsView(combo: switchCombo, style: .darkHUD, compact: true)
                    Text("切机")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.85))
                }
            }

            Rectangle()
                .fill(Color.white.opacity(0.18))
                .frame(width: 1, height: 14)

            HStack(spacing: 5) {
                HotkeyKeycapsView(combo: state.hotkey, style: .darkHUD, compact: true)
                Text("返回")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.85))
            }

            if state.enableTripleEsc {
                Text("· 3×Esc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.65))
            }

            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { idx in
                    Capsule(style: .continuous)
                        .fill(flashActivity ? BTScreenTheme.captureEmerald : Color.white.opacity(0.28))
                        .frame(width: 2.5, height: barHeight(index: idx, active: flashActivity))
                }
            }
            .frame(width: 12, height: 12)
            .animation(.easeOut(duration: 0.14), value: flashActivity)
        }
        .padding(.horizontal, 14)
        .frame(height: 38)
        .background {
            Capsule(style: .continuous)
                .fill(.ultraThinMaterial)
                .environment(\.colorScheme, .dark)
                .overlay {
                    Capsule(style: .continuous)
                        .fill(Color.black.opacity(0.64))
                }
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(BTScreenTheme.captureEmerald.opacity(0.55), lineWidth: 1.0)
        }
        .shadow(color: Color.black.opacity(0.32), radius: 12, x: 0, y: 4)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .onChange(of: state.pulseToken) { _, _ in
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
    private let state = CaptureHUDState()
    private var isVisible = false

    public init() {}

    public func show(
        deviceName: String,
        hotkey: HotkeyCombo,
        switchDeviceHotkey: HotkeyCombo? = nil,
        enableTripleEsc: Bool,
        isSimulated: Bool
    ) {
        state.deviceName = deviceName
        state.hotkey = hotkey
        state.switchDeviceHotkey = switchDeviceHotkey
        state.enableTripleEsc = enableTripleEsc
        state.isSimulated = isSimulated

        let panel = ensurePanel()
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
    }

    public func update(
        deviceName: String,
        hotkey: HotkeyCombo,
        enableTripleEsc: Bool,
        isSimulated: Bool
    ) {
        state.deviceName = deviceName
        state.hotkey = hotkey
        state.enableTripleEsc = enableTripleEsc
        state.isSimulated = isSimulated

        if isVisible, let panel {
            reposition(panel: panel)
        }
    }

    public func pulseActivity() {
        guard isVisible else { return }
        state.pulseToken &+= 1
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

    private func ensurePanel() -> NSPanel {
        if let existing = panel {
            return existing
        }

        let contentView = CaptureHUDCapsuleView(state: state)
        let hosting = NSHostingView(rootView: contentView)
        hosting.translatesAutoresizingMaskIntoConstraints = false

        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 58),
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
        hosting.layoutSubtreeIfNeeded()
        let fittingSize = hosting.fittingSize
        let width = max(fittingSize.width, 260)
        let height = max(fittingSize.height, 56)

        let screen = NSScreen.main ?? NSScreen.screens.first
        guard let visibleFrame = screen?.visibleFrame else { return }

        let x = visibleFrame.midX - width / 2.0
        let y = visibleFrame.maxY - height - 8.0
        panel.setFrame(NSRect(x: x, y: y, width: width, height: height), display: true)
    }
}
