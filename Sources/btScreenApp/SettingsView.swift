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
        ScrollView {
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
        }
        .onDisappear {
            stopRecordingHotkey()
        }
    }

    // MARK: - 1. System Permissions (Compact when granted)

    private var permissionsCard: some View {
        let btGranted = viewModel.permissions.bluetooth == .granted
        let axGranted = viewModel.permissions.accessibility == .granted
        let allCoreGranted = btGranted && axGranted

        return VStack(alignment: .leading, spacing: 10) {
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
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(BTScreenTheme.captureEmerald)

                    Text("蓝牙与辅助功能权限均已开启（若刚覆盖更新过软件且快捷键失效，可在辅助功能中将开关重开一次）")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    Spacer(minLength: 8)

                    Button("辅助功能设置") {
                        viewModel.openAccessibilitySettings()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                }
            } else {
                SimplePermissionRow(
                    title: "蓝牙权限",
                    subtitle: "用于搜索和连接手机",
                    icon: "dot.radiowaves.left.and.right",
                    status: viewModel.permissions.bluetooth,
                    actionTitle: "打开设置",
                    onAction: { viewModel.openBluetoothSettings() }
                )

                SimplePermissionRow(
                    title: "辅助功能权限",
                    subtitle: "用于快捷键切换与滑过屏幕边缘控制手机",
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
        .glassCard()
    }

    // MARK: - 2. Core Controls (Only the 3 essentials)

    private var basicControlsCard: some View {
        let isCustomSpeed = abs(viewModel.settings.pointerSensitivity - 1.0) > 0.01
            || abs(viewModel.settings.scrollSensitivity - 1.0) > 0.01

        return VStack(alignment: .leading, spacing: 12) {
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

            sliderRow(
                title: "鼠标速度",
                value: $viewModel.settings.pointerSensitivity,
                tint: BTScreenTheme.brandSapphire
            )

            sliderRow(
                title: "滚轮速度",
                value: $viewModel.settings.scrollSensitivity,
                tint: BTScreenTheme.brandCyan
            )
        }
        .glassCard()
    }

    // MARK: - 3. Clean Software Update Card (Zero Jargon)

    private var softwareUpdateCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                SectionHeaderView(
                    title: "软件更新",
                    subtitle: "当前版本 \(viewModel.currentAppVersionDisplay)",
                    icon: "arrow.down.circle"
                )

                Spacer(minLength: 8)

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

            updateStateBody
        }
        .glassCard(
            highlighted: viewModel.hasAvailableUpdateBadge,
            accentColor: BTScreenTheme.captureEmerald
        )
    }

    @ViewBuilder
    private var updateStateBody: some View {
        switch viewModel.updateStatus {
        case .idle:
            EmptyView()

        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在检查是否有新版本…")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }

        case .upToDate(let current, _, _):
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14))
                    .foregroundStyle(BTScreenTheme.captureEmerald)
                Text("当前 v\(current) 已是最新版本")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.secondary)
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
                    .font(.system(size: 12.5, weight: .medium))
            }

        case .failed(let message):
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(BTScreenTheme.dangerCoral)
                Text(message)
                    .font(.system(size: 12))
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusBadgePill(
                    text: "发现新版本 v\(candidate.version.description)",
                    color: BTScreenTheme.captureEmerald,
                    isPulsing: true
                )

                if let sizeText = candidate.formattedAssetSize {
                    Text(sizeText)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }

            if !candidate.releaseNotes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ScrollView {
                    Text(candidate.releaseNotes)
                        .font(.system(size: 12))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(minHeight: 60, maxHeight: 130)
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

    // MARK: - 4. Collapsed Advanced Settings (Optimal Defaults Pre-Configured)

    private var advancedSettingsCard: some View {
        DisclosureGroup(isExpanded: $isAdvancedExpanded) {
            VStack(alignment: .leading, spacing: 14) {
                Divider()
                    .padding(.top, 4)

                // Pointer curve & scroll direction
                VStack(alignment: .leading, spacing: 8) {
                    Text("鼠标与滚轮细节")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        ForEach(PointerAccelerationCurve.allCases) { curve in
                            curveSegment(curve)
                        }
                    }

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                        spacing: 8
                    ) {
                        toggleRow("自然滚动方向", isOn: $viewModel.settings.naturalScrolling)
                        toggleRow("横向双指滚动", isOn: $viewModel.settings.enableHorizontalScroll)
                    }
                }

                // Behavior & Multi-device
                VStack(alignment: .leading, spacing: 8) {
                    Text("控制行为与多台手机")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)

                    hotkeyRecorderRow(
                        label: "切换手机",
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
                        spacing: 8
                    ) {
                        toggleRow("连按三次 Esc 退出控制", isOn: $viewModel.settings.enableTripleEscExit)
                        toggleRow("显示顶部控制提示条", isOn: $viewModel.settings.showFloatingHUD)
                        toggleRow("控制手机时隐藏电脑光标", isOn: $viewModel.settings.lockLocalCursorWhileCapturing)
                        toggleRow("⌘+Tab 显示独立手机图标", isOn: $viewModel.settings.enableCmdTabDeviceApps)
                        toggleRow("电脑常用快捷键自动转换", isOn: $viewModel.settings.enableMacShortcutMapping)
                        toggleRow("打开软件时自动准备连接", isOn: $viewModel.settings.autoAdvertiseOnLaunch)
                        toggleRow("连接后允许第 2 台手机接入", isOn: $viewModel.settings.keepAdvertisingWhenConnected)
                        toggleRow("启动时自动检查新版本", isOn: $viewModel.settings.autoCheckUpdatesOnLaunch)
                    }
                }

                // Maintenance & Diagnostics
                VStack(alignment: .leading, spacing: 8) {
                    Text("排障与辅助工具")
                        .font(.system(size: 12, weight: .semibold))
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

                            ScrollView {
                                LazyVStack(alignment: .leading, spacing: 4) {
                                    ForEach(viewModel.diagnosticLogs.reversed()) { entry in
                                        Text("[\(Self.timeFormatter.string(from: entry.timestamp))] \(entry.message)")
                                            .font(.system(size: 11, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(8)
                            }
                            .frame(height: 120)
                            .background {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.black.opacity(0.05))
                            }
                        }
                    } label: {
                        Text("查看运行记录（\(viewModel.diagnosticLogs.count) 条）")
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
        .glassCard()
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
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(width: 72, alignment: .leading)

            if isRecordingThis {
                HStack(spacing: 6) {
                    StatusPulseDot(color: BTScreenTheme.brandCyan, isPulsing: true, size: 6.5)
                        .frame(width: 12, height: 12)
                    Text(recorderHint ?? "按下新组合键（含 ⌃/⌥/⌘），按 Esc 取消")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(recorderHint == nil ? BTScreenTheme.brandSapphire : BTScreenTheme.warningAmber)
                        .lineLimit(1)
                }
            } else {
                HotkeyKeycapsView(combo: combo, style: .standard)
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
        .padding(.horizontal, 12)
        .frame(height: BTScreenTheme.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    private func sliderRow(title: String, value: Binding<Double>, tint: Color) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .frame(width: 72, alignment: .leading)

            Slider(value: value, in: 0.2...3.0, step: 0.1)
                .tint(tint)

            Text(String(format: "%.1f×", value.wrappedValue))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .frame(width: 46, height: 22)
                .background(Capsule().fill(tint.opacity(0.12)))
        }
        .frame(height: 30)
    }

    private func curveSegment(_ curve: PointerAccelerationCurve) -> some View {
        let isSelected = viewModel.settings.accelerationCurve == curve
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                viewModel.settings.accelerationCurve = curve
            }
        } label: {
            Text(shortCurveTitle(curve))
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? BTScreenTheme.brandSapphire : .primary)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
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

// MARK: - Compact Permission Row

private struct SimplePermissionRow: View {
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
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(accent.opacity(0.13))
                    .frame(width: 32, height: 32)
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                    StatusBadgePill(text: isGranted ? "已开启" : "需开启", color: accent)
                }
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button(isGranted ? "查看" : actionTitle, action: onAction)
                .buttonStyle(TactilePillButtonStyle(variant: isGranted ? .secondary : .primary, compact: true))
        }
        .padding(.horizontal, 12)
        .frame(height: 54)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }
}
