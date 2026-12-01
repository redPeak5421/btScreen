import AppKit
import SwiftUI
import UniformTypeIdentifiers
import BTScreenCore

// MARK: - Public Transfer Panel View State

public struct TransferPanelState: Equatable, Sendable {
    public var statusBadgeText: String
    public var statusDetail: String
    public var isBusy: Bool
    public var isCompleted: Bool
    public var fileEndpointURL: String
    public var clipEndpointURL: String
    public var setupPageURL: String
    public var targetDeviceName: String
    public var isConnected: Bool

    public init(
        statusBadgeText: String = "就绪",
        statusDetail: String = "拖入任意文件，手机自动接收",
        isBusy: Bool = false,
        isCompleted: Bool = false,
        fileEndpointURL: String = "",
        clipEndpointURL: String = "",
        setupPageURL: String = "",
        targetDeviceName: String = "未连接设备",
        isConnected: Bool = false
    ) {
        self.statusBadgeText = statusBadgeText
        self.statusDetail = statusDetail
        self.isBusy = isBusy
        self.isCompleted = isCompleted
        self.fileEndpointURL = fileEndpointURL
        self.clipEndpointURL = clipEndpointURL
        self.setupPageURL = setupPageURL
        self.targetDeviceName = targetDeviceName
        self.isConnected = isConnected
    }
}

// MARK: - Seamless File Drop & Cross-Device Clipboard View

public struct FileTransferView: View {
    public var state: TransferPanelState
    @Binding public var enableCrossDevicePaste: Bool
    @Binding public var forceOfflineShortcutTemplate: Bool
    public var onDropFiles: ([URL]) -> Void
    public var onPickFiles: () -> Void
    public var onTriggerCrossDevicePaste: () -> Void
    public var onPushShortcutAirDrop: (_ isFileDrop: Bool) -> Void
    public var onOpenSetupOnPhoneViaBLE: () -> Void
    public var onTypeEndpointViaBLE: (_ isFileDrop: Bool) -> Void
    public var onPulseMouseSideButton: (_ buttonNumber: Int) -> Void
    public var onRegeneratePairKey: () -> Void

    @State private var isDropTargeted = false
    @State private var isSetupCardExpanded = true
    @State private var isEndpointFooterExpanded = false
    @State private var copiedEndpointTag: String?

    // 2-second hands-free side-button pairing countdown
    @State private var countdownButtonNumber: Int?
    @State private var countdownSecondsLeft: Int = 0
    @State private var recentlyFiredButtonNumber: Int?
    @State private var pulseCountdownTask: Task<Void, Never>?

    public init(
        state: TransferPanelState,
        enableCrossDevicePaste: Binding<Bool>,
        forceOfflineShortcutTemplate: Binding<Bool>,
        onDropFiles: @escaping ([URL]) -> Void,
        onPickFiles: @escaping () -> Void,
        onTriggerCrossDevicePaste: @escaping () -> Void,
        onPushShortcutAirDrop: @escaping (_ isFileDrop: Bool) -> Void,
        onOpenSetupOnPhoneViaBLE: @escaping () -> Void,
        onTypeEndpointViaBLE: @escaping (_ isFileDrop: Bool) -> Void,
        onPulseMouseSideButton: @escaping (_ buttonNumber: Int) -> Void,
        onRegeneratePairKey: @escaping () -> Void
    ) {
        self.state = state
        self._enableCrossDevicePaste = enableCrossDevicePaste
        self._forceOfflineShortcutTemplate = forceOfflineShortcutTemplate
        self.onDropFiles = onDropFiles
        self.onPickFiles = onPickFiles
        self.onTriggerCrossDevicePaste = onTriggerCrossDevicePaste
        self.onPushShortcutAirDrop = onPushShortcutAirDrop
        self.onOpenSetupOnPhoneViaBLE = onOpenSetupOnPhoneViaBLE
        self.onTypeEndpointViaBLE = onTypeEndpointViaBLE
        self.onPulseMouseSideButton = onPulseMouseSideButton
        self.onRegeneratePairKey = onRegeneratePairKey
    }

    private var statusAccentColor: Color {
        if state.statusBadgeText.contains("失败") || state.statusBadgeText.contains("异常") {
            return BTScreenTheme.dangerCoral
        }
        if state.isBusy {
            return BTScreenTheme.brandCyan
        }
        if state.isCompleted {
            return BTScreenTheme.captureEmerald
        }
        if state.isConnected {
            return BTScreenTheme.brandSapphire
        }
        return BTScreenTheme.neutralSlate
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "无感互传") {
                    StatusBadgePill(
                        text: state.statusBadgeText,
                        color: statusAccentColor,
                        isPulsing: state.isBusy
                    )
                }

