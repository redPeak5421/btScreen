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
                PageHeaderView(title: "设备连接") {
                    if viewModel.connectionState.isConnected {
                        Button {
                            viewModel.advertiseForAdditionalDevice()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(viewModel.isBLEAdvertisingInBackground ? "等待新手机接入…" : "连接第 2 台手机")
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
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

                if !viewModel.deviceListEntries.isEmpty {
                    deviceListCard
                }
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

            Text("请开启「辅助功能」权限（更新软件后把开关重开一次即可），以启用全局快捷键与滑屏控制")
                .font(.system(size: 12, weight: .medium))
                .lineLimit(2)

            Spacer(minLength: 8)

            Button("去开启") {
                viewModel.requestAccessibility()
                viewModel.openAccessibilitySettings()
            }
            .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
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
                HStack(spacing: 6) {
                    StatusBadgePill(
                        text: heroBadgeText,
                        color: heroAccentColor,
                        isPulsing: viewModel.isCapturing || viewModel.isAdvertising
                    )
                }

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

                HStack(spacing: 8) {
                    if viewModel.canStartCapture {
                        Button {
                            viewModel.toggleCapture()
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: viewModel.isCapturing ? "stop.circle.fill" : "keyboard.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                Text(viewModel.isCapturing ? "返回电脑" : "开始控制手机")
                                HotkeyKeycapsView(
                                    combo: viewModel.settings.toggleHotkey,
                                    style: .accent,
                                    compact: true
                                )
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: viewModel.isCapturing ? .stop : .capture))

                        Button("断开连接") {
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
                                        ? "pause.circle"
                                        : "antenna.radiowaves.left.and.right"
                                )
                                Text(viewModel.isAdvertising ? "暂停等待" : "开启手机连接")
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: viewModel.isAdvertising ? .secondary : .primary))

                        if viewModel.isAdvertising {
                            Button("刷新广播") {
                                viewModel.restartAdvertising()
                            }
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                        }

                        if case .error = viewModel.connectionState {
                            Button("蓝牙权限设置") {
                                viewModel.openBluetoothSettings()
                            }
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                        }

                        Button("手机设置指南") {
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

    // MARK: - Device List Card (Only shown when devices exist)

    private var deviceListCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                SectionHeaderView(
                    title: "已配对手机",
                    subtitle: "\(viewModel.connectedPeers.count) 台在线",
                    icon: "iphone"
                )

                Spacer(minLength: 6)

                if viewModel.deviceListEntries.count >= 2 {
                    routingModeSegmentedControl
                }
            }

            VStack(spacing: 8) {
                ForEach(viewModel.deviceListEntries) { entry in
                    DeviceListRowView(
                        entry: entry,
                        showSyncToggle: viewModel.deviceListEntries.count >= 2 && viewModel.settings.multiDeviceRoutingMode != .singlePrimary,
                        canSelectPrimary: viewModel.deviceListEntries.count >= 2 && !entry.isPrimary,
                        onSelectPrimary: { viewModel.selectPrimaryDevice(entry.id) },
                        onToggleSync: { viewModel.toggleDeviceSync(entry.id) },
                        onRename: { newName in viewModel.renameDevice(entry.id, newAlias: newName) },
                        onRemove: { viewModel.removeSavedDevice(entry.id) }
                    )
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
            }
        }
        .padding(3)
        .background {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }

    // MARK: - Visual Helpers

    private var heroBadgeText: String {
        if viewModel.isCapturing { return "正在控制手机" }
        switch viewModel.connectionState {
        case .idle: return "未开启"
        case .advertising: return "等待手机连接"
        case .connecting: return "连接中"
        case .connected: return "已连接"
        case .error: return "连接异常"
        }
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
            return "尚未开启手机连接"
        case .advertising:
            return "在手机蓝牙点「\(viewModel.hostBluetoothName)」（或「btScreen」）"
        case .connecting:
            return "正在连接手机…"
        case .connected:
            if viewModel.connectedPeers.count >= 2 {
                return "已连接 \(viewModel.connectedPeers.count) 台手机 · 当前控制 \(viewModel.activePrimaryAlias)"
            }
            return "\(viewModel.activePrimaryAlias) 已就绪"
        case .error:
            return "蓝牙连接遇到问题"
        }
    }

    private var heroSubtitle: String {
        if viewModel.isCapturing {
            return "鼠标往回滑出屏幕边缘，或按 \(viewModel.settings.toggleHotkey.displayString) 即可返回电脑"
        }
        switch viewModel.connectionState {
        case .idle:
            return "点击下方「开启手机连接」，然后在手机「设置 › 蓝牙」最底部点击本机名称连接"
        case .advertising:
            return "无需在电脑端搜索手机：请打开手机「设置 › 蓝牙」拉到底部「其他设备」点击连接"
        case .connecting:
            return "正在与手机建立连接，请稍候"
        case .connected:
            return "把鼠标滑到手机所在屏幕边缘，或点击下方按钮即可控制手机（支持直接拖入文件发送）"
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
    let canSelectPrimary: Bool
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
            return ("未连接", BTScreenTheme.neutralSlate)
        }
        if entry.isPrimary {
            return ("当前使用", BTScreenTheme.captureEmerald)
        }
        if entry.isReceivingKeyboard {
            return ("同步输入", BTScreenTheme.brandCyan)
        }
        return ("已连接", BTScreenTheme.brandSapphire)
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
                }

                if canSelectPrimary {
                    Button("切换至此台", action: onSelectPrimary)
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }

                Menu {
                    Button("修改名称") {
                        draftName = entry.alias
                        isEditingName = true
                    }
                    if canSelectPrimary {
                        Button("设为主控手机", action: onSelectPrimary)
                    }
                    Divider()
                    Button("删除记录", role: .destructive, action: onRemove)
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
