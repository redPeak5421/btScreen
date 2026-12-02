import AppKit
import CoreImage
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
    @State private var isAdvancedExpanded = false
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
                PageHeaderView(title: "文件互传") {
                    StatusBadgePill(
                        text: state.statusBadgeText,
                        color: statusAccentColor,
                        isPulsing: state.isBusy
                    )
                }

                transferAndClipboardCard
                shortcutSetupAndPairingCard
                advancedTransferCard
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
                title: "传文件与剪贴板",
                subtitle: "确保电脑与手机连接同一 Wi‑Fi（或手机个人热点）",
                icon: "paperplane.fill"
            ) {
                StatusBadgePill(
                    text: state.isConnected ? "手机已连接" : "手机未连接",
                    color: state.isConnected ? BTScreenTheme.captureEmerald : BTScreenTheme.neutralSlate,
                    icon: state.isConnected ? "checkmark.circle.fill" : "iphone.slash"
                )
            }

            fileDropZone

            clipboardSyncActionTile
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
                    .frame(width: 50, height: 50)

                Image(
                    systemName: isDropTargeted
                        ? "arrow.down.doc.fill"
                        : (state.isCompleted ? "checkmark.circle.fill" : "tray.and.arrow.up.fill")
                )
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(accent)
                .scaleEffect(isDropTargeted ? 1.08 : 1.0)
                .animation(.easeOut(duration: 0.15), value: isDropTargeted)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("发送到：\(state.targetDeviceName)")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if state.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    }
                }

                Text(isDropTargeted ? "松开鼠标即可发送到手机" : state.statusDetail)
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
                    Text("选择文件")
                }
            }
            .buttonStyle(TactilePillButtonStyle(variant: .primary))
        }
        .padding(.horizontal, 18)
        .frame(height: 102)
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

                Text("将电脑剪贴板内容粘贴到手机（控制手机时可直接按 ⌘⇧V）")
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

    // MARK: - Card 2: Simplified 2-Step First-Time Setup (QR Code + Side-Button Pairing)

    private var shortcutSetupAndPairingCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isSetupCardExpanded.toggle()
                }
            } label: {
                SectionHeaderView(
                    title: "首次配对设置（只需一次）",
                    subtitle: "扫码添加快捷指令并绑定侧键，后续自动无感触发",
                    icon: "qrcode.viewfinder"
                ) {
                    Image(systemName: isSetupCardExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
            }
            .buttonStyle(.plain)

            if isSetupCardExpanded {
                stepOneQRAndAirDropSection
                stepTwoSideButtonPairingSection
            }
        }
        .glassCard()
    }

    private var stepOneQRAndAirDropSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            stepHeaderRow(
                stepNumber: "第 1 步",
                title: "在手机上添加两条快捷指令",
                hint: "推荐直接用手机相机扫码，免手打地址"
            )

            HStack(spacing: 14) {
                if let qrImage = Self.makeQRCodeImage(from: state.setupPageURL) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 84, height: 84)
                        .padding(6)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75)
                        )
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("用手机「相机」扫码打开配置页，按页面按钮即可一键下载或复制地址（不会受输入法或搜索引擎干扰）。也可直接用 AirDrop 发送：")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button {
                            onPushShortcutAirDrop(true)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "airplayaudio")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("AirDrop 发「收文件」")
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
                                Text("AirDrop 发「跨机粘贴」")
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
                    }
                }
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

    private var stepTwoSideButtonPairingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            stepHeaderRow(
                stepNumber: "第 2 步",
                title: "绑定辅助触控鼠标按钮",
                hint: "点下方按钮后，2 秒内自动向手机发送对码信号"
            )

            VStack(alignment: .leading, spacing: 3) {
                Text("• iOS 26 / 27：设置 › 无障碍 › 触控 › 辅助触控 › 设备 › 点本机名称（或「自定义更多按钮…」）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Text("• iOS 15 – 18：设置 › 辅助功能 › 触控 › 辅助触控 › 设备 › 点本机名称（或「自定义更多按钮…」）")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .padding(.bottom, 2)

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                spacing: 8
            ) {
                sideButtonPulseControl(
                    buttonNumber: 4,
                    title: "对码「按钮 4」→ 绑收文件"
                )

                sideButtonPulseControl(
                    buttonNumber: 5,
                    title: "对码「按钮 5」→ 绑跨机粘贴"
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

        return Button {
            startTwoSecondPulseCountdown(buttonNumber: buttonNumber)
        } label: {
            HStack(spacing: 5) {
                if isCounting {
                    Text("\(countdownSecondsLeft) 秒…")
                        .font(.system(size: 11, weight: .bold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .frame(height: 18)
                        .background(Capsule().fill(Color.white.opacity(0.24)))
                } else if justFired {
                    Text("已发送")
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
    }

    // MARK: - Card 3: Collapsed Advanced Settings

    private var advancedTransferCard: some View {
        DisclosureGroup(isExpanded: $isAdvancedExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                    .padding(.top, 4)

                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    spacing: 8
                ) {
                    transferToggleRow("控制手机时启用 ⌘⇧V 粘贴", isOn: $enableCrossDevicePaste)
                    transferToggleRow("固定使用免 Apple ID 模板", isOn: $forceOfflineShortcutTemplate)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("蓝牙自动输入（使用前请先将手机切为英文输入法）")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    HStack(spacing: 8) {
                        Button("在手机 Safari 打开配置页") {
                            onOpenSetupOnPhoneViaBLE()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                        Button("自动输入收文件地址") {
                            onTypeEndpointViaBLE(true)
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                        Button("自动输入粘贴地址") {
                            onTypeEndpointViaBLE(false)
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("连接地址与密钥")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("重置连接密钥") {
                            onRegeneratePairKey()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                    }

                    endpointCopyRow(label: "配置页", value: state.setupPageURL, tag: "setup")
                    endpointCopyRow(label: "收文件", value: state.fileEndpointURL, tag: "file")
                    endpointCopyRow(label: "跨机粘贴", value: state.clipEndpointURL, tag: "clip")

                    Text("提示：如果公司 Wi‑Fi 禁止设备互访导致网页打不开，开启手机「个人热点」让电脑连接即可正常传输。")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
        } label: {
            SectionHeaderView(
                title: "高级设置",
                subtitle: "连接地址、蓝牙自动输入与免账号模板选项",
                icon: "gearshape.2"
            )
        }
        .glassCard()
    }

    private func endpointCopyRow(label: String, value: String, tag: String) -> some View {
        let displayValue = value.isEmpty ? "等待服务启动…" : value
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

    // MARK: - Reusable Subviews & QR Generator

    private static func makeQRCodeImage(from string: String) -> NSImage? {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return nil }
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let nsImage = NSImage(size: rep.size)
        nsImage.addRepresentation(rep)
        return nsImage
    }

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
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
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
