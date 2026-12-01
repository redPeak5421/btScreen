import SwiftUI
import UniformTypeIdentifiers
import BTScreenCore

public struct ConnectionView: View {
    @ObservedObject public var viewModel: AppViewModel
    public var onOpenPermissions: () -> Void
    public var onOpenGuide: () -> Void
    public var onOpenTransfer: () -> Void

    @State private var animateOrb = false
    @State private var isHeroDropTargeted = false

    public init(
        viewModel: AppViewModel,
        onOpenPermissions: @escaping () -> Void = {},
        onOpenGuide: @escaping () -> Void = {},
        onOpenTransfer: @escaping () -> Void = {}
    ) {
        self.viewModel = viewModel
        self.onOpenPermissions = onOpenPermissions
        self.onOpenGuide = onOpenGuide
        self.onOpenTransfer = onOpenTransfer
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "连接") {
                    HStack(spacing: 8) {
                        if viewModel.connectionState.isConnected {
                            Button {
                                viewModel.advertiseForAdditionalDevice()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus.radiowaves.left.and.right")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(viewModel.isBLEAdvertisingInBackground ? "可连新机" : "连新设备")
                                }
                            }
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                            .help("保持 BLE 广播，可在第 2 台 iPhone/iPad 蓝牙中同时连接本机")

                            Button("刷新 HID") {
                                viewModel.refreshBluetoothGattCache()
                            }
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                            .help("通知 iPhone 刷新蓝牙键鼠描述表")
                        }
                    }
                }

                if viewModel.permissions.accessibility != .granted {
                    permissionAttentionBar
                }

                heroControlCard
                DisplayCanvasView(
                    macScreenAspect: viewModel.macScreenAspectRatio,
                    devices: viewModel.canvasDeviceItems,
                    activeDeviceID: viewModel.isCapturing ? viewModel.resolvedPrimaryDeviceID : nil,
                    activeNormalizedCursor: viewModel.activeNormalizedShadowCursor,
                    enableEdgeTransition: $viewModel.settings.enableEdgeTransition,
                    enableCmdTabDeviceApps: $viewModel.settings.enableCmdTabDeviceApps,
                    onUpdatePlacement: { deviceID, placement in
                        viewModel.updateDevicePlacement(deviceID, placement: placement)
                    },
                    onSelectPrimary: { deviceID in
                        viewModel.selectPrimaryDevice(deviceID)
                    }
                )
                deviceListCard
                quickIOSControlStrip
                telemetryBar
            }
            .padding(BTScreenTheme.pagePadding)
        }
        .onAppear {
            animateOrb = true
        }
    }

    // MARK: - Compact Permission Bar

    private var permissionAttentionBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 15))
                .foregroundStyle(BTScreenTheme.warningAmber)

            Text("需开启「辅助功能」（更新后请将开关关开一次），以防系统抢占 ⌘⇧3/4")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 8)

            Button("打开设置") {
                viewModel.requestAccessibility()
                viewModel.openAccessibilitySettings()
            }
            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.cardCornerRadius, style: .continuous)
                .fill(BTScreenTheme.warningAmber.opacity(0.10))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(BTScreenTheme.warningAmber.opacity(0.32), lineWidth: 0.8)
        }
    }

    // MARK: - Hero Control Card

    private var heroControlCard: some View {
        HStack(spacing: 18) {
            connectionOrb

            VStack(alignment: .leading, spacing: 10) {
                // Status & HID channel pills
                HStack(spacing: 6) {
                    StatusBadgePill(
                        text: viewModel.statusBadgeTitle,
                        color: heroAccentColor,
                        isPulsing: viewModel.isCapturing || viewModel.isAdvertising
                    )

                    if viewModel.connectionState.isConnected {
                        StatusBadgePill(
                            text: viewModel.isMouseChannelReady ? "鼠标就绪" : "无鼠标",
                            color: viewModel.isMouseChannelReady ? BTScreenTheme.captureEmerald : BTScreenTheme.warningAmber,
                            icon: "cursorarrow"
                        )
                        StatusBadgePill(
                            text: viewModel.isKeyboardChannelReady ? "键盘就绪" : "无键盘",
                            color: viewModel.isKeyboardChannelReady ? BTScreenTheme.brandSapphire : BTScreenTheme.neutralSlate,
                            icon: "keyboard"
                        )
                    }
                }

                // Headline + concise 1-line subtitle
                VStack(alignment: .leading, spacing: 3) {
                    Text(heroHeadline)
                        .font(.system(size: 16.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(heroSubtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }

                // Uniform-height action buttons
                HStack(spacing: 8) {
                    if viewModel.canStartCapture {
                        Button {
                            viewModel.toggleCapture()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: viewModel.isCapturing ? "stop.circle.fill" : "keyboard.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                Text(viewModel.isCapturing ? "返回 Mac" : "开始接管")
                                HotkeyKeycapsView(
                                    combo: viewModel.settings.toggleHotkey,
                                    style: .accent,
                                    compact: true
                                )
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: viewModel.isCapturing ? .stop : .capture))

                        Button("断开") {
                            viewModel.disconnect()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                    } else {
                        Button {
                            if viewModel.isAdvertising {
                                viewModel.stopAdvertising()
                            } else {
                                viewModel.startAdvertising()
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(
                                    systemName: viewModel.isAdvertising
                                        ? "antenna.radiowaves.left.and.right.slash"
                                        : "antenna.radiowaves.left.and.right"
                                )
                                Text(viewModel.isAdvertising ? "停止广播" : "开启广播")
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: viewModel.isAdvertising ? .secondary : .primary))

                        if viewModel.isAdvertising {
                            Button("重新广播") {
                                viewModel.restartAdvertising()
                            }
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                        }

                        Button("iOS 设置") {
                            onOpenGuide()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                    }
                }
            }

            Spacer(minLength: 0)
        }
        .glassCard(
            padding: 18,
            highlighted: isHeroDropTargeted || viewModel.isCapturing || viewModel.connectionState.isConnected,
            accentColor: isHeroDropTargeted ? BTScreenTheme.brandCyan : heroAccentColor
        )
        .onDrop(of: [UTType.fileURL], isTargeted: $isHeroDropTargeted) { providers in
            handleHeroDroppedProviders(providers)
        }
    }

    private var connectionOrb: some View {
        ZStack {
            if viewModel.isCapturing || viewModel.isAdvertising {
                Circle()
                    .stroke(heroAccentColor.opacity(0.30), lineWidth: 1.5)
                    .frame(width: 68, height: 68)
                    .scaleEffect(animateOrb ? 1.22 : 0.92)
                    .opacity(animateOrb ? 0.0 : 0.80)
                    .animation(
                        .easeOut(duration: 2.0).repeatForever(autoreverses: false),
                        value: animateOrb
                    )
            }

            Circle()
                .fill(heroAccentColor.opacity(0.13))
                .frame(width: 70, height: 70)

            Circle()
                .fill(heroOrbGradient)
                .frame(width: 54, height: 54)
                .shadow(color: heroAccentColor.opacity(0.35), radius: 8, x: 0, y: 3)

            Image(systemName: heroOrbIcon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 78, height: 78)
    }

    // MARK: - Multi-Device List & Broadcast Mode Card

    private var deviceListCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SectionHeaderView(
                    title: "设备列表",
                    subtitle: "\(viewModel.connectedPeers.count) 在线 · \(viewModel.deviceListEntries.count) 已记录",
                    icon: "iphone"
                )

                Spacer(minLength: 6)

                routingModeSegmentedControl
            }

            if viewModel.settings.multiDeviceRoutingMode != .singlePrimary {
                HStack(spacing: 6) {
                    Image(systemName: "dot.radiowaves.up.forward")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(BTScreenTheme.brandCyan)
                    Text(viewModel.settings.multiDeviceRoutingMode.summaryText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 2)
            }

            if viewModel.deviceListEntries.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "iphone.slash")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    Text("尚未记录设备 · 在 iPhone「设置 › 蓝牙」连接「\(viewModel.hostBluetoothName)」后自动加入")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .frame(height: 44)
                .background {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.03))
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(viewModel.deviceListEntries) { entry in
                        DeviceListRowView(
                            entry: entry,
                            showSyncToggle: viewModel.settings.multiDeviceRoutingMode != .singlePrimary,
                            onSelectPrimary: { viewModel.selectPrimaryDevice(entry.id) },
                            onToggleSync: { viewModel.toggleDeviceSync(entry.id) },
                            onRename: { newName in viewModel.renameDevice(entry.id, newAlias: newName) },
                            onRemove: { viewModel.removeSavedDevice(entry.id) }
                        )
                    }
                }
            }
        }
        .glassCard()
    }

    private var routingModeSegmentedControl: some View {
        HStack(spacing: 3) {
            ForEach(MultiDeviceRoutingMode.allCases) { mode in
                let isSelected = viewModel.settings.multiDeviceRoutingMode == mode
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        viewModel.setMultiDeviceRoutingMode(mode)
                    }
                } label: {
                    Text(mode.shortTitle)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(mode == .singlePrimary ? BTScreenTheme.brandSapphire : BTScreenTheme.captureEmerald)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(mode.summaryText)
            }
        }
        .padding(3)
        .background {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }

    // MARK: - Quick iOS Control Strip

    private var quickIOSControlStrip: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: "快捷指令", icon: "bolt.fill")

            LazyVGrid(
                columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5),
                spacing: 10
            ) {
                ForEach(IOSQuickAction.allCases) { action in
                    QuickActionTileButton(
                        action: action,
                        isEnabled: viewModel.canStartCapture || action == .releaseAll
                    ) {
                        viewModel.sendIOSQuickAction(action)
                    }
                }
            }
        }
        .glassCard()
    }

    // MARK: - Compact Telemetry Bar

    private var telemetryBar: some View {
        HStack(spacing: 14) {
            HStack(spacing: 5) {
                StatusPulseDot(
                    color: viewModel.isCapturing ? BTScreenTheme.captureEmerald : BTScreenTheme.brandSapphire,
                    isPulsing: isRecentlyActive,
                    size: 6.5
                )
                .frame(width: 12, height: 12)
                Text("键盘")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("\(viewModel.keyboardPacketsSent)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .contentTransition(.numericText())
            }

            HStack(spacing: 5) {
                Text("鼠标")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Text("\(viewModel.pointerPacketsSent)")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .contentTransition(.numericText())
            }

            Spacer(minLength: 8)

            Text("零遥测 · 零按键日志")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 14)
        .frame(height: 40)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.cardCornerRadius, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
    }

    // MARK: - Visual Helpers

    private var isRecentlyActive: Bool {
        guard let last = viewModel.lastActivityPulse else { return false }
        return Date().timeIntervalSince(last) < 1.0
    }

    private var heroAccentColor: Color {
        if viewModel.isCapturing { return BTScreenTheme.captureEmerald }
        switch viewModel.connectionState {
        case .idle: return BTScreenTheme.neutralSlate
        case .advertising, .connecting: return BTScreenTheme.brandCyan
        case .connected: return BTScreenTheme.brandSapphire
        case .error: return BTScreenTheme.dangerCoral
        }
    }

    private var heroOrbGradient: LinearGradient {
        if viewModel.isCapturing { return BTScreenTheme.captureGradient }
        switch viewModel.connectionState {
        case .error: return BTScreenTheme.dangerGradient
        default: return BTScreenTheme.brandGradient
        }
    }

    private var heroOrbIcon: String {
        if viewModel.isCapturing { return "iphone.radiowaves.left.and.right" }
        switch viewModel.connectionState {
        case .idle: return "keyboard"
        case .advertising: return "antenna.radiowaves.left.and.right"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .connected: return "iphone"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var heroHeadline: String {
        if viewModel.isCapturing {
            return "正在控制 \(viewModel.activeTargetSummary)"
        }
        switch viewModel.connectionState {
        case .idle:
            return "蓝牙广播未开启"
        case .advertising:
            return "等待设备连接「\(viewModel.hostBluetoothName)」"
        case .connecting:
            return "正在连接设备..."
        case .connected:
            if viewModel.connectedPeers.count >= 2 {
                return "已连 \(viewModel.connectedPeers.count) 台设备 · 主控 \(viewModel.activePrimaryAlias)"
            }
            return "\(viewModel.activePrimaryAlias) 已连接"
        case .error:
            return "蓝牙连接异常"
        }
    }

    private var heroSubtitle: String {
        if viewModel.isCapturing {
            if viewModel.connectedPeers.count >= 2 {
                return "按 \(viewModel.settings.switchDeviceHotkey.displayString) 秒切主设备 · \(viewModel.settings.toggleHotkey.displayString) 返回 Mac"
            }
            return "按 \(viewModel.settings.toggleHotkey.displayString) 或三击 Esc 返回 Mac"
        }
        switch viewModel.connectionState {
        case .idle:
            return "开启广播后，在多台 iPhone/iPad「设置 → 蓝牙」点击「\(viewModel.hostBluetoothName)」即可同时接入"
        case .advertising:
            return "在 iPhone / iPad「设置 → 蓝牙」中点击本机电脑名配对"
        case .connecting:
            return "正在建立 BLE 键鼠通道"
        case .connected:
            if viewModel.connectedPeers.count >= 2 {
                return "可在下方切换主设备，或开启「键盘同输」同时向多台设备打字"
            }
            return "支持第 2 台手机在蓝牙中直接连接本机，随时秒切或同步打字（可直接拖入文件投送）"
        case .error(let msg):
            return msg
        }
    }

    private func handleHeroDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }

        final class URLCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var urls: [URL] = []
            func append(_ url: URL) {
                lock.lock()
                defer { lock.unlock() }
                if !urls.contains(url) { urls.append(url) }
            }
            func all() -> [URL] {
                lock.lock()
                defer { lock.unlock() }
                return urls
            }
        }

        let collector = URLCollector()
        let group = DispatchGroup()
        for provider in matching {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL {
                    collector.append(url)
                    group.leave()
                } else {
                    provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                        if let data,
                           let fallbackURL = URL(dataRepresentation: data, relativeTo: nil),
                           fallbackURL.isFileURL {
                            collector.append(fallbackURL)
                        }
                        group.leave()
                    }
                }
            }
        }
        group.notify(queue: .main) {
            let urls = collector.all()
            if !urls.isEmpty {
                viewModel.dropFiles(urls)
            }
        }
        return true
    }
}

