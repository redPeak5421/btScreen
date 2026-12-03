import AppKit
import SwiftUI
import BTScreenCore

// MARK: - Public Display Canvas Item Model

public struct CanvasDeviceItem: Identifiable, Equatable {
    public let id: String
    public let alias: String
    public let isConnected: Bool
    public let isPrimary: Bool
    public var placement: DeviceScreenPlacement

    public init(
        id: String,
        alias: String,
        isConnected: Bool,
        isPrimary: Bool,
        placement: DeviceScreenPlacement
    ) {
        self.id = id
        self.alias = alias
        self.isConnected = isConnected
        self.isPrimary = isPrimary
        self.placement = placement
    }
}

// MARK: - Interactive Real-Scale Multi-Screen Arrangement Canvas

public struct DisplayCanvasView: View {
    public var macScreenSize: CGSize
    public var macPhysicalSizeMM: CGSize
    public var devices: [CanvasDeviceItem]
    public var activeDeviceID: String?
    public var activeNormalizedCursor: CGPoint?
    public var liveMacNormalizedCursor: CGPoint?
    @Binding public var enableEdgeTransition: Bool
    @Binding public var enableCmdTabDeviceApps: Bool
    public var onUpdatePlacement: (_ deviceID: String, _ newPlacement: DeviceScreenPlacement) -> Void
    public var onSelectPrimary: (_ deviceID: String) -> Void
    public var onRefreshMacCursor: (() -> Void)?

    @State private var selectedInspectorID: String?
    @State private var dragSession: ActiveDragSession?

    private struct ActiveDragSession: Equatable {
        let deviceID: String
        let startLogicalCenter: CGPoint
        var previewPlacement: DeviceScreenPlacement
    }

    private struct SeamSegment: Identifiable, Equatable {
        let id: String
        let start: CGPoint
        let end: CGPoint
        let isHorizontal: Bool
        let isCapturingThis: Bool
        let isPrimary: Bool
    }

    private struct CanvasTransform {
        let scale: CGFloat
        let macOriginCenter: CGPoint

        func toCanvas(_ logicalRect: CGRect) -> CGRect {
            CGRect(
                x: macOriginCenter.x + logicalRect.origin.x * scale,
                y: macOriginCenter.y + logicalRect.origin.y * scale,
                width: logicalRect.width * scale,
                height: logicalRect.height * scale
            )
        }

        func toCanvas(_ logicalPoint: CGPoint) -> CGPoint {
            CGPoint(
                x: macOriginCenter.x + logicalPoint.x * scale,
                y: macOriginCenter.y + logicalPoint.y * scale
            )
        }

        func toLogicalDelta(_ canvasTranslation: CGSize) -> CGSize {
            let safeScale = max(scale, 0.20)
            return CGSize(
                width: canvasTranslation.width / safeScale,
                height: canvasTranslation.height / safeScale
            )
        }
    }

    private static let canvasCoordinateSpace = "BTScreenDisplayBlueprintCanvas"
    private static let canvasHeight: CGFloat = 174
    private static let macBaseHeight: CGFloat = 104
    private static let seamGap: CGFloat = 2.5

    public init(
        macScreenSize: CGSize = CGSize(width: 1728, height: 1117),
        macPhysicalSizeMM: CGSize = CGSize(width: 344.2, height: 222.5),
        devices: [CanvasDeviceItem],
        activeDeviceID: String? = nil,
        activeNormalizedCursor: CGPoint? = nil,
        liveMacNormalizedCursor: CGPoint? = nil,
        enableEdgeTransition: Binding<Bool>,
        enableCmdTabDeviceApps: Binding<Bool>,
        onUpdatePlacement: @escaping (_ deviceID: String, _ newPlacement: DeviceScreenPlacement) -> Void,
        onSelectPrimary: @escaping (_ deviceID: String) -> Void,
        onRefreshMacCursor: (() -> Void)? = nil
    ) {
        self.macScreenSize = macScreenSize
        self.macPhysicalSizeMM = macPhysicalSizeMM
        self.devices = devices
        self.activeDeviceID = activeDeviceID
        self.activeNormalizedCursor = activeNormalizedCursor
        self.liveMacNormalizedCursor = liveMacNormalizedCursor
        self._enableEdgeTransition = enableEdgeTransition
        self._enableCmdTabDeviceApps = enableCmdTabDeviceApps
        self.onUpdatePlacement = onUpdatePlacement
        self.onSelectPrimary = onSelectPrimary
        self.onRefreshMacCursor = onRefreshMacCursor
    }

    private var isCapturingAnyDevice: Bool {
        activeDeviceID != nil
    }

    private var safeMacLogicalSize: CGSize {
        CGSize(
            width: max(macScreenSize.width, 800),
            height: max(macScreenSize.height, 600)
        )
    }

    /// Uniform point-to-canvas scale factor shared by the Mac display and all docked phones/iPads.
    private var logicalUnitScale: CGFloat {
        Self.macBaseHeight / safeMacLogicalSize.height
    }

    private var macBaseSize: CGSize {
        let safe = safeMacLogicalSize
        let rawAspect = min(max(safe.width / safe.height, 1.20), 2.40)
        return CGSize(
            width: (Self.macBaseHeight * rawAspect).rounded(),
            height: Self.macBaseHeight
        )
    }

    private var inspectedDevice: CanvasDeviceItem? {
        if let selectedID = selectedInspectorID,
           let match = devices.first(where: { $0.id == selectedID }) {
            return match
        }
        if let activeID = activeDeviceID,
           let match = devices.first(where: { $0.id == activeID }) {
            return match
        }
        if let primary = devices.first(where: { $0.isPrimary }) {
            return primary
        }
        return devices.first
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderView(
                title: "屏幕位置排列",
                subtitle: "按真实尺寸比例显示 · 拖动设备对齐边缘，滑过绿线即可进入",
                icon: "display.2"
            ) {
                HStack(spacing: 8) {
                    if isCapturingAnyDevice {
                        StatusBadgePill(
                            text: "控制中",
                            color: BTScreenTheme.captureEmerald,
                            isPulsing: true
                        )
                    }

                    HStack(spacing: 5) {
                        Text("滑过边缘自动进入")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Toggle("", isOn: $enableEdgeTransition)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.mini)
                    }
                }
            }

