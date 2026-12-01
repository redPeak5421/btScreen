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

// MARK: - Interactive Multi-Screen Arrangement Canvas

public struct DisplayCanvasView: View {
    public var macScreenAspect: CGFloat
    public var devices: [CanvasDeviceItem]
    public var activeDeviceID: String?
    public var activeNormalizedCursor: CGPoint?
    @Binding public var enableEdgeTransition: Bool
    @Binding public var enableCmdTabDeviceApps: Bool
    public var onUpdatePlacement: (_ deviceID: String, _ newPlacement: DeviceScreenPlacement) -> Void
    public var onSelectPrimary: (_ deviceID: String) -> Void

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
            let safeScale = max(scale, 0.25)
            return CGSize(
                width: canvasTranslation.width / safeScale,
                height: canvasTranslation.height / safeScale
            )
        }
    }

    private static let canvasCoordinateSpace = "BTScreenDisplayBlueprintCanvas"
    private static let canvasHeight: CGFloat = 210
    private static let seamGap: CGFloat = 2.5

    public init(
        macScreenAspect: CGFloat = 16.0 / 10.0,
        devices: [CanvasDeviceItem],
        activeDeviceID: String? = nil,
        activeNormalizedCursor: CGPoint? = nil,
        enableEdgeTransition: Binding<Bool>,
        enableCmdTabDeviceApps: Binding<Bool>,
        onUpdatePlacement: @escaping (_ deviceID: String, _ newPlacement: DeviceScreenPlacement) -> Void,
        onSelectPrimary: @escaping (_ deviceID: String) -> Void
    ) {
        self.macScreenAspect = macScreenAspect
        self.devices = devices
        self.activeDeviceID = activeDeviceID
        self.activeNormalizedCursor = activeNormalizedCursor
        self._enableEdgeTransition = enableEdgeTransition
        self._enableCmdTabDeviceApps = enableCmdTabDeviceApps
        self.onUpdatePlacement = onUpdatePlacement
        self.onSelectPrimary = onSelectPrimary
    }

    private var isCapturingAnyDevice: Bool {
        activeDeviceID != nil
    }

    private var macBaseSize: CGSize {
        let clampedAspect = min(max(macScreenAspect, 1.25), 2.15)
        let height: CGFloat = 86
        let width = (height * clampedAspect).rounded()
        return CGSize(width: width, height: height)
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
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(
                title: "多屏排列画板",
                subtitle: "拖拽手机吸附屏幕四边 · 鼠标滑过边缘自动接管",
                icon: "display.2"
            ) {
                if isCapturingAnyDevice {
                    StatusBadgePill(
                        text: "跨屏接管中",
                        color: BTScreenTheme.captureEmerald,
                        isPulsing: true
                    )
                }
            }

            blueprintCanvas
                .frame(height: Self.canvasHeight)

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                spacing: 10
            ) {
                canvasToggleRow("滑过屏幕边缘自动切换", isOn: $enableEdgeTransition)
                canvasToggleRow("⌘+Tab 显示独立手机应用", isOn: $enableCmdTabDeviceApps)
            }
        }
        .glassCard()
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
            let macCanvasRect = transform.toCanvas(
                liveRects[DeviceScreenPlacement.macAnchorID] ?? defaultMacLogicalRect
            )
            let activeSeams = computeActiveSeams(logicalRects: liveRects, transform: transform)

            ZStack(alignment: .topLeading) {
                blueprintBackground

                // Glowing emerald seams on active connected edges
                ForEach(activeSeams) { seam in
                    seamGlowView(seam)
                }

                // Central Mac screen
                macDisplayTile(rect: macCanvasRect)

                // Empty-state ghost hint on right edge when no devices are saved yet
                if devices.isEmpty {
                    ghostPhonePlaceholder(macRect: macCanvasRect)
                }

                // Docked iPhone / iPad tiles
                ForEach(devices) { item in
                    if let logicalRect = liveRects[item.id] {
                        let tileRect = transform.toCanvas(logicalRect)
                        let effectivePlacement = (dragSession?.deviceID == item.id)
                            ? (dragSession?.previewPlacement ?? item.placement)
                            : item.placement

                        deviceTile(
                            item: item,
                            effectivePlacement: effectivePlacement,
                            rect: tileRect,
                            isDraggingThis: dragSession?.deviceID == item.id,
                            committedLogicalRects: committedRects,
                            transform: transform
                        )
                    }
                }

                // Compact quick-control pill in bottom-right corner of blueprint
                if let target = inspectedDevice {
                    inspectorQuickPill(for: target)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .padding(8)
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
                let dotRadius: CGFloat = 0.85
                let dotColor = Color.white.opacity(0.085)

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

    // MARK: - Central Mac Display Tile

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

            // Subtle macOS menu bar strip
            VStack(spacing: 0) {
                Rectangle()
                    .fill(Color.white.opacity(isMacActive ? 0.12 : 0.05))
                    .frame(height: 6)
                Spacer(minLength: 0)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(spacing: 4) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isMacActive ? BTScreenTheme.brandCyan : Color.white.opacity(0.65))

                Text("Mac")
                    .font(.system(size: 12, weight: .bold, design: .rounded))
                    .foregroundStyle(isMacActive ? .white : Color.white.opacity(0.70))
            }
        }
        .frame(width: rect.width, height: rect.height)
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(borderColor, lineWidth: isMacActive ? 1.5 : 0.9)
        }
        .shadow(
            color: isMacActive ? BTScreenTheme.brandSapphire.opacity(0.32) : Color.black.opacity(0.25),
            radius: isMacActive ? 9 : 4,
            x: 0,
            y: 2
        )
        .position(x: rect.midX, y: rect.midY)
        .allowsHitTesting(false)
    }

    private func ghostPhonePlaceholder(macRect: CGRect) -> some View {
        let ghostSize = baseLogicalSize(for: .iphone)
        let ghostCenter = CGPoint(
            x: macRect.maxX + Self.seamGap + ghostSize.width / 2,
            y: macRect.midY
        )

        return ZStack {
            VStack(spacing: 4) {
                Image(systemName: "iphone")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.35))
            }
            .frame(width: ghostSize.width, height: ghostSize.height)
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        Color.white.opacity(0.20),
                        style: StrokeStyle(lineWidth: 1, dash: [4, 3])
                    )
            }
            .position(ghostCenter)

            Text("配对后拖拽手机磁吸四边")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Color.white.opacity(0.45))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
        }
        .allowsHitTesting(false)
    }

    // MARK: - Docked Mobile Device Tile

    private func deviceTile(
        item: CanvasDeviceItem,
        effectivePlacement: DeviceScreenPlacement,
        rect: CGRect,
        isDraggingThis: Bool,
        committedLogicalRects: [String: CGRect],
        transform: CanvasTransform
    ) -> some View {
        let isCapturingThis = (activeDeviceID == item.id)
        let isSelected = (inspectedDevice?.id == item.id)

        let strokeColor: Color = {
            if isCapturingThis { return BTScreenTheme.captureEmerald }
            if isDraggingThis { return BTScreenTheme.brandCyan }
            if item.isConnected && item.isPrimary { return BTScreenTheme.captureEmerald.opacity(0.82) }
            if item.isConnected { return BTScreenTheme.brandSapphire.opacity(0.85) }
            return Color.white.opacity(0.28)
        }()

        return ZStack {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            isCapturingThis
                                ? BTScreenTheme.captureEmerald.opacity(0.30)
                                : (item.isConnected
                                    ? BTScreenTheme.brandSapphire.opacity(item.isPrimary ? 0.25 : 0.16)
                                    : Color.white.opacity(0.05)),
                            Color(red: 0.09, green: 0.12, blue: 0.18)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

            // Dynamic Island / camera notch + label
            VStack(spacing: 3) {
                Capsule(style: .continuous)
                    .fill(Color.white.opacity(0.25))
                    .frame(width: min(rect.width * 0.36, 14), height: 2.5)
                    .padding(.top, 4)

                Spacer(minLength: 0)

                Circle()
                    .fill(
                        isCapturingThis
                            ? BTScreenTheme.captureEmerald
                            : (item.isConnected
                                ? (item.isPrimary ? BTScreenTheme.captureEmerald : BTScreenTheme.brandCyan)
                                : BTScreenTheme.neutralSlate)
                    )
                    .frame(width: 5, height: 5)

                Text(shortTileLabel(item.alias))
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(item.isConnected ? .white : Color.white.opacity(0.55))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 2)

                Spacer(minLength: 2)
            }

            // Live shadow cursor dot inside active phone when capturing
            if isCapturingThis, let normCursor = activeNormalizedCursor {
                let clampedX = min(max(normCursor.x, 0.0), 1.0)
                let clampedY = min(max(normCursor.y, 0.0), 1.0)
                let insetX: CGFloat = 5
                let insetY: CGFloat = 6
                let innerW = max(rect.width - insetX * 2, 2)
                let innerH = max(rect.height - insetY * 2, 2)
                let dotX = -rect.width / 2 + insetX + clampedX * innerW
                let dotY = -rect.height / 2 + insetY + clampedY * innerH

                ZStack {
                    Circle()
                        .fill(BTScreenTheme.captureEmerald.opacity(0.45))
                        .frame(width: 12, height: 12)
                    Circle()
                        .fill(BTScreenTheme.captureEmerald)
                        .frame(width: 6.5, height: 6.5)
                    Circle()
                        .fill(Color.white)
                        .frame(width: 2.5, height: 2.5)
                }
                .shadow(color: BTScreenTheme.captureEmerald, radius: 4)
                .offset(x: dotX, y: dotY)
                .allowsHitTesting(false)
            }
        }
        .frame(width: rect.width, height: rect.height)
        .overlay {
            if item.isConnected || isDraggingThis {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(
                        strokeColor,
                        lineWidth: (isCapturingThis || isDraggingThis || isSelected) ? 1.5 : 1.0
                    )
            } else {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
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
        .scaleEffect(isDraggingThis ? 1.05 : 1.0)
        .position(x: rect.midX, y: rect.midY)
        .help("\(item.alias) · \(effectivePlacement.preset.displayName) · \(effectivePlacement.edge.displayName)")
        .onTapGesture {
            selectedInspectorID = item.id
            onSelectPrimary(item.id)
        }
        .gesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(Self.canvasCoordinateSpace))
                .onChanged { value in
                    selectedInspectorID = item.id
                    let startCenter: CGPoint
                    if let session = dragSession, session.deviceID == item.id {
                        startCenter = session.startLogicalCenter
                    } else {
                        let baseRect = committedLogicalRects[item.id] ?? CGRect(x: 80, y: -35, width: 34, height: 70)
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
                        withAnimation(.spring(response: 0.26, dampingFraction: 0.82)) {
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

            ForEach(DeviceFormFactorPreset.allCases, id: \.rawValue) { preset in
                Button {
                    var updated = item.placement
                    updated.preset = preset
                    onUpdatePlacement(item.id, updated)
                } label: {
                    HStack {
                        Text("尺寸比例：\(preset.displayName)")
                        if item.placement.preset == preset {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Divider()

            ForEach(ScreenEdge.allCases, id: \.rawValue) { edge in
                Button("快速吸附至 Mac \(edge.displayName)") {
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
            ? max(abs(seam.end.x - seam.start.x), 8)
            : max(abs(seam.end.y - seam.start.y), 8)
        let midPoint = CGPoint(
            x: (seam.start.x + seam.end.x) / 2,
            y: (seam.start.y + seam.end.y) / 2
        )
        let isHighlighted = seam.isCapturingThis || (enableEdgeTransition && seam.isPrimary)

        return Capsule(style: .continuous)
            .fill(BTScreenTheme.captureEmerald.opacity(isHighlighted ? 0.95 : 0.65))
            .frame(
                width: seam.isHorizontal ? length : 3.0,
                height: seam.isHorizontal ? 3.0 : length
            )
            .shadow(
                color: BTScreenTheme.captureEmerald.opacity(isHighlighted ? 0.85 : 0.45),
                radius: seam.isCapturingThis ? 6 : 3.5
            )
            .position(midPoint)
            .allowsHitTesting(false)
    }

    // MARK: - Selected Phone Compact Pill

    private func inspectorQuickPill(for item: CanvasDeviceItem) -> some View {
        let activePlacement = (dragSession?.deviceID == item.id)
            ? (dragSession?.previewPlacement ?? item.placement)
            : item.placement

        return HStack(spacing: 5) {
            Text(item.alias)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))
                .lineLimit(1)
                .frame(maxWidth: 82)

            Rectangle()
                .fill(Color.white.opacity(0.16))
                .frame(width: 1, height: 12)

            // Toggle iPhone / iPad preset
            Button {
                let nextPreset: DeviceFormFactorPreset = activePlacement.preset == .iphone ? .ipad : .iphone
                var updated = item.placement
                updated.preset = nextPreset
                withAnimation(.spring(response: 0.24, dampingFraction: 0.84)) {
                    onUpdatePlacement(item.id, updated)
                }
            } label: {
                Text(activePlacement.preset.displayName)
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
            .help("切换 iPhone / iPad 屏幕比例")

            // Quick-snap 左 / 右 / 上 / 下
            HStack(spacing: 2) {
                quickEdgeButton(label: "左", edge: .left, item: item, activePlacement: activePlacement)
                quickEdgeButton(label: "右", edge: .right, item: item, activePlacement: activePlacement)
                quickEdgeButton(label: "上", edge: .top, item: item, activePlacement: activePlacement)
                quickEdgeButton(label: "下", edge: .bottom, item: item, activePlacement: activePlacement)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 25)
        .background {
            Capsule(style: .continuous)
                .fill(Color.black.opacity(0.48))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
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

    // MARK: - Bottom Toggle Tile

    private func canvasToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(height: BTScreenTheme.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
        }
    }

    // MARK: - Spatial Layout & Edge-Snap Math

    private var defaultMacLogicalRect: CGRect {
        let size = macBaseSize
        return CGRect(x: -size.width / 2, y: -size.height / 2, width: size.width, height: size.height)
    }

    private func baseLogicalSize(for preset: DeviceFormFactorPreset) -> CGSize {
        switch preset {
        case .iphone:
            return CGSize(width: 34, height: 70)
        case .ipad:
            return CGSize(width: 54, height: 74)
        }
    }

    private func shortTileLabel(_ alias: String) -> String {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > 8 else { return trimmed }
        return String(trimmed.prefix(7)) + "…"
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
                        deviceSize: baseLogicalSize(for: p.preset),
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
                deviceSize: baseLogicalSize(for: p.preset),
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
        let span = anchorLength - childLength
        if abs(span) >= 6 {
            return anchorMin + span * ratio
        }
        // When anchor and child have nearly identical edge length (e.g. phone chained to phone),
        // allow subtle +/-25% sliding while keeping 0.5 centered
        let slideAllowance = childLength * 0.5
        return (anchorMin + (anchorLength - childLength) / 2) + (ratio - 0.5) * slideAllowance
    }

    private func computeRatioAlongEdge(
        anchorMin: CGFloat,
        anchorLength: CGFloat,
        childLength: CGFloat,
        desiredChildCenter: CGFloat
    ) -> Double {
        let span = anchorLength - childLength
        let rawRatio: CGFloat
        if abs(span) >= 6 {
            let desiredOrigin = desiredChildCenter - childLength / 2
            rawRatio = (desiredOrigin - anchorMin) / span
        } else {
            let slideAllowance = max(childLength * 0.5, 1)
            let centeredOrigin = anchorMin + (anchorLength - childLength) / 2
            let desiredOrigin = desiredChildCenter - childLength / 2
            rawRatio = 0.5 + (desiredOrigin - centeredOrigin) / slideAllowance
        }

        let clamped = min(max(Double(rawRatio), 0.0), 1.0)
        // Subtle center magnetic detent so 50% alignment feels effortless
        if abs(clamped - 0.5) < 0.035 {
            return 0.5
        }
        return (clamped * 1000).rounded() / 1000
    }

    private func snapPlacement(
        for item: CanvasDeviceItem,
        desiredLogicalCenter: CGPoint,
        committedRects: [String: CGRect]
    ) -> DeviceScreenPlacement {
        let preset = item.placement.preset
        let devSize = baseLogicalSize(for: preset)

        // Candidate anchors: "mac" plus any non-dependent placed device
        var anchorIDs: [String] = [DeviceScreenPlacement.macAnchorID]
        for other in devices where other.id != item.id {
            if !dependsOn(candidateID: other.id, targetID: item.id),
               committedRects[other.id] != nil {
                anchorIDs.append(other.id)
            }
        }

        var bestPlacement = DeviceScreenPlacement(
            anchorID: DeviceScreenPlacement.macAnchorID,
            edge: item.placement.edge,
            offsetRatio: item.placement.offsetRatio,
            preset: preset
        )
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

                // Penalize overlapping Mac or another stationary screen
                for (otherID, otherRect) in committedRects where otherID != item.id {
                    let shrunkCandidate = candidateRect.insetBy(dx: 2, dy: 2)
                    if shrunkCandidate.intersects(otherRect) {
                        score += 140
                    }
                }

                // Prefer direct Mac docking unless chaining onto an outer device is distinctly closer
                if anchorID != DeviceScreenPlacement.macAnchorID {
                    score += 6
                }

                if score < bestScore {
                    bestScore = score
                    bestPlacement = DeviceScreenPlacement(
                        anchorID: anchorID,
                        edge: edge,
                        offsetRatio: ratio,
                        preset: preset
                    )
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

        let horizontalPadding: CGFloat = 28
        let topPadding: CGFloat = 14
        let bottomPadding: CGFloat = devices.isEmpty ? 14 : 34 // Keep room for bottom-right quick pill

        let availableWidth = max(canvasSize.width - horizontalPadding * 2, 80)
        let availableHeight = max(canvasSize.height - topPadding - bottomPadding, 80)

        let scaleX = availableWidth / max(union.width, 1)
        let scaleY = availableHeight / max(union.height, 1)
        let scale = min(1.0, min(scaleX, scaleY))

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
                let overlapMinY = max(anchorRect.minY, childRect.minY) + 3
                let overlapMaxY = min(anchorRect.maxY, childRect.maxY) - 3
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
                let overlapMinX = max(anchorRect.minX, childRect.minX) + 3
                let overlapMaxX = min(anchorRect.maxX, childRect.maxX) - 3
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
