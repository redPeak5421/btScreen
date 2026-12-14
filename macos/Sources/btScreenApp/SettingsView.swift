import AppKit
import SwiftUI
import BTScreenCore
import BTScreenUpdate

public struct SettingsView: View {
    @ObservedObject public var viewModel: AppViewModel

    private enum RecordingTarget {
        case toggleCapture
        case switchDevice
    }

    @State private var recordingTarget: RecordingTarget? = nil
    @State private var recorderHint: String? = nil
    @State private var keyMonitor: Any? = nil
    @State private var isAdvancedExpanded: Bool = false
    @State private var isLogExpanded: Bool = false
    @State private var didCopyLog: Bool = false

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        AdaptivePageContainer {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "设置")

                permissionsCard
                basicControlsCard
                softwareUpdateCard
                advancedSettingsCard
            }
            .padding(BTScreenTheme.pagePadding)
        }
        .onAppear {
            viewModel.refreshPermissions()
            viewModel.refreshMacScrollDirection()
        }
        .onDisappear {
            stopRecordingHotkey()
        }
    }

    // MARK: - 1. System Permissions (Compact 1-row or Side-by-Side 2-column)

    private var permissionsCard: some View {
        let btGranted = viewModel.permissions.bluetooth == .granted
        let axGranted = viewModel.permissions.accessibility == .granted
        let allCoreGranted = btGranted && axGranted

        return VStack(alignment: .leading, spacing: 8) {
            SectionHeaderView(title: "系统权限", icon: "checkmark.shield") {
                if allCoreGranted {
                    StatusBadgePill(text: "已就绪", color: BTScreenTheme.captureEmerald, icon: "checkmark.circle.fill")
                } else {
                    Button("刷新状态") {
                        viewModel.refreshPermissions()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
            }

            if allCoreGranted {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(BTScreenTheme.captureEmerald)

                    Text("蓝牙与辅助功能均已开启（若更新软件后快捷键失效，打开辅助功能将开关重开一次即可）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Spacer(minLength: 8)

                    Button("辅助功能设置") {
                        viewModel.openAccessibilitySettings()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                }
            } else {
                HStack(spacing: 10) {
                    SimplePermissionTile(
                        title: "蓝牙权限",
                        subtitle: "搜索并连接手机",
                        icon: "dot.radiowaves.left.and.right",
                        status: viewModel.permissions.bluetooth,
                        actionTitle: "打开设置",
                        onAction: { viewModel.openBluetoothSettings() }
                    )

                    SimplePermissionTile(
                        title: "辅助功能权限",
                        subtitle: "快捷键切换与滑屏控制",
                        icon: "hand.point.up.left",
                        status: viewModel.permissions.accessibility,
                        actionTitle: "去开启",
                        onAction: {
                            viewModel.requestAccessibility()
                            viewModel.openAccessibilitySettings()
                        }
                    )
                }
            }
        }
        .glassCard()
    }

    // MARK: - 2. Core Controls (Hotkey + Side-by-Side Speed Sliders)

    private var basicControlsCard: some View {
        let isCustomSpeed = abs(viewModel.settings.pointerSensitivity - 1.0) > 0.01
            || abs(viewModel.settings.scrollSensitivity - 1.0) > 0.01

        return VStack(alignment: .leading, spacing: 9) {
            SectionHeaderView(title: "常用控制", icon: "slider.horizontal.3") {
                if isCustomSpeed {
                    Button("恢复默认速度") {
                        viewModel.settings.pointerSensitivity = 1.0
                        viewModel.settings.scrollSensitivity = 1.0
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
            }

            hotkeyRecorderRow(
                label: "切换控制",
                combo: viewModel.settings.toggleHotkey,
                target: .toggleCapture,
                canReset: viewModel.settings.toggleHotkey != .defaultToggle,
                onReset: {
                    stopRecordingHotkey()
                    recorderHint = nil
                    viewModel.settings.toggleHotkey = .defaultToggle
                }
            )

            HStack(spacing: 12) {
                sliderTile(
                    title: "鼠标速度",
                    value: $viewModel.settings.pointerSensitivity,
                    tint: BTScreenTheme.brandSapphire
                )

                sliderTile(
                    title: "滚轮速度",
                    value: $viewModel.settings.scrollSensitivity,
                    tint: BTScreenTheme.brandCyan
                )
            }

            phoneScrollDirectionTile

            HStack(spacing: 12) {
                toggleRow("进入设备时显示顶部胶囊提示", isOn: $viewModel.settings.showFloatingHUD)
                toggleRow("进入设备时隐藏电脑光标", isOn: $viewModel.settings.lockLocalCursorWhileCapturing)
            }
        }
        .glassCard()
    }

    private var phoneScrollDirectionHint: String {
        switch (viewModel.macNaturalScrollingEnabled, viewModel.settings.phoneScrollDirection) {
        case (true, .followMac):
            return "当前 Mac 触控板：双指上滑内容上移 · 手机已默认同步"
        case (true, .inverted):
            return "当前 Mac 触控板：双指上滑内容上移 · 手机已设为反向（上滑内容下移）"
        case (false, .followMac):
            return "当前 Mac 触控板：双指上滑内容下移 · 手机已默认同步"
        case (false, .inverted):
            return "当前 Mac 触控板：双指上滑内容下移 · 手机已设为反向（上滑内容上移）"
        }
    }

    private var phoneScrollDirectionTile: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("手机上下滑动方向")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.primary)

                Spacer(minLength: 6)

                HStack(spacing: 4) {
                    ForEach(PhoneScrollDirection.allCases) { option in
                        let isSelected = viewModel.settings.phoneScrollDirection == option
                        Button {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                viewModel.settings.phoneScrollDirection = option
                            }
                        } label: {
                            Text(option.displayName)
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                .foregroundStyle(isSelected ? .white : .secondary)
                                .padding(.horizontal, 9)
                                .frame(height: 24)
                                .background {
                                    Capsule(style: .continuous)
                                        .fill(isSelected ? BTScreenTheme.brandSapphire : Color.primary.opacity(0.05))
                                }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Text(phoneScrollDirectionHint)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    // MARK: - 3. Clean Software Update Card (No Nested ScrollView)

    private var updateHighlightAccentColor: Color {
        if viewModel.updateStatus.availableCandidate?.isPrerelease == true {
            return BTScreenTheme.warningAmber
        }
        return BTScreenTheme.captureEmerald
    }

    private var softwareUpdateCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            SectionHeaderView(
                title: "软件更新",
                subtitle: "当前版本 \(viewModel.currentAppVersionDisplay)",
                icon: "arrow.down.circle"
            ) {
                HStack(spacing: 8) {
                    updateChannelPicker

                    Button {
                        viewModel.checkForUpdates(userInitiated: true)
                    } label: {
                        HStack(spacing: 5) {
                            if case .checking = viewModel.updateStatus {
                                ProgressView()
                                    .controlSize(.small)
                                    .scaleEffect(0.72)
                            } else {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            Text("检查更新")
                        }
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
                    .disabled(viewModel.updateStatus.isBusy)
                }
            }

            updateStateBody
        }
        .glassCard(
            highlighted: viewModel.hasAvailableUpdateBadge,
            accentColor: updateHighlightAccentColor
        )
    }

    private var updateChannelPicker: some View {
        HStack(spacing: 2) {
            ForEach(UpdateChannel.allCases) { channel in
                let isSelected = viewModel.settings.updateChannel == channel
                let activeColor = channel == .prerelease ? BTScreenTheme.warningAmber : BTScreenTheme.brandSapphire
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        viewModel.settings.updateChannel = channel
                    }
                } label: {
                    Text(channel.segmentedTitle)
                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .padding(.horizontal, 9)
                        .frame(height: 22)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(activeColor)
                            }
                        }
                }
                .buttonStyle(.plain)
                .help(channel.detail)
            }
        }
        .padding(2)
        .background {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
        .overlay {
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        }
        .disabled(viewModel.updateStatus.isBusy)
        .opacity(viewModel.updateStatus.isBusy ? 0.5 : 1.0)
    }

    private func upToDateSummary(currentVersion: String, note: String?) -> String {
        let channelLabel = viewModel.settings.updateChannel.shortTitle
        if let note, !note.isEmpty {
            return "v\(currentVersion) 已是\(channelLabel)最新 · \(note)"
        }
        return "当前 v\(currentVersion) 已是\(channelLabel)最新版本"
    }

    @ViewBuilder
    private var updateStateBody: some View {
        switch viewModel.updateStatus {
        case .idle, .checking:
            EmptyView()

        case .upToDate(let current, _, let note):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(BTScreenTheme.captureEmerald)

                Text(upToDateSummary(currentVersion: current, note: note))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 6)

                if viewModel.settings.updateChannel == .release {
                    Button("切到 Pre 检查") {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            viewModel.settings.updateChannel = .prerelease
                        }
                        viewModel.checkForUpdates(userInitiated: true)
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .fill(Color.primary.opacity(0.035))
            }

        case .updateAvailable(let candidate):
            updateCandidateBox(candidate: candidate, mode: .available)

        case .downloading(let candidate, let received, let total):
            updateCandidateBox(candidate: candidate, mode: .downloading(received: received, total: total))

        case .verifying(let candidate):
            updateCandidateBox(candidate: candidate, mode: .verifying)

        case .readyToInstall(let artifact):
            updateCandidateBox(candidate: artifact.candidate, mode: .ready(artifact: artifact))

        case .installing(let version):
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在安装 v\(version) 并重新打开应用…")
                    .font(.system(size: 12, weight: .medium))
            }

        case .failed(let message):
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(BTScreenTheme.dangerCoral)
                Text(message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Spacer(minLength: 6)
                Button("打开下载页") {
                    viewModel.openGitHubReleasesPage()
                }
                .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
            }
        }
    }

    private enum UpdateVisualMode {
        case available
        case downloading(received: Int64, total: Int64)
        case verifying
        case ready(artifact: PreparedUpdateArtifact)
    }

    private func updateCandidateBox(candidate: ReleaseUpdateCandidate, mode: UpdateVisualMode) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                StatusBadgePill(
                    text: candidate.isPrerelease
                        ? "发现预览版 v\(candidate.version.description)"
                        : "发现新版本 v\(candidate.version.description)",
                    color: candidate.isPrerelease ? BTScreenTheme.warningAmber : BTScreenTheme.captureEmerald,
                    isPulsing: true
                )

                if candidate.isPrerelease {
                    StatusBadgePill(
                        text: "Pre-release",
                        color: BTScreenTheme.warningAmber,
                        icon: "flask"
                    )
                }

                if let sizeText = candidate.formattedAssetSize {
                    Text(sizeText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }

            let trimmedNotes = candidate.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedNotes.isEmpty {
                Text(trimmedNotes)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.primary)
                    .lineLimit(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
                    .background {
                        RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                            .fill(Color.black.opacity(0.04))
                    }
            }

            switch mode {
            case .available:
                HStack(spacing: 8) {
                    if let asset = candidate.primaryAsset {
                        Button {
                            viewModel.downloadAndInstallUpdate(autoInstallWhenReady: asset.kind == .appZip)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.down.circle.fill")
                                Text("立即更新")
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .capture, compact: true))
                    } else {
                        Button("前往下载") {
                            NSWorkspace.shared.open(candidate.htmlURL)
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
                    }

                    if viewModel.settings.skippedUpdateVersion != candidate.version.description {
                        Button("暂不提醒") {
                            viewModel.skipAvailableUpdateVersion()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                    }
                }

            case .downloading(let received, let total):
                VStack(alignment: .leading, spacing: 6) {
                    let fraction = total > 0 ? min(max(Double(received) / Double(total), 0.0), 1.0) : nil
                    if let fraction {
                        ProgressView(value: fraction)
                            .tint(BTScreenTheme.brandCyan)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                    }
                    HStack {
                        Text(formatByteProgress(received: received, total: total))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("取消") {
                            viewModel.cancelUpdateDownload()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .stop, compact: true))
                    }
                }

            case .verifying:
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在准备安装…")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

            case .ready(let artifact):
                HStack(spacing: 8) {
                    Button {
                        viewModel.applyReadyUpdateAndRelaunch()
                    } label: {
                        Text(isAppBundlePayload(artifact) ? "安装并重启" : "打开安装包")
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .capture, compact: true))

                    Button("在访达中查看") {
                        viewModel.revealPreparedUpdateInFinder()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
            }
        }
    }

    // MARK: - 4. Collapsed Advanced Settings (No Nested ScrollView)

    private var advancedSettingsCard: some View {
        DisclosureGroup(isExpanded: $isAdvancedExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                Divider()
                    .padding(.top, 4)

                VStack(alignment: .leading, spacing: 7) {
                    Text("鼠标与滚轮细节")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        ForEach(PointerAccelerationCurve.allCases) { curve in
                            curveSegment(curve)
                        }
                    }

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                        spacing: 7
                    ) {
                        toggleRow("Windows 滚动与 Mac 相同", isOn: $viewModel.settings.naturalScrolling)
                        toggleRow("横向双指滚动", isOn: $viewModel.settings.enableHorizontalScroll)
                    }
                }

                VStack(alignment: .leading, spacing: 7) {
                    Text("控制行为与多设备连接")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    hotkeyRecorderRow(
                        label: "切换设备",
                        combo: viewModel.settings.switchDeviceHotkey,
                        target: .switchDevice,
                        canReset: viewModel.settings.switchDeviceHotkey != .defaultSwitchDevice,
                        onReset: {
                            stopRecordingHotkey()
                            recorderHint = nil
                            viewModel.settings.switchDeviceHotkey = .defaultSwitchDevice
                        }
                    )

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                        spacing: 7
                    ) {
                        toggleRow("连按三次 Esc 退出控制", isOn: $viewModel.settings.enableTripleEscExit)
                        toggleRow("⌘+Tab 显示独立设备图标", isOn: $viewModel.settings.enableCmdTabDeviceApps)
                        toggleRow("电脑常用快捷键自动转换", isOn: $viewModel.settings.enableMacShortcutMapping)
                        toggleRow("打开软件时自动准备蓝牙连接", isOn: $viewModel.settings.autoAdvertiseOnLaunch)
                        toggleRow("连接后允许第 2 台手机接入", isOn: $viewModel.settings.keepAdvertisingWhenConnected)
                        toggleRow("开启 Windows 局域网助手服务", isOn: $viewModel.settings.enableWindowsLANServer)
                        toggleRow("启动时自动检查新版本", isOn: $viewModel.settings.autoCheckUpdatesOnLaunch)
                    }

                    HStack(spacing: 8) {
                        Text("Windows 输入法切换键")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                        HStack(spacing: 4) {
                            ForEach(WindowsInputSwitchShortcut.allCases) { option in
                                let isSelected = viewModel.settings.windowsInputSwitchShortcut == option
                                Button {
                                    viewModel.settings.windowsInputSwitchShortcut = option
                                } label: {
                                    Text(option.displayName)
                                        .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? .white : .secondary)
                                        .padding(.horizontal, 9)
                                        .frame(height: 24)
                                        .background {
                                            Capsule(style: .continuous)
                                                .fill(isSelected ? BTScreenTheme.brandSapphire : Color.primary.opacity(0.05))
                                        }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 36)
                    .background {
                        RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                            .fill(Color.primary.opacity(0.035))
                    }
                }

                VStack(alignment: .leading, spacing: 7) {
                    Text("排障与辅助工具")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        Button("刷新手机蓝牙缓存") {
                            viewModel.refreshBluetoothGattCache()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                        Button("输入监控权限（可选）") {
                            viewModel.openInputMonitoringSettings()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                        Button("在访达中显示应用") {
                            viewModel.revealAppInFinder()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                        Spacer(minLength: 0)
                    }

                    DisclosureGroup(isExpanded: $isLogExpanded) {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Spacer()
                                Button(didCopyLog ? "已复制" : "复制记录") {
                                    copyLogsToPasteboard()
                                }
                                .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                                Button("清空") {
                                    viewModel.clearDiagnosticLogs()
                                }
                                .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                            }
                            .padding(.top, 4)

                            VStack(alignment: .leading, spacing: 3.5) {
                                ForEach(Array(viewModel.diagnosticLogs.suffix(25).reversed())) { entry in
                                    Text("[\(Self.timeFormatter.string(from: entry.timestamp))] \(entry.message)")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(8)
                            .background {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.black.opacity(0.05))
                            }
                        }
                    } label: {
                        Text("查看最近运行记录（共 \(viewModel.diagnosticLogs.count) 条）")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 4)
        } label: {
            SectionHeaderView(
                title: "高级设置",
                subtitle: "已预置最佳默认参数，一般无需修改",
                icon: "gearshape.2"
            )
        }
        .glassCard(padding: 12)
    }

    // MARK: - Reusable Controls

    private func hotkeyRecorderRow(
        label: String,
        combo: HotkeyCombo,
        target: RecordingTarget,
        canReset: Bool,
        onReset: @escaping () -> Void
    ) -> some View {
        let isRecordingThis = recordingTarget == target
        return HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 66, alignment: .leading)

            if isRecordingThis {
                HStack(spacing: 6) {
                    StatusPulseDot(color: BTScreenTheme.brandCyan, isPulsing: true, size: 6.5)
                        .frame(width: 12, height: 12)
                    Text(recorderHint ?? "按下新组合键（含 ⌃/⌥/⌘），按 Esc 取消")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(recorderHint == nil ? BTScreenTheme.brandSapphire : BTScreenTheme.warningAmber)
                        .lineLimit(1)
                }
            } else {
                HotkeyKeycapsView(combo: combo, style: .standard, compact: true)
            }

            Spacer(minLength: 8)

            Button(isRecordingThis ? "取消" : "修改") {
                if isRecordingThis {
                    stopRecordingHotkey()
                } else {
                    startRecordingHotkey(target: target)
                }
            }
            .buttonStyle(TactilePillButtonStyle(variant: isRecordingThis ? .stop : .secondary, compact: true))

            if canReset {
                Button("恢复默认", action: onReset)
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
            }
        }
        .padding(.horizontal, 11)
        .frame(height: BTScreenTheme.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    private func sliderTile(title: String, value: Binding<Double>, tint: Color) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 56, alignment: .leading)

            Slider(value: value, in: 0.2...3.0, step: 0.1)
                .tint(tint)
                .controlSize(.small)

            Text(String(format: "%.1f×", value.wrappedValue))
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .frame(width: 42, height: 21)
                .background(Capsule().fill(tint.opacity(0.12)))
        }
        .padding(.horizontal, 11)
        .frame(height: 36)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    private func curveSegment(_ curve: PointerAccelerationCurve) -> some View {
        let isSelected = viewModel.settings.accelerationCurve == curve
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                viewModel.settings.accelerationCurve = curve
            }
        } label: {
            Text(shortCurveTitle(curve))
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? BTScreenTheme.brandSapphire : .primary)
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .background {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .fill(isSelected ? BTScreenTheme.brandSapphire.opacity(0.11) : Color.primary.opacity(0.035))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .strokeBorder(
                            isSelected ? BTScreenTheme.brandSapphire.opacity(0.45) : Color.primary.opacity(0.07),
                            lineWidth: 0.8
                        )
                }
        }
        .buttonStyle(.plain)
    }

    private func shortCurveTitle(_ curve: PointerAccelerationCurve) -> String {
        switch curve {
        case .linear: return "线性等比"
        case .smooth: return "平滑（默认）"
        case .precise: return "低速精细"
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 6)
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 11)
        .frame(height: 34)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    private func isAppBundlePayload(_ artifact: PreparedUpdateArtifact) -> Bool {
        if case .appBundle = artifact.payload { return true }
        return false
    }

    private func formatByteProgress(received: Int64, total: Int64) -> String {
        let recvMB = Double(received) / (1024.0 * 1024.0)
        if total > 0 {
            let totalMB = Double(total) / (1024.0 * 1024.0)
            let pct = Int((Double(received) / Double(total) * 100.0).rounded())
            return String(format: "%.1f / %.1f MB (%d%%)", recvMB, totalMB, min(max(pct, 0), 100))
        }
        return String(format: "%.1f MB", recvMB)
    }

    private func copyLogsToPasteboard() {
        let text = viewModel.formattedDiagnosticLogText()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        didCopyLog = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            didCopyLog = false
        }
    }

    // MARK: - Interactive Hotkey Recorder

    @MainActor
    private func startRecordingHotkey(target: RecordingTarget) {
        stopRecordingHotkey()
        recordingTarget = target
        recorderHint = nil
        viewModel.isRecordingHotkey = true

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let keyCode = event.keyCode
            let flags = event.modifierFlags.intersection([.control, .option, .shift, .command])
            let consumed = MainActor.assumeIsolated { () -> Bool in
                if keyCode == 53 {
                    stopRecordingHotkey()
                    return true
                }

                let hasPrimaryModifier = flags.contains(.control) || flags.contains(.option) || flags.contains(.command)
                guard hasPrimaryModifier else {
                    recorderHint = "请同时按下 ⌃ / ⌥ / ⌘"
                    return true
                }

                var hidMods: HIDModifiers = []
                if flags.contains(.control) { hidMods.insert(.leftControl) }
                if flags.contains(.option) { hidMods.insert(.leftAlt) }
                if flags.contains(.shift) { hidMods.insert(.leftShift) }
                if flags.contains(.command) { hidMods.insert(.leftGUI) }

                let label = KeyCodeMap.displayName(forMacKeyCode: keyCode)
                let newCombo = HotkeyCombo(
                    macKeyCode: keyCode,
                    modifiers: hidMods,
                    keyLabel: label
                )

                switch target {
                case .toggleCapture:
                    guard newCombo != viewModel.settings.switchDeviceHotkey else {
                        recorderHint = "不能与切换手机快捷键相同"
                        return true
                    }
                    viewModel.settings.toggleHotkey = newCombo
                case .switchDevice:
                    guard newCombo != viewModel.settings.toggleHotkey else {
                        recorderHint = "不能与切换控制快捷键相同"
                        return true
                    }
                    viewModel.settings.switchDeviceHotkey = newCombo
                }

                recorderHint = nil
                stopRecordingHotkey()
                return true
            }
            return consumed ? nil : event
        }
    }

    @MainActor
    private func stopRecordingHotkey() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        recordingTarget = nil
        viewModel.isRecordingHotkey = false
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - Compact Side-by-Side Permission Tile

private struct SimplePermissionTile: View {
    let title: String
    let subtitle: String
    let icon: String
    let status: PermissionStatus
    let actionTitle: String
    let onAction: () -> Void

    private var isGranted: Bool {
        status == .granted
    }

    private var accent: Color {
        switch status {
        case .granted: return BTScreenTheme.captureEmerald
        case .denied: return BTScreenTheme.dangerCoral
        case .undetermined: return BTScreenTheme.warningAmber
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(accent.opacity(0.13))
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(spacing: 5) {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    StatusBadgePill(text: isGranted ? "已开启" : "需开启", color: accent)
                }
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(isGranted ? "查看" : actionTitle, action: onAction)
                .buttonStyle(TactilePillButtonStyle(variant: isGranted ? .secondary : .primary, compact: true))
        }
        .padding(.horizontal, 10)
        .frame(height: 48)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }
}