                transferAndClipboardCard
                shortcutSetupAndPairingCard
            }
            .padding(BTScreenTheme.pagePadding)
        }
        .onDisappear {
            pulseCountdownTask?.cancel()
            pulseCountdownTask = nil
        }
    }

    // MARK: - Card 1: File Drop & Cross-Device Clipboard

    private var transferAndClipboardCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(
                title: "文件投送与跨机粘贴",
                subtitle: "蓝牙脉冲唤醒 · 局域网满速直传",
                icon: "paperplane.fill"
            ) {
                StatusBadgePill(
                    text: state.isConnected ? "蓝牙在线" : "未连接",
                    color: state.isConnected ? BTScreenTheme.captureEmerald : BTScreenTheme.neutralSlate,
                    icon: state.isConnected ? "checkmark.circle.fill" : "iphone.slash"
                )
            }

            fileDropZone

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                spacing: 10
            ) {
                clipboardSyncActionTile
                transferToggleRow("接管时启用 ⌘⇧V 跨机粘贴", isOn: $enableCrossDevicePaste)
            }
        }
        .glassCard(
            highlighted: isDropTargeted || state.isBusy,
            accentColor: isDropTargeted ? BTScreenTheme.captureEmerald : BTScreenTheme.brandCyan
        )
    }

    private var fileDropZone: some View {
        let accent: Color = {
            if isDropTargeted { return BTScreenTheme.captureEmerald }
            if state.isBusy { return BTScreenTheme.brandCyan }
            if state.isCompleted { return BTScreenTheme.captureEmerald }
            return BTScreenTheme.brandSapphire
        }()

        return HStack(spacing: 16) {
            ZStack {
                Circle()
                    .fill(accent.opacity(isDropTargeted ? 0.22 : 0.12))
                    .frame(width: 52, height: 52)

                Image(
                    systemName: isDropTargeted
                        ? "arrow.down.doc.fill"
                        : (state.isCompleted ? "checkmark.circle.fill" : "tray.and.arrow.up.fill")
                )
                .font(.system(size: 21, weight: .semibold))
                .foregroundStyle(accent)
                .scaleEffect(isDropTargeted ? 1.10 : 1.0)
                .animation(.easeOut(duration: 0.15), value: isDropTargeted)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text("发往：\(state.targetDeviceName)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if state.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    }
                }

                Text(isDropTargeted ? "松手立即投送文件至手机" : state.statusDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(isDropTargeted ? BTScreenTheme.captureEmerald : .secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button {
                onPickFiles()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "folder.badge.plus")
                        .font(.system(size: 12, weight: .semibold))
                    Text("选择文件投送")
                }
            }
            .buttonStyle(TactilePillButtonStyle(variant: .primary))
        }
        .padding(.horizontal, 18)
        .frame(height: 108)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius + 2, style: .continuous)
                .fill(
                    isDropTargeted
                        ? BTScreenTheme.captureEmerald.opacity(0.10)
                        : Color.primary.opacity(0.03)
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius + 2, style: .continuous)
                .strokeBorder(
                    accent.opacity(isDropTargeted ? 0.85 : 0.40),
                    style: StrokeStyle(
                        lineWidth: isDropTargeted ? 1.8 : 1.2,
                        dash: [6, 4]
                    )
                )
        }
        .contentShape(Rectangle())
        .onDrop(of: [UTType.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedProviders(providers)
        }
    }

    private var clipboardSyncActionTile: some View {
        Button {
            onTriggerCrossDevicePaste()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "doc.on.clipboard.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(BTScreenTheme.captureEmerald)

                Text("同步剪贴板到手机 (⌘⇧V)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 0)

                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: BTScreenTheme.rowHeight)
            .frame(maxWidth: .infinity)
            .background {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .fill(BTScreenTheme.captureEmerald.opacity(0.09))
            }
            .overlay {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .strokeBorder(BTScreenTheme.captureEmerald.opacity(0.32), lineWidth: 0.85)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Card 2: First-Time Shortcut Provisioning & Side-Button Pairing

    private var shortcutSetupAndPairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isSetupCardExpanded.toggle()
                }
            } label: {
                SectionHeaderView(
                    title: "首次快捷指令写入与侧键对码",
                    subtitle: "配一次永久无感触发",
                    icon: "wand.and.stars"
                ) {
                    Image(systemName: isSetupCardExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
            }
            .buttonStyle(.plain)

            if isSetupCardExpanded {
                offlineTemplateModeRow

                stepOneShortcutProvisioningSection

                stepTwoSideButtonPairingSection

                endpointAndKeyCollapsibleFooter
            }
        }
        .glassCard()
    }

    private var offlineTemplateModeRow: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("无 Apple ID 通用模板模式")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary)

                Text("已登 Apple ID 自动直签；无 Apple ID 用预签名模板+蓝牙自动填地址")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Toggle("", isOn: $forceOfflineShortcutTemplate)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(
                    forceOfflineShortcutTemplate
                        ? BTScreenTheme.brandSapphire.opacity(0.09)
                        : Color.primary.opacity(0.035)
                )
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(
                    forceOfflineShortcutTemplate
                        ? BTScreenTheme.brandSapphire.opacity(0.32)
                        : Color.primary.opacity(0.07),
                    lineWidth: 0.75
                )
        }
    }

    // MARK: - Step 1: Write Shortcuts

    private var stepOneShortcutProvisioningSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            stepHeaderRow(
                stepNumber: "步骤 1",
                title: "写入两条快捷指令",
                hint: forceOfflineShortcutTemplate ? "导入时点击下方蓝牙自动填入地址" : "AirDrop 直推或手机扫码安装"
            )

            HStack(spacing: 8) {
                Button {
                    onPushShortcutAirDrop(true)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "airplayaudio")
                            .font(.system(size: 11, weight: .semibold))
                        Text("AirDrop 推送「收文件」")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))

                Button {
                    onPushShortcutAirDrop(false)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "airplayaudio")
                            .font(.system(size: 11, weight: .semibold))
                        Text("AirDrop 推送「跨机粘贴」")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
            }

            HStack(spacing: 8) {
                Button {
                    onOpenSetupOnPhoneViaBLE()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "safari")
                            .font(.system(size: 11, weight: .semibold))
                        Text("蓝牙自动在手机打开安装页")
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                Button {
                    onTypeEndpointViaBLE(true)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("蓝牙自动敲入文件地址")
                    }
                }
                .buttonStyle(
                    TactilePillButtonStyle(
                        variant: forceOfflineShortcutTemplate ? .capture : .secondary,
                        compact: true
                    )
                )

                Button {
                    onTypeEndpointViaBLE(false)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "keyboard")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("敲入粘贴地址")
                    }
                }
                .buttonStyle(
                    TactilePillButtonStyle(
                        variant: forceOfflineShortcutTemplate ? .capture : .secondary,
                        compact: true
                    )
                )
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.028))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        }
    }

    // MARK: - Step 2: AssistiveTouch Side-Button Pairing

    private var stepTwoSideButtonPairingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            stepHeaderRow(
                stepNumber: "步骤 2",
                title: "辅助触控侧键对码",
                hint: "设置 › 辅助功能 › 触控 › 辅助触控 › 设备 › 自定义更多按钮"
            )

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                spacing: 8
            ) {
                sideButtonPulseControl(
                    buttonNumber: 4,
                    title: "2秒后发射「按钮 4」(绑收文件)"
                )

                sideButtonPulseControl(
                    buttonNumber: 5,
                    title: "2秒后发射「按钮 5」(绑跨机粘贴)"
                )
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.028))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        }
    }

    private func sideButtonPulseControl(buttonNumber: Int, title: String) -> some View {
        let isCounting = countdownButtonNumber == buttonNumber
        let justFired = recentlyFiredButtonNumber == buttonNumber

        return HStack(spacing: 5) {
            Button {
                startTwoSecondPulseCountdown(buttonNumber: buttonNumber)
            } label: {
                HStack(spacing: 5) {
                    if isCounting {
                        Text("\(countdownSecondsLeft)s...")
                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(Capsule().fill(Color.white.opacity(0.24)))
                    } else if justFired {
                        Text("已发射!")
                            .font(.system(size: 10.5, weight: .bold))
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(Capsule().fill(Color.white.opacity(0.24)))
                    } else {
                        Image(systemName: "computermouse.fill")
                            .font(.system(size: 11, weight: .semibold))
                    }

                    Text(title)
                        .lineLimit(1)
                        .minimumScaleFactor(0.88)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(
                TactilePillButtonStyle(
                    variant: justFired ? .capture : (isCounting ? .primary : .secondary),
                    compact: true
                )
            )

            Button {
                fireSideButtonImmediately(buttonNumber: buttonNumber)
            } label: {
                Image(systemName: "bolt.fill")
                    .font(.system(size: 11, weight: .bold))
            }
            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
            .help("无倒计时立即发射按钮 \(buttonNumber) 脉冲")
        }
    }

    // MARK: - Step 3: Collapsible Endpoint & Pair Key Footer

    private var endpointAndKeyCollapsibleFooter: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        isEndpointFooterExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        stepBadge("步骤 3")
                        Text("局域网接口地址与配对密钥")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Image(systemName: isEndpointFooterExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 8)

                Button {
                    onRegeneratePairKey()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "key.horizontal.fill")
                            .font(.system(size: 10, weight: .semibold))
                        Text("重置密钥")
                    }
                }
                .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                .help("重新生成随机配对密钥（旧快捷指令需同步更新地址）")
            }

            if isEndpointFooterExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    endpointCopyRow(label: "安装页", value: state.setupPageURL, tag: "setup")
                    endpointCopyRow(label: "收文件", value: state.fileEndpointURL, tag: "file")
                    endpointCopyRow(label: "跨机粘贴", value: state.clipEndpointURL, tag: "clip")

                    Text("注：若本机点击「打开」正常而手机浏览器打不开，通常因企业 Wi‑Fi 开启了 AP 客户端隔离（禁止内网互访），开启手机「个人热点」让 Mac 连接即可直通；若开了全局代理请将内网 IP 设为直连。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 2)
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.022))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.75)
        }
    }

    private func endpointCopyRow(label: String, value: String, tag: String) -> some View {
        let displayValue = value.isEmpty ? "等待局域网服务就绪..." : value
        let isCopied = copiedEndpointTag == tag

        return HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 52, alignment: .leading)

            Text(displayValue)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(value.isEmpty ? .tertiary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 6)

            Button("打开") {
                if let url = URL(string: value) {
                    NSWorkspace.shared.open(url)
                }
            }
            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
            .disabled(value.isEmpty)

            Button(isCopied ? "已复制" : "复制") {
                guard !value.isEmpty else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                copiedEndpointTag = tag
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                    if copiedEndpointTag == tag {
                        copiedEndpointTag = nil
                    }
                }
            }
            .buttonStyle(
                TactilePillButtonStyle(
                    variant: isCopied ? .capture : .secondary,
                    compact: true
                )
            )
            .disabled(value.isEmpty)
        }
        .padding(.horizontal, 8)
        .frame(height: 30)
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.03))
        }
    }

    // MARK: - Reusable Subviews

    private func stepHeaderRow(stepNumber: String, title: String, hint: String) -> some View {
        HStack(spacing: 7) {
            stepBadge(stepNumber)

            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)

            Spacer(minLength: 6)

            Text(hint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private func stepBadge(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .foregroundStyle(BTScreenTheme.brandSapphire)
            .padding(.horizontal, 7)
            .frame(height: 19)
            .background(
                Capsule(style: .continuous)
                    .fill(BTScreenTheme.brandSapphire.opacity(0.13))
            )
    }

    private func transferToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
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

    // MARK: - Side Button Countdown & Drop Extraction

    @MainActor
    private func startTwoSecondPulseCountdown(buttonNumber: Int) {
        pulseCountdownTask?.cancel()
        recentlyFiredButtonNumber = nil
        countdownButtonNumber = buttonNumber
        countdownSecondsLeft = 2

        pulseCountdownTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            countdownSecondsLeft = 1

            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }

            countdownButtonNumber = nil
            countdownSecondsLeft = 0
            recentlyFiredButtonNumber = buttonNumber
            onPulseMouseSideButton(buttonNumber)

            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if recentlyFiredButtonNumber == buttonNumber {
                recentlyFiredButtonNumber = nil
            }
        }
    }

    @MainActor
    private func fireSideButtonImmediately(buttonNumber: Int) {
        pulseCountdownTask?.cancel()
        countdownButtonNumber = nil
        countdownSecondsLeft = 0
        recentlyFiredButtonNumber = buttonNumber
        onPulseMouseSideButton(buttonNumber)

        pulseCountdownTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            if recentlyFiredButtonNumber == buttonNumber {
                recentlyFiredButtonNumber = nil
            }
        }
    }

    private func handleDroppedProviders(_ providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        guard !matching.isEmpty else { return false }

        let collector = DroppedFileURLCollector()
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
            let urls = collector.allURLs()
            if !urls.isEmpty {
                onDropFiles(urls)
            }
        }
        return true
    }
}

// MARK: - Thread-Safe Drop URL Collector

private final class DroppedFileURLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        if !urls.contains(url) {
            urls.append(url)
        }
    }

    func allURLs() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}