            blueprintCanvas
                .frame(height: Self.canvasHeight)
        }
        .glassCard(padding: BTScreenTheme.cardPadding)
        .onAppear {
            onRefreshMacCursor?()
        }
    }

    // MARK: - Blueprint Canvas

    private var blueprintCanvas: some View {
        GeometryReader { proxy in
            let canvasSize = proxy.size
            let committedRects = resolveLogicalRects(overrideID: nil, overridePlacement: nil)
            let liveRects = resolveLogicalRects(
                overrideID: dragSession?.deviceID,
                overridePlacement: dragSession?.previewPlacement
            )
            // Anchor camera transform to settled placements so dragging never shifts the Mac under the cursor
            let transform = computeTransform(logicalRects: committedRects, canvasSize: canvasSize)
            let macLogicalRect = liveRects[DeviceScreenPlacement.macAnchorID] ?? defaultMacLogicalRect
            let macCanvasRect = transform.toCanvas(macLogicalRect)
            let activeSeams = computeActiveSeams(logicalRects: liveRects, transform: transform)

            ZStack(alignment: .topLeading) {
                blueprintBackground

                // Glowing emerald entry gates on active connected edges
                ForEach(activeSeams) { seam in
                    seamGlowView(seam)
                }

                // Central Mac screen (with ruler ticks + live Mac cursor dot)
                macDisplayTile(rect: macCanvasRect)

                // Empty-state ghost hint on right edge when no devices are saved yet
                if devices.isEmpty {
                    ghostPhonePlaceholder(macRect: macCanvasRect, scale: transform.scale)
                }

                // Docked iPhone / iPad tiles at true physical scale
                ForEach(Array(devices.enumerated()), id: \.element.id) { index, item in
                    if let logicalRect = liveRects[item.id] {
                        let tileRect = transform.toCanvas(logicalRect)
                        let effectivePlacement = (dragSession?.deviceID == item.id)
                            ? (dragSession?.previewPlacement ?? item.placement)
                            : item.placement

                        deviceTile(
                            item: item,
                            badgeIndex: devices.count > 1 ? (index + 1) : nil,
                            effectivePlacement: effectivePlacement,
                            rect: tileRect,
                            isDraggingThis: dragSession?.deviceID == item.id,
                            committedLogicalRects: committedRects,
                            transform: transform
                        )
                    }
                }

                // Bottom-left real-scale entry zone indicator
                if let target = inspectedDevice,
                   let childLogical = liveRects[target.id] {
                    let effectivePlacement = (dragSession?.deviceID == target.id)
                        ? (dragSession?.previewPlacement ?? target.placement)
                        : target.placement
                    entryRangeBadge(
                        placement: effectivePlacement,
                        macLogicalRect: macLogicalRect,
                        deviceLogicalRect: childLogical
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(.leading, 10)
                    .padding(.bottom, 8)
                    .allowsHitTesting(false)
                }

                // Bottom-right quick-control pill
                if let target = inspectedDevice {
                    inspectorQuickPill(for: target)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(.trailing, 8)
                        .padding(.bottom, 7)
                }
            }
            .coordinateSpace(name: Self.canvasCoordinateSpace)
            .clipShape(RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius + 2, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius + 2, style: .continuous)
                    .strokeBorder(
                        isCapturingAnyDevice
                            ? BTScreenTheme.captureEmerald.opacity(0.42)
                            : Color.white.opacity(0.10),
                        lineWidth: 0.9
                    )
            }
        }
    }

    private var blueprintBackground: some View {
        ZStack {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius + 2, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(red: 0.08, green: 0.10, blue: 0.15),
                            Color(red: 0.06, green: 0.08, blue: 0.12)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            Canvas { context, size in
                let spacing: CGFloat = 16
                let dotRadius: CGFloat = 0.8
                let dotColor = Color.white.opacity(0.08)

                var y: CGFloat = 12
                while y < size.height - 6 {
                    var x: CGFloat = 12
                    while x < size.width - 6 {
                        let dotRect = CGRect(
                            x: x - dotRadius,
                            y: y - dotRadius,
                            width: dotRadius * 2,
                            height: dotRadius * 2
                        )
                        context.fill(Path(ellipseIn: dotRect), with: .color(dotColor))
                        x += spacing
                    }
                    y += spacing
                }
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: - Central Mac Display Tile (True Scale + Ruler Ticks + Live Cursor)

    private func macDisplayTile(rect: CGRect) -> some View {
        let isMacActive = !isCapturingAnyDevice
        let borderColor = isMacActive ? BTScreenTheme.brandCyan : Color.white.opacity(0.22)

        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            isMacActive
                                ? BTScreenTheme.brandSapphire.opacity(0.28)
                                : Color.white.opacity(0.06),
                            Color(red: 0.10, green: 0.13, blue: 0.20)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            // Subtle macOS Menu Bar + Dock orientation cues
            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color.white.opacity(isMacActive ? 0.13 : 0.05))
                    .frame(height: 5.5)
                Spacer(minLength: 0)
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(isMacActive ? 0.14 : 0.06))
                    .frame(width: min(rect.width * 0.26, 38), height: 3)
                    .padding(.bottom, 3.5)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            // 25% / 50% / 75% edge ruler ticks for spatial position reference
            Canvas { context, size in
                let tickFractions: [CGFloat] = [0.25, 0.50, 0.75]
                let tickColor = Color.white.opacity(isMacActive ? 0.22 : 0.10)
                for frac in tickFractions {
                    let len: CGFloat = (frac == 0.50) ? 4.5 : 3.0
                    let y = size.height * frac
                    let x = size.width * frac

                    var leftTick = Path()
                    leftTick.move(to: CGPoint(x: 1, y: y))
                    leftTick.addLine(to: CGPoint(x: 1 + len, y: y))
                    context.stroke(leftTick, with: .color(tickColor), lineWidth: 0.85)

                    var rightTick = Path()
                    rightTick.move(to: CGPoint(x: size.width - 1 - len, y: y))
                    rightTick.addLine(to: CGPoint(x: size.width - 1, y: y))
                    context.stroke(rightTick, with: .color(tickColor), lineWidth: 0.85)

                    var topTick = Path()
                    topTick.move(to: CGPoint(x: x, y: 1))
                    topTick.addLine(to: CGPoint(x: x, y: 1 + len))
                    context.stroke(topTick, with: .color(tickColor), lineWidth: 0.85)

                    var bottomTick = Path()
                    bottomTick.move(to: CGPoint(x: x, y: size.height - 1 - len))
                    bottomTick.addLine(to: CGPoint(x: x, y: size.height - 1))
                    context.stroke(bottomTick, with: .color(tickColor), lineWidth: 0.85)
                }
            }

            VStack(spacing: 3) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isMacActive ? BTScreenTheme.brandCyan : Color.white.opacity(0.60))

                Text("Mac")
                    .font(.system(size: 11.5, weight: .bold, design: .rounded))
                    .foregroundStyle(isMacActive ? .white : Color.white.opacity(0.68))
            }

            // Live Mac cursor dot so user can align mouse directly with the green phone seam
            if isMacActive, let macCursor = liveMacNormalizedCursor {
                let u = min(max(macCursor.x, 0.0), 1.0)
                let v = min(max(macCursor.y, 0.0), 1.0)
                let inset: CGFloat = 4
                let innerW = max(rect.width - inset * 2, 2)
                let innerH = max(rect.height - inset * 2, 2)
                let dotX = -rect.width / 2 + inset + u * innerW
                let dotY = -rect.height / 2 + inset + v * innerH

                ZStack {
                    Circle()
                        .fill(BTScreenTheme.brandCyan.opacity(0.38))
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(BTScreenTheme.brandCyan)
                        .frame(width: 5.5, height: 5.5)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 2.2, height: 2.2)
                }
                .shadow(color: BTScreenTheme.brandCyan.opacity(0.8), radius: 3)
                .offset(x: dotX, y: dotY)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isMacActive ? 1.45 : 0.9)
        }
        .shadow(
            color: isMacActive ? BTScreenTheme.brandSapphire.opacity(0.30) : Color.black.opacity(0.25),
            radius: isMacActive ? 8 : 4,
            x: 0,
            y: 2
        )
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
    }

    private func ghostPhonePlaceholder(macRect: CGRect, scale: CGFloat) -> some View {
        let rawSize = deviceLogicalSize(for: DeviceScreenPlacement(preset: .iphone))
        let ghostSize = CGSize(width: rawSize.width * scale, height: rawSize.height * scale)
        let ghostCenter = CGPoint(
            x: macRect.maxX + Self.seamGap * scale + ghostSize.width / 2,
            y: macRect.midY
        )

        return ZStack {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    Color.white.opacity(0.20),
                    style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                )
                .frame(width: ghostSize.width, height: ghostSize.height)
                .overlay {
                    Image(systemName: "iphone")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.white.opacity(0.35))
                }
                .position(ghostCenter)

            Text("连接手机或 Windows 后，可沿屏幕四边自由拖动对齐真实摆放位置")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.45))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Docked Device Tile (Clean Proportional Hardware Silhouette for iOS & Windows)

    private func deviceTile(
        item: CanvasDeviceItem,
        badgeIndex: Int?,
        effectivePlacement: DeviceScreenPlacement,
        rect: CGRect,
        isDraggingThis: Bool,
        committedLogicalRects: [String: CGRect],
        transform: CanvasTransform
    ) -> some View {
        let isCapturingThis = (activeDeviceID == item.id)
        let isSelected = (inspectedDevice?.id == item.id)
        let isWindows = effectivePlacement.targetOS == .windows || effectivePlacement.preset.isWindowsPreset
        let isLaptop = effectivePlacement.preset == .windowsLaptop14 || effectivePlacement.preset == .windowsLaptop16
        let cornerRadius: CGFloat = isWindows
            ? min(5.0, min(rect.width, rect.height) * 0.16)
            : min(6.5, min(rect.width, rect.height) * 0.24)

        let strokeColor: Color = {
            if isCapturingThis { return BTScreenTheme.captureEmerald }
            if isDraggingThis { return BTScreenTheme.brandCyan }
            if item.isConnected && item.isPrimary { return BTScreenTheme.captureEmerald.opacity(0.88) }
            if item.isConnected { return BTScreenTheme.brandSapphire.opacity(0.88) }
            return Color.white.opacity(0.28)
        }()

        let statusDotColor: Color = {
            if isCapturingThis { return BTScreenTheme.captureEmerald }
            if item.isConnected {
                return item.isPrimary ? BTScreenTheme.captureEmerald : BTScreenTheme.brandCyan
            }
            return BTScreenTheme.neutralSlate
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            isCapturingThis
                                ? BTScreenTheme.captureEmerald.opacity(0.32)
                                : (item.isConnected
                                    ? (isWindows ? BTScreenTheme.brandCyan : BTScreenTheme.brandSapphire).opacity(item.isPrimary ? 0.24 : 0.15)
                                    : Color.white.opacity(0.05)),
                            Color(red: 0.09, green: 0.12, blue: 0.18)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            if isWindows {
                // Crisp Windows monitor / laptop bezel silhouette (top camera cue + Win11 centered taskbar strip)
                VStack(spacing: 0) {
                    if isLaptop {
                        Circle()
                            .fill(Color.white.opacity(0.24))
                            .frame(width: 2.2, height: 2.2)
                            .padding(.top, 2.5)
                    } else {
                        Rectangle()
                            .fill(Color.white.opacity(0.07))
                            .frame(height: 1.5)
                    }

                    Spacer(minLength: 0)

                    ZStack {
                        Rectangle()
                            .fill(Color.white.opacity(item.isConnected ? 0.10 : 0.05))
                            .frame(height: max(3.5, min(rect.height * 0.08, 6.0)))
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(item.isConnected ? 0.34 : 0.16))
                            .frame(width: min(rect.width * 0.30, 26), height: 2.0)
                    }

                    if isLaptop {
                        Rectangle()
                            .fill(Color.white.opacity(0.18))
                            .frame(height: 1.8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                // Dynamic Island orientation cue (top in portrait, left in landscape)
                if effectivePlacement.isLandscape {
                    HStack(spacing: 0) {
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.26))
                            .frame(width: 2.2, height: min(rect.height * 0.34, 11))
                            .padding(.leading, 3.5)
                        Spacer(minLength: 0)
                    }
                } else {
                    VStack(spacing: 0) {
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.26))
                            .frame(width: min(rect.width * 0.36, 11), height: 2.2)
                            .padding(.top, 3.5)
                        Spacer(minLength: 0)
                    }
                }
            }

            // Center indicator: Windows hardware icon + size / multi-device badge / clean status dot
            if !isCapturingThis {
                if isWindows && rect.width >= 36 && rect.height >= 28 {
                    VStack(spacing: 2) {
                        HStack(spacing: 3) {
                            Image(systemName: isLaptop ? "laptopcomputer" : "display")
                                .font(.system(size: min(rect.height * 0.18, 12), weight: .semibold))
                                .foregroundStyle(item.isConnected ? BTScreenTheme.brandCyan : Color.white.opacity(0.55))

                            if let badgeIndex {
                                Text("\(badgeIndex)")
                                    .font(.system(size: 8.5, weight: .bold, design: .rounded))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 3.5)
                                    .padding(.vertical, 0.5)
                                    .background(Circle().fill(statusDotColor.opacity(0.42)))
                            } else {
                                Circle()
                                    .fill(statusDotColor)
                                    .frame(width: 4.5, height: 4.5)
                            }
                        }

                        if rect.height >= 42 {
                            Text("Win · \(effectivePlacement.preset.shortLabel)")
                                .font(.system(size: 8.5, weight: .semibold, design: .rounded))
                                .foregroundStyle(item.isConnected ? Color.white.opacity(0.84) : Color.white.opacity(0.48))
                                .lineLimit(1)
                        }
                    }
                } else if let badgeIndex {
                    Text("\(badgeIndex)")
                        .font(.system(size: 9.5, weight: .bold, design: .rounded))
                        .foregroundStyle(item.isConnected ? .white : Color.white.opacity(0.55))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Circle().fill(statusDotColor.opacity(0.35)))
                } else {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: statusDotColor.opacity(0.6), radius: 2.5)
                }
            }

            // Live shadow cursor dot inside active device when capturing
            if isCapturingThis, let normCursor = activeNormalizedCursor {
                let clampedX = min(max(normCursor.x, 0.0), 1.0)
                let clampedY = min(max(normCursor.y, 0.0), 1.0)
                let insetX: CGFloat = min(4.5, rect.width * 0.18)
                let insetY: CGFloat = min(5.0, rect.height * 0.14)
                let innerW = max(rect.width - insetX * 2, 2)
                let innerH = max(rect.height - insetY * 2, 2)
                let dotX = -rect.width / 2 + insetX + clampedX * innerW
                let dotY = -rect.height / 2 + insetY + clampedY * innerH

                ZStack {
                    Circle()
                        .fill(BTScreenTheme.captureEmerald.opacity(0.45))
                        .frame(width: 11, height: 11)
                    Circle()
                        .fill(BTScreenTheme.captureEmerald)
                        .frame(width: 6, height: 6)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 2.2, height: 2.2)
                }
                .shadow(color: BTScreenTheme.captureEmerald, radius: 4)
                .offset(x: dotX, y: dotY)
                .allowsHitTesting(false)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .overlay {
            if item.isConnected || isDraggingThis {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        strokeColor,
                        lineWidth: (isCapturingThis || isDraggingThis || isSelected) ? 1.5 : 1.0
                    )
            } else {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        strokeColor,
                        style: StrokeStyle(lineWidth: 1.0, dash: [4, 2.5])
                    )
            }
        }
        .shadow(
            color: isCapturingThis
                ? BTScreenTheme.captureEmerald.opacity(0.45)
                : (isDraggingThis ? BTScreenTheme.brandCyan.opacity(0.40) : Color.black.opacity(0.28)),
            radius: (isCapturingThis || isDraggingThis) ? 8 : 3,
            x: 0,
            y: isDraggingThis ? 3 : 1
        )
        .scaleEffect(isDraggingThis ? 1.06 : 1.0)
        .contentShape(Rectangle().inset(by: -4))
        .position(x: rect.midX, y: rect.midY)
        .help("\(item.alias) · \(effectivePlacement.targetOS.displayName) · \(effectivePlacement.preset.displayName)\(effectivePlacement.isLandscape ? " 横屏" : " 竖屏") · Mac \(effectivePlacement.edge.displayName)")
        .onTapGesture {
            selectedInspectorID = item.id
            onSelectPrimary(item.id)
        }
        .gesture(
            DragGesture(minimumDistance: 3, coordinateSpace: .named(Self.canvasCoordinateSpace))
                .onChanged { value in
                    selectedInspectorID = item.id
                    let startCenter: CGPoint
                    if let session = dragSession, session.deviceID == item.id {
                        startCenter = session.startLogicalCenter
                    } else {
                        let fallbackSize = deviceLogicalSize(for: item.placement)
                        let baseRect = committedLogicalRects[item.id]
                            ?? CGRect(x: 80, y: -fallbackSize.height / 2, width: fallbackSize.width, height: fallbackSize.height)
                        startCenter = CGPoint(x: baseRect.midX, y: baseRect.midY)
                    }

                    let logicalDelta = transform.toLogicalDelta(value.translation)
                    let targetLogicalCenter = CGPoint(
                        x: startCenter.x + logicalDelta.width,
                        y: startCenter.y + logicalDelta.height
                    )

                    let snapped = snapPlacement(
                        for: item,
                        desiredLogicalCenter: targetLogicalCenter,
                        committedRects: committedLogicalRects
                    )

                    dragSession = ActiveDragSession(
                        deviceID: item.id,
                        startLogicalCenter: startCenter,
                        previewPlacement: snapped
                    )
                }
                .onEnded { _ in
                    if let session = dragSession, session.deviceID == item.id {
                        let committed = session.previewPlacement
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.84)) {
                            dragSession = nil
                            onUpdatePlacement(item.id, committed)
                        }
                    } else {
                        dragSession = nil
                    }
                }
        )
        .contextMenu {
            Button("设为主控设备") {
                selectedInspectorID = item.id
                onSelectPrimary(item.id)
            }

            Divider()

            Button {
                applyTargetOS(item.placement.targetOS == .windows ? .ios : .windows, to: item)
            } label: {
                Text(item.placement.targetOS == .windows ? "切换系统类型：iOS / iPadOS" : "切换系统类型：Windows 10 / 11")
            }

            let matchingPresets = item.placement.targetOS == .windows
                ? DeviceFormFactorPreset.windowsPresets
                : DeviceFormFactorPreset.iosPresets

            ForEach(matchingPresets, id: \.rawValue) { preset in
                Button {
                    var updated = item.placement
                    updated.preset = preset
                    updated.customWidthMM = nil
                    updated.customHeightMM = nil
                    updated.customLogicalWidth = nil
                    updated.customLogicalHeight = nil
                    onUpdatePlacement(item.id, updated)
                } label: {
                    HStack {
                        Text("设备尺寸：\(preset.displayName)")
                        if item.placement.preset == preset {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            if item.placement.targetOS != .windows {
                Button {
                    var updated = item.placement
                    updated.isLandscape.toggle()
                    onUpdatePlacement(item.id, updated)
                } label: {
                    Text(item.placement.isLandscape ? "切换为竖屏摆放" : "切换为横屏摆放")
                }
            }

            Divider()

            ForEach(ScreenEdge.allCases, id: \.rawValue) { edge in
                Button("吸附至 Mac \(edge.displayName)居中") {
                    var updated = item.placement
                    updated.anchorID = DeviceScreenPlacement.macAnchorID
                    updated.edge = edge
                    updated.offsetRatio = 0.5
                    onUpdatePlacement(item.id, updated)
                }
            }

            let chainCandidates = devices.filter { $0.id != item.id && !dependsOn(candidateID: $0.id, targetID: item.id) }
            if !chainCandidates.isEmpty {
                Divider()
                ForEach(chainCandidates) { anchorDevice in
                    Menu("串联吸附至「\(anchorDevice.alias)」") {
                        ForEach(ScreenEdge.allCases, id: \.rawValue) { edge in
                            Button(edge.displayName) {
                                var updated = item.placement
                                updated.anchorID = anchorDevice.id
                                updated.edge = edge
                                updated.offsetRatio = 0.5
                                onUpdatePlacement(item.id, updated)
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Glowing Connected Edge Seam

    private func seamGlowView(_ seam: SeamSegment) -> some View {
        let length = seam.isHorizontal
            ? max(abs(seam.end.x - seam.start.x), 6)
            : max(abs(seam.end.y - seam.start.y), 6)
        let midPoint = CGPoint(
            x: (seam.start.x + seam.end.x) / 2,
            y: (seam.start.y + seam.end.y) / 2
        )
        let isHighlighted = seam.isCapturingThis || (enableEdgeTransition && seam.isPrimary)

        return Capsule(style: .continuous)
            .fill(BTScreenTheme.captureEmerald.opacity(isHighlighted ? 0.96 : 0.65))
            .frame(
                width: seam.isHorizontal ? length : 3.2,
                height: seam.isHorizontal ? 3.2 : length
            )
            .shadow(
                color: BTScreenTheme.captureEmerald.opacity(isHighlighted ? 0.85 : 0.45),
                radius: seam.isCapturingThis ? 6 : 3.5
            )
            .position(midPoint)
            .allowsHitTesting(false)
    }

    // MARK: - Real-Scale Entry Range Readout & Quick Control Pill

    private func entryRangeBadge(
        placement: DeviceScreenPlacement,
        macLogicalRect: CGRect,
        deviceLogicalRect: CGRect
    ) -> some View {
        let rangeDescription: String = {
            guard placement.anchorID == DeviceScreenPlacement.macAnchorID else {
                return "真实比例 · 串联停靠(\(placement.edge.displayName))"
            }
            switch placement.edge {
            case .left, .right:
                let startPct = Int((max(0, (deviceLogicalRect.minY - macLogicalRect.minY) / max(macLogicalRect.height, 1)) * 100).rounded())
                let endPct = Int((min(1, (deviceLogicalRect.maxY - macLogicalRect.minY) / max(macLogicalRect.height, 1)) * 100).rounded())
                return "真实比例 · \(placement.edge.displayName) \(startPct)%–\(endPct)% 区域滑入"
            case .top, .bottom:
                let startPct = Int((max(0, (deviceLogicalRect.minX - macLogicalRect.minX) / max(macLogicalRect.width, 1)) * 100).rounded())
                let endPct = Int((min(1, (deviceLogicalRect.maxX - macLogicalRect.minX) / max(macLogicalRect.width, 1)) * 100).rounded())
                return "真实比例 · \(placement.edge.displayName) \(startPct)%–\(endPct)% 区域滑入"
            }
        }()

        return HStack(spacing: 5) {
            Circle()
                .fill(BTScreenTheme.captureEmerald)
                .frame(width: 5, height: 5)
            Text(rangeDescription)
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .foregroundStyle(Color.white.opacity(0.72))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(Capsule(style: .continuous).fill(Color.black.opacity(0.38)))
    }

    private func inspectorQuickPill(for item: CanvasDeviceItem) -> some View {
        let activePlacement = (dragSession?.deviceID == item.id)
            ? (dragSession?.previewPlacement ?? item.placement)
            : item.placement
        let isWindows = activePlacement.targetOS == .windows

        return HStack(spacing: 5) {
            Text(item.alias)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.92))
                .lineLimit(1)
                .frame(maxWidth: 96)

            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(width: 1, height: 12)

            // [iOS / Win] OS pill toggle for manual switching (especially useful for BLE-paired Windows PCs)
            HStack(spacing: 1.5) {
                osSegmentButton(label: "iOS", targetOS: .ios, item: item, isSelected: !isWindows)
                osSegmentButton(label: "Win", targetOS: .windows, item: item, isSelected: isWindows)
            }
            .padding(1.5)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.08))
            )
            .help("手动切换设备系统（iOS / Windows 快捷键与屏幕尺寸）")

            if isWindows {
                // Windows display form-factor selector: [14" / 16" / 24" / 27"]
                HStack(spacing: 2) {
                    ForEach(DeviceFormFactorPreset.windowsPresets, id: \.rawValue) { preset in
                        let isCurrentPreset = activePlacement.preset == preset
                        Button {
                            var updated = item.placement
                            updated.targetOS = .windows
                            updated.preset = preset
                            updated.isLandscape = true
                            updated.customWidthMM = nil
                            updated.customHeightMM = nil
                            updated.customLogicalWidth = nil
                            updated.customLogicalHeight = nil
                            withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                                onUpdatePlacement(item.id, updated)
                            }
                        } label: {
                            Text(preset.shortLabel)
                                .font(.system(size: 9.5, weight: isCurrentPreset ? .bold : .medium, design: .rounded))
                                .foregroundStyle(isCurrentPreset ? .white : Color.white.opacity(0.72))
                                .padding(.horizontal, 5)
                                .frame(height: 18)
                                .background {
                                    if isCurrentPreset {
                                        Capsule(style: .continuous)
                                            .fill(BTScreenTheme.brandCyan.opacity(0.85))
                                    }
                                }
                        }
                        .buttonStyle(.plain)
                        .help("切换为 \(preset.displayName)")
                    }
                }
                .padding(.horizontal, 2)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(0.07))
                )
            } else {
                // Toggle iPhone / iPad preset
                Button {
                    let nextPreset: DeviceFormFactorPreset = activePlacement.preset == .iphone ? .ipad : .iphone
                    var updated = item.placement
                    updated.targetOS = .ios
                    updated.preset = nextPreset
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        onUpdatePlacement(item.id, updated)
                    }
                } label: {
                    Text(activePlacement.preset.shortLabel)
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .foregroundStyle(BTScreenTheme.brandCyan)
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(
                            Capsule(style: .continuous)
                                .fill(BTScreenTheme.brandCyan.opacity(0.16))
                        )
                }
                .buttonStyle(.plain)
                .help("切换 iPhone / iPad 真实物理尺寸")

                // Toggle Portrait / Landscape
                Button {
                    var updated = item.placement
                    updated.isLandscape.toggle()
                    withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                        onUpdatePlacement(item.id, updated)
                    }
                } label: {
                    HStack(spacing: 2.5) {
                        Image(systemName: activePlacement.isLandscape ? "iphone.landscape" : "iphone")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(activePlacement.isLandscape ? "横屏" : "竖屏")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .foregroundStyle(Color.white.opacity(0.82))
                    .padding(.horizontal, 5.5)
                    .frame(height: 18)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.10))
                    )
                }
                .buttonStyle(.plain)
                .help("切换手机竖屏 / 横屏摆放方向")
            }

            // Quick-snap 左 / 右 / 上 / 下
            HStack(spacing: 2) {
                quickEdgeButton(label: "左", edge: .left, item: item, activePlacement: activePlacement)
                quickEdgeButton(label: "右", edge: .right, item: item, activePlacement: activePlacement)
                quickEdgeButton(label: "上", edge: .top, item: item, activePlacement: activePlacement)
                quickEdgeButton(label: "下", edge: .bottom, item: item, activePlacement: activePlacement)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 24)
        .background {
            Capsule(style: .continuous)
                .fill(Color.black.opacity(0.54))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
        }
    }

    private func osSegmentButton(
        label: String,
        targetOS: TargetOperatingSystem,
        item: CanvasDeviceItem,
        isSelected: Bool
    ) -> some View {
        Button {
            applyTargetOS(targetOS, to: item)
        } label: {
            Text(label)
                .font(.system(size: 9.5, weight: isSelected ? .bold : .medium, design: .rounded))
                .foregroundStyle(isSelected ? .white : Color.white.opacity(0.65))
                .padding(.horizontal, 5.5)
                .frame(height: 16)
                .background {
                    if isSelected {
                        Capsule(style: .continuous)
                            .fill(targetOS == .windows ? BTScreenTheme.brandCyan : BTScreenTheme.brandSapphire)
                    }
                }
        }
        .buttonStyle(.plain)
    }

    private func applyTargetOS(_ targetOS: TargetOperatingSystem, to item: CanvasDeviceItem) {
        guard item.placement.targetOS != targetOS else { return }
        var updated = item.placement
        updated.targetOS = targetOS
        if targetOS == .windows {
            if !updated.preset.isWindowsPreset {
                updated.preset = .windowsLaptop16
            }
            updated.isLandscape = true
        } else {
            if updated.preset.isWindowsPreset {
                updated.preset = .iphone
            }
            updated.isLandscape = false
            updated.customWidthMM = nil
            updated.customHeightMM = nil
            updated.customLogicalWidth = nil
            updated.customLogicalHeight = nil
        }
        withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
            onUpdatePlacement(item.id, updated)
        }
    }

    private func quickEdgeButton(
        label: String,
        edge: ScreenEdge,
        item: CanvasDeviceItem,
        activePlacement: DeviceScreenPlacement
    ) -> some View {
        let isCurrent = activePlacement.anchorID == DeviceScreenPlacement.macAnchorID && activePlacement.edge == edge
        return Button {
            var updated = item.placement
            updated.anchorID = DeviceScreenPlacement.macAnchorID
            updated.edge = edge
            updated.offsetRatio = 0.5
            withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                onUpdatePlacement(item.id, updated)
            }
        } label: {
            Text(label)
                .font(.system(size: 10, weight: isCurrent ? .bold : .medium))
                .foregroundStyle(isCurrent ? .white : Color.white.opacity(0.65))
                .frame(width: 18, height: 18)
                .background {
                    if isCurrent {
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(BTScreenTheme.brandSapphire)
                    }
                }
        }
        .buttonStyle(.plain)
        .help("吸附至 Mac \(edge.displayName)")
    }

    // MARK: - True-Scale Spatial Layout & Edge-Snap Math

    private var defaultMacLogicalRect: CGRect {
        let size = macBaseSize
        return CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    }

    /// Exact 1:1 physical-scale device size matching `VirtualDisplayRouter.resolveDockedDeviceSizeInMacPoints`.
    private func deviceLogicalSize(for placement: DeviceScreenPlacement) -> CGSize {
        let safeMac = safeMacLogicalSize
        let macRect = DisplayRect(
            x: 0,
            y: 0,
            width: Double(safeMac.width),
            height: Double(safeMac.height)
        )
        let physMM = (
            width: Double(macPhysicalSizeMM.width),
            height: Double(macPhysicalSizeMM.height)
        )
        let dockedInMacPts = VirtualDisplayRouter.resolveDockedDeviceSizeInMacPoints(
            macScreen: macRect,
            macPhysicalSizeMM: physMM,
            placement: placement
        )
        let scale = logicalUnitScale
        return CGSize(
            width: max(CGFloat(dockedInMacPts.width) * scale, 14),
            height: max(CGFloat(dockedInMacPts.height) * scale, 14)
        )
    }

    private func dependsOn(candidateID: String, targetID: String) -> Bool {
        var visited: Set<String> = []
        var cursor = candidateID
        while let dev = devices.first(where: { $0.id == cursor }) {
            if visited.contains(cursor) { return false }
            visited.insert(cursor)
            let parent = dev.placement.anchorID
            if parent == targetID { return true }
            if parent == DeviceScreenPlacement.macAnchorID { return false }
            cursor = parent
        }
        return false
    }

    private func resolveLogicalRects(
        overrideID: String?,
        overridePlacement: DeviceScreenPlacement?
    ) -> [String: CGRect] {
        var resolved: [String: CGRect] = [
            DeviceScreenPlacement.macAnchorID: defaultMacLogicalRect
        ]

        var pending = devices
        var madeProgress = true

        while !pending.isEmpty && madeProgress {
            madeProgress = false
            var remaining: [CanvasDeviceItem] = []

            for item in pending {
                let p = (item.id == overrideID ? overridePlacement : nil) ?? item.placement
                if let anchorRect = resolved[p.anchorID] {
                    resolved[item.id] = dockedLogicalRect(
                        anchorRect: anchorRect,
                        deviceSize: deviceLogicalSize(for: p),
                        edge: p.edge,
                        offsetRatio: p.offsetRatio
                    )
                    madeProgress = true
                } else {
                    remaining.append(item)
                }
            }
            pending = remaining
        }

        // Fallback any orphaned or cyclic anchor onto Mac so every device always renders cleanly
        let macRect = defaultMacLogicalRect
        for item in pending {
            let p = (item.id == overrideID ? overridePlacement : nil) ?? item.placement
            resolved[item.id] = dockedLogicalRect(
                anchorRect: macRect,
                deviceSize: deviceLogicalSize(for: p),
                edge: p.edge,
                offsetRatio: p.offsetRatio
            )
        }

        return resolved
    }

    private func dockedLogicalRect(
        anchorRect: CGRect,
        deviceSize: CGSize,
        edge: ScreenEdge,
        offsetRatio: Double
    ) -> CGRect {
        let clamped = CGFloat(min(max(offsetRatio, 0.0), 1.0))

        switch edge {
        case .left:
            let x = anchorRect.minX - Self.seamGap - deviceSize.width
            let y = alignedAxisOrigin(
                anchorMin: anchorRect.minY,
                anchorLength: anchorRect.height,
                childLength: deviceSize.height,
                ratio: clamped
            )
            return CGRect(x: x, y: y, width: deviceSize.width, height: deviceSize.height)

        case .right:
            let x = anchorRect.maxX + Self.seamGap
            let y = alignedAxisOrigin(
                anchorMin: anchorRect.minY,
                anchorLength: anchorRect.height,
                childLength: deviceSize.height,
                ratio: clamped
            )
            return CGRect(x: x, y: y, width: deviceSize.width, height: deviceSize.height)

        case .top:
            let x = alignedAxisOrigin(
                anchorMin: anchorRect.minX,
                anchorLength: anchorRect.width,
                childLength: deviceSize.width,
                ratio: clamped
            )
            let y = anchorRect.minY - Self.seamGap - deviceSize.height
            return CGRect(x: x, y: y, width: deviceSize.width, height: deviceSize.height)

        case .bottom:
            let x = alignedAxisOrigin(
                anchorMin: anchorRect.minX,
                anchorLength: anchorRect.width,
                childLength: deviceSize.width,
                ratio: clamped
            )
            let y = anchorRect.maxY + Self.seamGap
            return CGRect(x: x, y: y, width: deviceSize.width, height: deviceSize.height)
        }
    }

    private func alignedAxisOrigin(
        anchorMin: CGFloat,
        anchorLength: CGFloat,
        childLength: CGFloat,
        ratio: CGFloat
    ) -> CGFloat {
        // Use strictly non-negative monotonic span so dragging DOWN/RIGHT always increases `ratio`
        // smoothly even when a docked Windows display is larger than the Mac screen (`childLength > anchorLength`).
        let lowOrigin = min(anchorMin, anchorMin + anchorLength - childLength)
        let highOrigin = max(anchorMin, anchorMin + anchorLength - childLength)
        let span = highOrigin - lowOrigin
        if span >= 2 {
            return lowOrigin + span * ratio
        }
        let slideAllowance = max(childLength * 0.5, 1)
        let centeredOrigin = anchorMin + (anchorLength - childLength) / 2
        return centeredOrigin + (ratio - 0.5) * slideAllowance
    }

    private func computeRatioAlongEdge(
        anchorMin: CGFloat,
        anchorLength: CGFloat,
        childLength: CGFloat,
        desiredChildCenter: CGFloat
    ) -> Double {
        let lowOrigin = min(anchorMin, anchorMin + anchorLength - childLength)
        let highOrigin = max(anchorMin, anchorMin + anchorLength - childLength)
        let span = highOrigin - lowOrigin
        let desiredOrigin = desiredChildCenter - childLength / 2
        let rawRatio: CGFloat
        if span >= 2 {
            rawRatio = (desiredOrigin - lowOrigin) / span
        } else {
            let slideAllowance = max(childLength * 0.5, 1)
            let centeredOrigin = anchorMin + (anchorLength - childLength) / 2
            rawRatio = 0.5 + (desiredOrigin - centeredOrigin) / slideAllowance
        }

        let clamped = min(max(Double(rawRatio), 0.0), 1.0)
        if abs(clamped - 0.5) < 0.03 {
            return 0.5
        }
        return (clamped * 1000).rounded() / 1000
    }

    private func snapPlacement(
        for item: CanvasDeviceItem,
        desiredLogicalCenter: CGPoint,
        committedRects: [String: CGRect]
    ) -> DeviceScreenPlacement {
        let devSize = deviceLogicalSize(for: item.placement)

        var anchorIDs: [String] = [DeviceScreenPlacement.macAnchorID]
        for other in devices where other.id != item.id {
            if !dependsOn(candidateID: other.id, targetID: item.id),
               committedRects[other.id] != nil {
                anchorIDs.append(other.id)
            }
        }

        var bestPlacement = item.placement
        bestPlacement.anchorID = DeviceScreenPlacement.macAnchorID
        var bestScore = CGFloat.greatestFiniteMagnitude

        for anchorID in anchorIDs {
            guard let anchorRect = committedRects[anchorID] else { continue }

            for edge in ScreenEdge.allCases {
                let ratio: Double
                switch edge {
                case .left, .right:
                    ratio = computeRatioAlongEdge(
                        anchorMin: anchorRect.minY,
                        anchorLength: anchorRect.height,
                        childLength: devSize.height,
                        desiredChildCenter: desiredLogicalCenter.y
                    )
                case .top, .bottom:
                    ratio = computeRatioAlongEdge(
                        anchorMin: anchorRect.minX,
                        anchorLength: anchorRect.width,
                        childLength: devSize.width,
                        desiredChildCenter: desiredLogicalCenter.x
                    )
                }

                let candidateRect = dockedLogicalRect(
                    anchorRect: anchorRect,
                    deviceSize: devSize,
                    edge: edge,
                    offsetRatio: ratio
                )

                let dx = desiredLogicalCenter.x - candidateRect.midX
                let dy = desiredLogicalCenter.y - candidateRect.midY
                var score = hypot(dx, dy)

                for (otherID, otherRect) in committedRects where otherID != item.id {
                    let shrunkCandidate = candidateRect.insetBy(dx: 1.5, dy: 1.5)
                    if shrunkCandidate.intersects(otherRect) {
                        score += 140
                    }
                }

                if anchorID != DeviceScreenPlacement.macAnchorID {
                    score += 6
                }

                if score < bestScore {
                    bestScore = score
                    var candidate = item.placement
                    candidate.anchorID = anchorID
                    candidate.edge = edge
                    candidate.offsetRatio = ratio
                    bestPlacement = candidate
                }
            }
        }

        return bestPlacement
    }

    private func computeTransform(
        logicalRects: [String: CGRect],
        canvasSize: CGSize
    ) -> CanvasTransform {
        guard canvasSize.width > 20, canvasSize.height > 20 else {
            return CanvasTransform(
                scale: 1.0,
                macOriginCenter: CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
            )
        }

        var union = defaultMacLogicalRect
        for rect in logicalRects.values {
            union = union.union(rect)
        }

        let horizontalPadding: CGFloat = 24
        let topPadding: CGFloat = 10
        let bottomPadding: CGFloat = 34 // Leave clear room for bottom badges

        let availableWidth = max(canvasSize.width - horizontalPadding * 2, 80)
        let availableHeight = max(canvasSize.height - topPadding - bottomPadding, 72)

        let scaleX = availableWidth / max(union.width, 1)
        let scaleY = availableHeight / max(union.height, 1)
        let scale = min(1.08, min(scaleX, scaleY))

        let viewportCenter = CGPoint(
            x: canvasSize.width / 2,
            y: topPadding + availableHeight / 2
        )

        let macOriginCenter = CGPoint(
            x: viewportCenter.x - union.midX * scale,
            y: viewportCenter.y - union.midY * scale
        )

        return CanvasTransform(scale: scale, macOriginCenter: macOriginCenter)
    }

    private func computeActiveSeams(
        logicalRects: [String: CGRect],
        transform: CanvasTransform
    ) -> [SeamSegment] {
        var seams: [SeamSegment] = []

        for item in devices where item.isConnected || activeDeviceID == item.id {
            let p = (dragSession?.deviceID == item.id)
                ? (dragSession?.previewPlacement ?? item.placement)
                : item.placement

            let anchorID = logicalRects[p.anchorID] != nil ? p.anchorID : DeviceScreenPlacement.macAnchorID
            guard let anchorLogical = logicalRects[anchorID],
                  let childLogical = logicalRects[item.id] else {
                continue
            }

            let anchorRect = transform.toCanvas(anchorLogical)
            let childRect = transform.toCanvas(childLogical)
            let isCapturingThis = (activeDeviceID == item.id)

            switch p.edge {
            case .left, .right:
                let overlapMinY = max(anchorRect.minY, childRect.minY) + 1.5
                let overlapMaxY = min(anchorRect.maxY, childRect.maxY) - 1.5
                guard overlapMaxY > overlapMinY else { continue }
                let seamX = p.edge == .left
                    ? (anchorRect.minX + childRect.maxX) / 2
                    : (anchorRect.maxX + childRect.minX) / 2
                seams.append(
                    SeamSegment(
                        id: item.id,
                        start: CGPoint(x: seamX, y: overlapMinY),
                        end: CGPoint(x: seamX, y: overlapMaxY),
                        isHorizontal: false,
                        isCapturingThis: isCapturingThis,
                        isPrimary: item.isPrimary
                    )
                )

            case .top, .bottom:
                let overlapMinX = max(anchorRect.minX, childRect.minX) + 1.5
                let overlapMaxX = min(anchorRect.maxX, childRect.maxX) - 1.5
                guard overlapMaxX > overlapMinX else { continue }
                let seamY = p.edge == .top
                    ? (anchorRect.minY + childRect.maxY) / 2
                    : (anchorRect.maxY + childRect.minY) / 2
                seams.append(
                    SeamSegment(
                        id: item.id,
                        start: CGPoint(x: overlapMinX, y: seamY),
                        end: CGPoint(x: overlapMaxX, y: seamY),
                        isHorizontal: true,
                        isCapturingThis: isCapturingThis,
                        isPrimary: item.isPrimary
                    )
                )
            }
        }

        return seams
    }
}
