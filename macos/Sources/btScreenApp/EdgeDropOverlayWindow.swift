import AppKit
import QuartzCore
import SwiftUI
import BTScreenCore

// MARK: - Non-Activating Screen-Edge File Drop Overlay Controller

@MainActor
public final class EdgeDropOverlayController {
    private var panel: NSPanel?
    private var hostingView: NSHostingView<EdgeDropOverlayContentView>?
    private var animationGeneration: UInt64 = 0

    public private(set) var isShowing: Bool = false
    public private(set) var activeEdge: ScreenEdge?

    public init() {}

    /// Shows the glowing edge-drop indicator on the primary active `NSScreen` (`visibleFrame` in AppKit bottom-left coordinates).
    public func showOnMainScreen(edge: ScreenEdge, deviceAlias: String) {
        let targetScreen = NSScreen.main ?? NSScreen.screens.first
        guard let visibleFrame = targetScreen?.visibleFrame else { return }
        show(edge: edge, deviceAlias: deviceAlias, screenFrame: visibleFrame)
    }

    /// Positions and displays the non-activating borderless capsule flush along `edge` of `screenFrame` (AppKit bottom-left Y coordinates).
    public func show(edge: ScreenEdge, deviceAlias: String, screenFrame: NSRect) {
        animationGeneration &+= 1
        let resolvedAlias = deviceAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "iPhone"
            : deviceAlias

        let contentView = EdgeDropOverlayContentView(edge: edge, deviceAlias: resolvedAlias)
        let targetPanel = ensurePanel(initialContent: contentView)

        if let hostingView {
            hostingView.rootView = contentView
            hostingView.layoutSubtreeIfNeeded()
        }

        let measuredSize = hostingView?.fittingSize ?? NSSize(width: 268, height: 68)
        let panelWidth = min(max(measuredSize.width, 210), max(screenFrame.width - 24, 210))
        let panelHeight = min(max(measuredSize.height, 56), max(screenFrame.height - 24, 56))
        let panelSize = NSSize(width: panelWidth.rounded(), height: panelHeight.rounded())

        let origin: NSPoint
        switch edge {
        case .left:
            origin = NSPoint(
                x: screenFrame.minX.rounded(),
                y: (screenFrame.midY - panelSize.height / 2).rounded()
            )
        case .right:
            origin = NSPoint(
                x: (screenFrame.maxX - panelSize.width).rounded(),
                y: (screenFrame.midY - panelSize.height / 2).rounded()
            )
        case .top:
            // In AppKit NSScreen coordinates, maxY is the TOP edge of screenFrame
            origin = NSPoint(
                x: (screenFrame.midX - panelSize.width / 2).rounded(),
                y: (screenFrame.maxY - panelSize.height).rounded()
            )
        case .bottom:
            // In AppKit NSScreen coordinates, minY is the BOTTOM edge of screenFrame
            origin = NSPoint(
                x: (screenFrame.midX - panelSize.width / 2).rounded(),
                y: screenFrame.minY.rounded()
            )
        }

        let targetFrame = NSRect(origin: origin, size: panelSize)
        targetPanel.setFrame(targetFrame, display: true)
        activeEdge = edge

        if !isShowing || !targetPanel.isVisible {
            isShowing = true
            targetPanel.alphaValue = 0.0
            targetPanel.orderFrontRegardless()

            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                targetPanel.animator().alphaValue = 1.0
            }
        } else {
            isShowing = true
            targetPanel.alphaValue = 1.0
            targetPanel.orderFrontRegardless()
        }
    }

    /// Smoothly fades out and orders out the edge-drop overlay panel.
    public func hide() {
        guard let targetPanel = panel, isShowing || targetPanel.isVisible else { return }

        isShowing = false
        activeEdge = nil
        animationGeneration &+= 1
        let currentGeneration = animationGeneration

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            targetPanel.animator().alphaValue = 0.0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.animationGeneration == currentGeneration else { return }
                self.panel?.orderOut(nil)
            }
        }
    }

    // MARK: - Private Panel Construction

    private func ensurePanel(initialContent: EdgeDropOverlayContentView) -> NSPanel {
        if let existing = panel {
            return existing
        }

        let host = NSHostingView(rootView: initialContent)
        host.autoresizingMask = [.width, .height]

        let newPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .statusBar
        newPanel.ignoresMouseEvents = true
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        newPanel.isOpaque = false
        newPanel.backgroundColor = .clear
        newPanel.hasShadow = false
        newPanel.hidesOnDeactivate = false
        newPanel.isReleasedWhenClosed = false
        newPanel.isMovable = false
        newPanel.contentView = host

        self.hostingView = host
        self.panel = newPanel
        return newPanel
    }
}

