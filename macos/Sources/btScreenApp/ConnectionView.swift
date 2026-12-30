import AppKit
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
    @State private var didCopyPairingCode = false
    @State private var showWindowsPairingPopover = false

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
        AdaptivePageContainer {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "设备连接") {
                    HStack(spacing: 7) {
                        windowsLANHeaderButton

                        if viewModel.connectionState.isConnected {
                            Button {
                                viewModel.advertiseForAdditionalDevice()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus.circle")
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(viewModel.isBLEAdvertisingInBackground ? "等待新设备接入…" : "添加新设备")
                                }
                            }
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                        }
                    }
                }

                if viewModel.permissions.accessibility != .granted {
                    permissionAttentionBar
                }

                heroControlCard

                DisplayCanvasView(
                    macScreenSize: viewModel.macScreenLogicalSize,
                    macPhysicalSizeMM: viewModel.macScreenPhysicalSizeMM,
                    devices: viewModel.canvasDeviceItems,
                    activeDeviceID: viewModel.isCapturing ? viewModel.resolvedPrimaryDeviceID : nil,
                    activeNormalizedCursor: viewModel.activeNormalizedShadowCursor,
                    liveMacNormalizedCursor: viewModel.liveMacNormalizedCursor,
                    enableEdgeTransition: $viewModel.settings.enableEdgeTransition,
                    enableCmdTabDeviceApps: $viewModel.settings.enableCmdTabDeviceApps,
                    onUpdatePlacement: { deviceID, placement in
                        viewModel.updateDevicePlacement(deviceID, placement: placement)
                    },
                    onSelectPrimary: { deviceID in
                        viewModel.selectPrimaryDevice(deviceID)
                    },
                    onRefreshMacCursor: {
                        viewModel.refreshLiveMacCursorIfVisible()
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
                .font(.system(size: 14))
                .foregroundStyle(BTScreenTheme.warningAmber)

            Text("请开启「辅助功能」权限（更新软件后将开关重开一次即可），以启用全局快捷键与滑屏控制")
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)

            Spacer(minLength: 8)

            Button("去开启") {
                viewModel.requestAccessibility()
                viewModel.openAccessibilitySettings()
            }
            .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.cardCornerRadius, style: .continuous)
                .fill(BTScreenTheme.warningAmber.opacity(0.10))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.cardCornerRadius, style: .continuous)
                .strokeBorder(BTScreenTheme.warningAmber.opacity(0.32), lineWidth: 0.8)
        }
    }

    // MARK: - Compact Horizontal Hero Control Bar

    private var heroControlCard: some View {
        HStack(spacing: 12) {
            connectionOrb

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(heroHeadline)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)

                    StatusBadgePill(
                        text: heroBadgeText,
                        color: heroAccentColor,
                        isPulsing: viewModel.isCapturing || viewModel.isAdvertising
                    )
                    .fixedSize(horizontal: true, vertical: false)
                }

                Text(heroSubtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 7) {
                if viewModel.canStartCapture {
                    Button {
                        viewModel.toggleCapture()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: viewModel.isCapturing ? "stop.circle.fill" : "keyboard.fill")
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(viewModel.isCapturing ? "返回电脑" : (viewModel.activePrimaryTargetOS == .windows ? "控制 Windows" : "控制手机"))
                                .lineLimit(1)
                            HotkeyKeycapsView(
                                combo: viewModel.settings.toggleHotkey,
                                style: .accent,
                                compact: true
                            )
                        }
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: viewModel.isCapturing ? .stop : .capture, horizontalPadding: 13))

                    Button("断开") {
                        viewModel.disconnect()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, horizontalPadding: 13))
                } else {
                    Button {
                        if viewModel.isAdvertising {
                            viewModel.stopAdvertising()
                        } else {
                            viewModel.startAdvertising()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(
                                systemName: viewModel.isAdvertising
                                    ? "pause.circle"
                                    : "antenna.radiowaves.left.and.right"
                            )
                            Text(viewModel.isAdvertising ? "暂停等待" : "开启蓝牙连接")
                        }
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: viewModel.isAdvertising ? .secondary : .primary))

                    if viewModel.isAdvertising {
                        Button("刷新") {
                            viewModel.restartAdvertising()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                    }

                    if case .error = viewModel.connectionState {
                        Button("权限设置") {
                            viewModel.openBluetoothSettings()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                    }

                    Button("手机指南") {
                        onOpenGuide()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                }
            }
            .fixedSize(horizontal: true, vertical: false)
        }
        .glassCard(
            padding: 13,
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
                    .stroke(heroAccentColor.opacity(0.30), lineWidth: 1.4)
                    .frame(width: 48, height: 48)
                    .scaleEffect(animateOrb ? 1.20 : 0.92)
                    .opacity(animateOrb ? 0.0 : 0.80)
                    .animation(
                        .easeOut(duration: 2.0).repeatForever(autoreverses: false),
                        value: animateOrb
                    )
            }

            Circle()
                .fill(heroAccentColor.opacity(0.13))
                .frame(width: 50, height: 50)

            Circle()
                .fill(heroOrbGradient)
                .frame(width: 40, height: 40)
                .shadow(color: heroAccentColor.opacity(0.32), radius: 6, x: 0, y: 2)

            Image(systemName: heroOrbIcon)
                .font(.system(size: 16.5, weight: .semibold))
                .foregroundStyle(.white)
        }
        .frame(width: 52, height: 52)
    }

    // MARK: - Windows LAN Companion Header Button & Popover

    private var formattedPairingCode: String {
        let raw = viewModel.windowsPairingCode
        guard raw.count == 6 else { return raw.isEmpty ? "------" : raw }
        let idx = raw.index(raw.startIndex, offsetBy: 3)
        return "\(raw[..<idx]) \(raw[idx...])"
    }

    private var windowsLANHeaderButton: some View {
        let lanCount = viewModel.connectedLANPeersCount
        let isWindowsConnected = lanCount > 0
        let isServerEnabled = viewModel.settings.enableWindowsLANServer

        return Button {
            showWindowsPairingPopover.toggle()
        } label: {
            HStack(spacing: 5) {
                if isWindowsConnected {
                    Circle()
                        .fill(BTScreenTheme.captureEmerald)
                        .frame(width: 6.5, height: 6.5)
                    Text("Windows 已连 (\(lanCount))")
                } else {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isServerEnabled ? BTScreenTheme.brandCyan : .secondary)
                    Text(isServerEnabled ? "连接 Windows" : "Windows（已关）")
                }
            }
        }
        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
        .popover(isPresented: $showWindowsPairingPopover, arrowEdge: .bottom) {
            windowsLANPairingPopover
        }
    }

    private var windowsLANPairingPopover: some View {
        let lanCount = viewModel.connectedLANPeersCount
        let isWindowsConnected = lanCount > 0
        let isServerEnabled = viewModel.settings.enableWindowsLANServer

        return VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(isWindowsConnected ? BTScreenTheme.captureEmerald : BTScreenTheme.brandCyan)

                Text("Windows 局域网配对")
                    .font(.system(size: 13.5, weight: .bold))

                Spacer(minLength: 6)

                Toggle("", isOn: $viewModel.settings.enableWindowsLANServer)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }

            if isServerEnabled {
                Text("在 Windows 运行 btScreen-WinAgent.exe，连接端口 \(viewModel.windowsLANPortDisplay) 并输入下方 6 位配对码（支持 1–2ms 双向互控与剪贴板/文件直传）：")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 8) {
                    Button {
                        let code = viewModel.windowsPairingCode
                        guard !code.isEmpty else { return }
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(code, forType: .string)
                        didCopyPairingCode = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            didCopyPairingCode = false
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(didCopyPairingCode ? "已复制配对码" : formattedPairingCode)
                                .font(.system(size: 15, weight: .bold, design: .monospaced))
                                .foregroundStyle(didCopyPairingCode ? BTScreenTheme.captureEmerald : .primary)
                                .monospacedDigit()
                            Image(systemName: didCopyPairingCode ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(didCopyPairingCode ? BTScreenTheme.captureEmerald : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 32)
                        .background {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.06))
                        }
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.11), lineWidth: 0.75)
                        }
                    }
                    .buttonStyle(.plain)
                    .help("点击复制 6 位 Windows 局域网配对码")

                    Button {
                        viewModel.regenerateWindowsPairingCode()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("刷新")
                        }
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }

                HStack(spacing: 6) {
                    StatusBadgePill(
                        text: isWindowsConnected ? "已连接 \(lanCount) 台 Windows" : "监听端口 \(viewModel.windowsLANPortDisplay)",
                        color: isWindowsConnected ? BTScreenTheme.captureEmerald : BTScreenTheme.brandCyan,
                        icon: isWindowsConnected ? "checkmark.circle.fill" : "wifi"
                    )
                    Spacer()
                }
            } else {
                Text("局域网助手监听已关闭。若仅控制 iPhone，保持关闭即可；需要使用 Windows 局域网双向互控时请打开右上角开关。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 310)
    }

    // MARK: - Device List Card

    private var deviceListCard: some View {
        let hasWindowsDevice = viewModel.deviceListEntries.contains { $0.targetOS == .windows }
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                SectionHeaderView(
                    title: hasWindowsDevice ? "已配对设备" : "已配对手机",
                    subtitle: "\(viewModel.connectedPeers.count) 台在线",
                    icon: hasWindowsDevice ? "display.2" : "iphone"
                )

                Spacer(minLength: 6)

                if viewModel.deviceListEntries.count >= 2 {
                    routingModeSegmentedControl
                }
            }

            VStack(spacing: 6) {
                ForEach(viewModel.deviceListEntries) { entry in
                    DeviceListRowView(
                        entry: entry,
                        showSyncToggle: viewModel.deviceListEntries.count >= 2 && viewModel.settings.multiDeviceRoutingMode != .singlePrimary,
                        canSelectPrimary: viewModel.deviceListEntries.count >= 2 && !entry.isPrimary,
                        onReconnect: { viewModel.reconnectSavedDevice(entry.id) },
                        onSelectPrimary: { viewModel.selectPrimaryDevice(entry.id) },
                        onToggleSync: { viewModel.toggleDeviceSync(entry.id) },
                        onRename: { newName in viewModel.renameDevice(entry.id, newAlias: newName) },
                        onSwitchTargetOS: { nextOS in viewModel.updateDeviceTargetOS(entry.id, targetOS: nextOS) },
                        onRemove: { viewModel.removeSavedDevice(entry.id) }
                    )
                }
            }
        }
        .glassCard(padding: 12)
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
                        .padding(.horizontal, 8)
                        .frame(height: 22)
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
        .padding(2.5)
        .background {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }

    // MARK: - Visual Helpers

    private var heroBadgeText: String {
        if viewModel.isCapturing {
            return viewModel.activePrimaryTargetOS == .windows ? "正在控制 Windows" : "正在控制手机"
        }
        switch viewModel.connectionState {
        case .idle: return "未开启"
        case .advertising: return "等待设备连接"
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
        let isWindows = viewModel.activePrimaryTargetOS == .windows
        if viewModel.isCapturing {
            return isWindows ? "desktopcomputer" : "iphone.radiowaves.left.and.right"
        }
        switch viewModel.connectionState {
        case .idle: return "keyboard"
        case .advertising: return "antenna.radiowaves.left.and.right"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .connected: return isWindows ? "desktopcomputer" : "iphone"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var heroHeadline: String {
        if viewModel.isCapturing {
            return "正在控制 \(viewModel.activeTargetSummary)"
        }
        switch viewModel.connectionState {
        case .idle:
            return "尚未开启蓝牙连接"
        case .advertising:
            return "在设备蓝牙点击「\(viewModel.hostBluetoothName)」"
        case .connecting:
            return "正在建立连接…"
        case .connected:
            if viewModel.connectedPeers.count >= 2 {
                return "已连接 \(viewModel.connectedPeers.count) 台 · 当前控制 \(viewModel.activePrimaryAlias)"
            }
            return "\(viewModel.activePrimaryAlias) 已就绪"
        case .error:
            return "蓝牙连接遇到问题"
        }
    }

    private var heroSubtitle: String {
        if viewModel.isCapturing {
            return "鼠标往回滑出边缘，或按 \(viewModel.settings.toggleHotkey.displayString) 返回电脑"
        }
        switch viewModel.connectionState {
        case .idle:
            return "点右侧开启，在手机或 Windows 电脑的蓝牙设置中连接本机"
        case .advertising:
            return "在手机或 Windows 电脑的蓝牙设置中点击本机名称连接"
        case .connecting:
            return "正在建立蓝牙连接，请稍候"
        case .connected:
            let primaryEdgeName = viewModel.canvasDeviceItems
                .first(where: { $0.isPrimary })?.placement.edge.displayName ?? "边缘"
            if viewModel.activePrimaryTargetOS == .windows {
                return "鼠标滑过\(primaryEdgeName)绿线进入 Windows，或按快捷键立即接管"
            }
            return "鼠标滑过\(primaryEdgeName)绿线进入手机，也可直接拖入文件发送"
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
    let onReconnect: () -> Void
    let onSelectPrimary: () -> Void
    let onToggleSync: () -> Void
    let onRename: (String) -> Void
    let onSwitchTargetOS: (TargetOperatingSystem) -> Void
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
        HStack(spacing: 9) {
            StatusPulseDot(
                color: rowDotColor,
                isPulsing: entry.isConnected && (entry.isPrimary || entry.isReceivingKeyboard),
                size: 6.5
            )
            .frame(width: 13, height: 13)

            Image(
                systemName: entry.targetOS == .windows
                    ? "desktopcomputer"
                    : (entry.isConnected ? "iphone.radiowaves.left.and.right" : "iphone")
            )
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(
                    entry.isConnected
                        ? (entry.targetOS == .windows ? BTScreenTheme.brandCyan : BTScreenTheme.brandSapphire)
                        : .secondary
                )
                .frame(width: 16)

            if isEditingName {
                TextField("设备名称", text: $draftName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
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
                    .font(.system(size: 12.5, weight: entry.isPrimary ? .semibold : .medium))
                    .foregroundStyle(entry.isConnected ? .primary : .secondary)
                    .lineLimit(1)

                StatusBadgePill(text: roleBadge.text, color: roleBadge.color)

                if entry.targetOS == .windows {
                    StatusBadgePill(
                        text: entry.transportKind == .lan ? "Win · 局域网" : "Win · 蓝牙",
                        color: BTScreenTheme.brandCyan,
                        icon: entry.transportKind == .lan ? "wifi" : "dot.radiowaves.left.and.right"
                    )
                }
            }

            Spacer(minLength: 6)

            if !isEditingName {
                if showSyncToggle {
                    Button(action: onToggleSync) {
                        HStack(spacing: 4) {
                            Image(systemName: entry.syncEnabled ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(entry.syncEnabled ? BTScreenTheme.captureEmerald : .secondary)
                            Text("同输")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(entry.syncEnabled ? .primary : .secondary)
                        }
                        .padding(.horizontal, 8)
                        .frame(height: 24)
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

                if !entry.isConnected && entry.transportKind != .lan {
                    Button("重连", action: onReconnect)
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }

                Menu {
                    if !entry.isConnected && entry.transportKind != .lan {
                        Button("重新连接", action: onReconnect)
                    }
                    Button("修改名称") {
                        draftName = entry.alias
                        isEditingName = true
                    }
                    if canSelectPrimary {
                        Button("设为主控设备", action: onSelectPrimary)
                    }
                    if entry.transportKind != .lan {
                        Button(entry.targetOS == .windows ? "设为 iOS 设备" : "设为 Windows 电脑") {
                            onSwitchTargetOS(entry.targetOS == .windows ? .ios : .windows)
                        }
                    }
                    Divider()
                    Button("删除记录", role: .destructive, action: onRemove)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
        .padding(.horizontal, 11)
        .frame(height: BTScreenTheme.rowHeight)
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
