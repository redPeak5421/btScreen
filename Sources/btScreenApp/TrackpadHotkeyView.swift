import AppKit
import SwiftUI
import BTScreenCore

public struct TrackpadHotkeyView: View {
    @ObservedObject public var viewModel: AppViewModel

    private enum RecordingTarget {
        case toggleCapture
        case switchDevice
    }

    @State private var recordingTarget: RecordingTarget? = nil
    @State private var recorderHint: String?
    @State private var keyMonitor: Any?

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "触控与热键")

                hotkeyAndBehaviorCard
                trackpadCard
            }
            .padding(BTScreenTheme.pagePadding)
        }
        .onDisappear {
            stopRecordingHotkey()
        }
    }

    // MARK: - Hotkey & Capture Behavior

    private var hotkeyAndBehaviorCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "切换热键与多设备接管", icon: "command.square.fill")

            hotkeyRecorderRow(
                label: "切屏热键",
                combo: viewModel.settings.toggleHotkey,
                target: .toggleCapture,
                canReset: viewModel.settings.toggleHotkey != .defaultToggle,
                onReset: {
                    stopRecordingHotkey()
                    recorderHint = nil
                    viewModel.settings.toggleHotkey = .defaultToggle
                }
            )

            hotkeyRecorderRow(
                label: "切机热键",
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
                spacing: 10
            ) {
                toggleRow("三击 Esc 紧急退出", isOn: $viewModel.settings.enableTripleEscExit)
                toggleRow("显示顶部悬浮提示", isOn: $viewModel.settings.showFloatingHUD)
                toggleRow("接管时锁定 Mac 光标", isOn: $viewModel.settings.lockLocalCursorWhileCapturing)
                toggleRow("连接后继续广播接入多机", isOn: $viewModel.settings.keepAdvertisingWhenConnected)
                toggleRow("macOS 快捷键自动映射", isOn: $viewModel.settings.enableMacShortcutMapping)
                toggleRow("启动时自动开启广播", isOn: $viewModel.settings.autoAdvertiseOnLaunch)
            }
        }
        .glassCard()
    }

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
                .foregroundStyle(.secondary)
                .frame(width: 60, alignment: .leading)

            if isRecordingThis {
                HStack(spacing: 6) {
                    StatusPulseDot(color: BTScreenTheme.brandCyan, isPulsing: true, size: 6.5)
                        .frame(width: 12, height: 12)
                    Text(recorderHint ?? "按下组合键（含 ⌃/⌥/⌘），Esc 取消")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(recorderHint == nil ? BTScreenTheme.brandSapphire : BTScreenTheme.warningAmber)
                        .lineLimit(1)
                }
            } else {
                HotkeyKeycapsView(combo: combo, style: .standard)
            }

            Spacer(minLength: 8)

            Button(isRecordingThis ? "取消" : "录制") {
                if isRecordingThis {
                    stopRecordingHotkey()
                } else {
                    startRecordingHotkey(target: target)
                }
            }
            .buttonStyle(TactilePillButtonStyle(variant: isRecordingThis ? .stop : .primary, compact: true))

            Button("重置", action: onReset)
                .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                .disabled(!canReset && !isRecordingThis)
        }
        .padding(.horizontal, 12)
        .frame(height: BTScreenTheme.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    // MARK: - Pointer & Scroll Feel

    private var trackpadCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeaderView(title: "虚拟鼠标与滚动", icon: "cursorarrow.rays")

            sliderRow(
                title: "指针灵敏度",
                value: $viewModel.settings.pointerSensitivity,
                tint: BTScreenTheme.brandSapphire
            )

            // Uniform 3-column acceleration curve selector
            HStack(spacing: 10) {
                ForEach(PointerAccelerationCurve.allCases) { curve in
                    curveSegment(curve)
                }
            }

            Divider()

            sliderRow(
                title: "双指滚动速度",
                value: $viewModel.settings.scrollSensitivity,
                tint: BTScreenTheme.brandCyan
            )

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                spacing: 10
            ) {
                toggleRow("自然滚动方向", isOn: $viewModel.settings.naturalScrolling)
                toggleRow("横向双指滚动", isOn: $viewModel.settings.enableHorizontalScroll)
            }
        }
        .glassCard()
    }

    // MARK: - Reusable Uniform Controls

    private func sliderRow(title: String, value: Binding<Double>, tint: Color) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 12.5, weight: .semibold))
                .frame(width: 84, alignment: .leading)

            Slider(value: value, in: 0.3...3.0, step: 0.05)
                .tint(tint)

            Text(String(format: "%.2f×", value.wrappedValue))
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .frame(width: 48, height: 22)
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
            VStack(spacing: 2) {
                Text(shortCurveTitle(curve))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isSelected ? BTScreenTheme.brandSapphire : .primary)
                Text(shortCurveSubtitle(curve))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 46)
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
        case .linear: return "线性"
        case .smooth: return "平滑（推荐）"
        case .precise: return "精细"
        }
    }

    private func shortCurveSubtitle(_ curve: PointerAccelerationCurve) -> String {
        switch curve {
        case .linear: return "1:1 等比移动"
        case .smooth: return "慢移准 · 快划远"
        case .precise: return "低速区降敏点按"
        }
    }

    private func toggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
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
                    recorderHint = "需包含 ⌃ / ⌥ / ⌘"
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
                        recorderHint = "不能与切机热键相同"
                        return true
                    }
                    viewModel.settings.toggleHotkey = newCombo
                case .switchDevice:
                    guard newCombo != viewModel.settings.toggleHotkey else {
                        recorderHint = "不能与切屏热键相同"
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
}