// MARK: - Glowing Emerald / Cyan Edge Capsule View

private struct EdgeDropOverlayContentView: View {
    let edge: ScreenEdge
    let deviceAlias: String

    @State private var pulseGlow = false

    private var edgeGradient: LinearGradient {
        LinearGradient(
            colors: [BTScreenTheme.captureEmerald, BTScreenTheme.brandCyan],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    var body: some View {
        Group {
            switch edge {
            case .left:
                HStack(spacing: 8) {
                    verticalEdgeLightBar
                    capsuleBody
                }
                .padding(.leading, 2)
                .padding(.trailing, 16)
                .padding(.vertical, 14)

            case .right:
                HStack(spacing: 8) {
                    capsuleBody
                    verticalEdgeLightBar
                }
                .padding(.leading, 16)
                .padding(.trailing, 2)
                .padding(.vertical, 14)

            case .top:
                VStack(spacing: 7) {
                    horizontalEdgeLightBar
                    capsuleBody
                }
                .padding(.top, 2)
                .padding(.bottom, 16)
                .padding(.horizontal, 16)

            case .bottom:
                VStack(spacing: 7) {
                    capsuleBody
                    horizontalEdgeLightBar
                }
                .padding(.top, 16)
                .padding(.bottom, 2)
                .padding(.horizontal, 16)
            }
        }
        .fixedSize()
        .onAppear {
            withAnimation(.easeInOut(duration: 0.95).repeatForever(autoreverses: true)) {
                pulseGlow = true
            }
        }
    }

    private var capsuleBody: some View {
        HStack(spacing: 9) {
            ZStack {
                Circle()
                    .fill(edgeGradient)
                    .frame(width: 26, height: 26)

                Image(systemName: "arrow.up.doc.fill")
                    .font(.system(size: 12.5, weight: .bold))
                    .foregroundStyle(.white)
            }

            Text("松手投送文件至 \(deviceAlias)")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .frame(height: 40)
        .background {
            Capsule(style: .continuous)
                .fill(Color(red: 0.05, green: 0.09, blue: 0.13).opacity(0.92))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(
                    LinearGradient(
                        colors: [
                            BTScreenTheme.captureEmerald.opacity(pulseGlow ? 0.95 : 0.70),
                            BTScreenTheme.brandCyan.opacity(pulseGlow ? 0.90 : 0.65)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    ),
                    lineWidth: 1.35
                )
        }
        .shadow(
            color: BTScreenTheme.captureEmerald.opacity(pulseGlow ? 0.55 : 0.32),
            radius: pulseGlow ? 11 : 7,
            x: 0,
            y: 2
        )
    }

    private var verticalEdgeLightBar: some View {
        Capsule(style: .continuous)
            .fill(edgeGradient)
            .frame(width: 4, height: 54)
            .shadow(color: BTScreenTheme.captureEmerald.opacity(0.85), radius: 6)
    }

    private var horizontalEdgeLightBar: some View {
        Capsule(style: .continuous)
            .fill(edgeGradient)
            .frame(width: 124, height: 4)
            .shadow(color: BTScreenTheme.captureEmerald.opacity(0.85), radius: 6)
    }
}