// MARK: - Device List Row

private struct DeviceListRowView: View {
    let entry: DeviceListEntry
    let showSyncToggle: Bool
    let onSelectPrimary: () -> Void
    let onToggleSync: () -> Void
    let onRename: (String) -> Void
    let onRemove: () -> Void

    @State private var isEditingName = false
    @State private var draftName = ""
    @State private var isHovered = false

    private var rowDotColor: Color {
        guard entry.isConnected else { return BTScreenTheme.neutralSlate.opacity(0.55) }
        if entry.isPrimary { return BTScreenTheme.captureEmerald }
        if entry.isReceivingKeyboard { return BTScreenTheme.brandCyan }
        return BTScreenTheme.brandSapphire
    }

    private var roleBadge: (text: String, color: Color) {
        if !entry.isConnected {
            return entry.isPrimary ? ("预设主控 · 离线", BTScreenTheme.neutralSlate) : ("离线", BTScreenTheme.neutralSlate)
        }
        if entry.isPrimary {
            return ("主控", BTScreenTheme.captureEmerald)
        }
        if entry.isReceivingKeyboard {
            return ("同输中", BTScreenTheme.brandCyan)
        }
        return ("待命", BTScreenTheme.brandSapphire)
    }

    var body: some View {
        HStack(spacing: 10) {
            StatusPulseDot(
                color: rowDotColor,
                isPulsing: entry.isConnected && (entry.isPrimary || entry.isReceivingKeyboard),
                size: 7
            )
            .frame(width: 14, height: 14)

            Image(systemName: entry.isConnected ? "iphone.radiowaves.left.and.right" : "iphone")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(entry.isConnected ? BTScreenTheme.brandSapphire : .secondary)
                .frame(width: 18)

            if isEditingName {
                TextField("设备名称", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5))
                    .frame(maxWidth: 180)
                    .onSubmit {
                        commitRename()
                    }

                Button("保存") {
                    commitRename()
                }
                .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
            } else {
                Text(entry.alias)
                    .font(.system(size: 13, weight: entry.isPrimary ? .semibold : .medium))
                    .foregroundStyle(entry.isConnected ? .primary : .secondary)
                    .lineLimit(1)

                StatusBadgePill(text: roleBadge.text, color: roleBadge.color)

                if entry.isConnected {
                    HStack(spacing: 4) {
                        if entry.keyboardReady {
                            Image(systemName: "keyboard")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        if entry.mouseReady {
                            Image(systemName: "cursorarrow")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Spacer(minLength: 6)

            if !isEditingName {
                if showSyncToggle {
                    Button(action: onToggleSync) {
                        HStack(spacing: 4) {
                            Image(systemName: entry.syncEnabled ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(entry.syncEnabled ? BTScreenTheme.captureEmerald : .secondary)
                            Text("同输")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(entry.syncEnabled ? .primary : .secondary)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(
                            Capsule(style: .continuous)
                                .fill(entry.syncEnabled ? BTScreenTheme.captureEmerald.opacity(0.12) : Color.primary.opacity(0.04))
                        )
                    }
                    .buttonStyle(.plain)
                    .help("勾选后在「键盘同输 / 键鼠同步」模式下同步接收输入")
                }

                if !entry.isPrimary {
                    Button("设为主控", action: onSelectPrimary)
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }

                Menu {
                    Button("重命名") {
                        draftName = entry.alias
                        isEditingName = true
                    }
                    if !entry.isPrimary {
                        Button("设为主控设备", action: onSelectPrimary)
                    }
                    Divider()
                    Button("移除记录", role: .destructive, action: onRemove)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(
                    entry.isPrimary && entry.isConnected
                        ? BTScreenTheme.captureEmerald.opacity(0.07)
                        : (isHovered ? Color.primary.opacity(0.05) : Color.primary.opacity(0.03))
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(
                    entry.isPrimary && entry.isConnected
                        ? BTScreenTheme.captureEmerald.opacity(0.32)
                        : Color.primary.opacity(0.07),
                    lineWidth: 0.75
                )
        }
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private func commitRename() {
        let trimmed = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            onRename(trimmed)
        }
        isEditingName = false
    }
}

// MARK: - Uniform-Height Quick Action Tile

private struct QuickActionTileButton: View {
    let action: IOSQuickAction
    let isEnabled: Bool
    let perform: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: perform) {
            VStack(spacing: 5) {
                Image(systemName: action.iconName)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(
                        action == .releaseAll
                            ? BTScreenTheme.warningAmber
                            : (isEnabled ? BTScreenTheme.brandSapphire : .secondary)
                    )
                    .frame(height: 18)

                Text(action.title)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(action.subtitle)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 68)
            .background {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .fill(
                        isHovered && isEnabled
                            ? BTScreenTheme.brandSapphire.opacity(0.10)
                            : Color.primary.opacity(0.035)
                    )
            }
            .overlay {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .strokeBorder(
                        isHovered && isEnabled
                            ? BTScreenTheme.brandSapphire.opacity(0.30)
                            : Color.primary.opacity(0.07),
                        lineWidth: 0.75
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.42)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
