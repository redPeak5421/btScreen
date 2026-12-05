import AppKit
import SwiftUI
import BTScreenCore

public struct MenuBarPopoverView: View {
    @ObservedObject public var viewModel: AppViewModel
    @Environment(\.openWindow) private var openWindow

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerSection
            primaryActionButton

            if viewModel.deviceListEntries.count >= 2 {
                multiDevicePopoverSection
            }

            if viewModel.canStartCapture {
                quickActionsRow
            }

            Divider()
            footerActions
        }
        .padding(12)
        .frame(width: 256)
        .task {
            viewModel.bootstrap()
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 9) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(viewModel.isCapturing ? BTScreenTheme.captureGradient : BTScreenTheme.brandGradient)
                    .frame(width: 30, height: 30)
                Image(
                    systemName: viewModel.isCapturing
                        ? (viewModel.activePrimaryTargetOS == .windows ? "desktopcomputer" : "iphone.radiowaves.left.and.right")
                        : "keyboard"
                )
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("btScreen")
                    .font(.system(size: 13.5, weight: .bold, design: .rounded))
                Text(statusSubtext)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            StatusPulseDot(
                color: statusColor,
                isPulsing: viewModel.isCapturing || viewModel.isAdvertising,
                size: 7.5
            )
            .frame(width: 14, height: 14)
        }
    }

    // MARK: - Primary Toggle Button

    private var primaryActionButton: some View {
        Group {
            if viewModel.canStartCapture {
                Button {
                    if !viewModel.isCapturing {
                        NSApplication.shared.keyWindow?.orderOut(nil)
                    }
                    viewModel.toggleCapture()
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: viewModel.isCapturing ? "stop.circle.fill" : "play.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                        Text(viewModel.isCapturing ? "返回 Mac" : "开始接管")
                        Spacer(minLength: 4)
                        Text(viewModel.settings.toggleHotkey.displayString)
                            .font(.system(size: 10, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.white.opacity(0.20)))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(TactilePillButtonStyle(variant: viewModel.isCapturing ? .stop : .capture))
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
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(TactilePillButtonStyle(variant: viewModel.isAdvertising ? .secondary : .primary))
            }
        }
    }

    // MARK: - Multi-Device Quick Switcher

    private var multiDevicePopoverSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("设备 (\(viewModel.connectedPeers.count) 在线)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    let nextMode: MultiDeviceRoutingMode = viewModel.settings.multiDeviceRoutingMode == .singlePrimary
                        ? .keyboardBroadcast
                        : .singlePrimary
                    viewModel.setMultiDeviceRoutingMode(nextMode)
                } label: {
                    Text(viewModel.settings.multiDeviceRoutingMode == .singlePrimary ? "开启同输" : "键盘同输中")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(
                            viewModel.settings.multiDeviceRoutingMode == .singlePrimary
                                ? .secondary
                                : BTScreenTheme.captureEmerald
                        )
                }
                .buttonStyle(.plain)
            }

            ForEach(viewModel.deviceListEntries.prefix(4)) { item in
                Button {
                    viewModel.selectPrimaryDevice(item.id)
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(item.isConnected ? (item.isPrimary ? BTScreenTheme.captureEmerald : BTScreenTheme.brandSapphire) : BTScreenTheme.neutralSlate.opacity(0.5))
                            .frame(width: 6, height: 6)
                        Text(item.alias)
                            .font(.system(size: 11.5, weight: item.isPrimary ? .semibold : .regular))
                            .foregroundStyle(item.isConnected ? .primary : .secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if item.isPrimary {
                            Text("主控")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(BTScreenTheme.captureEmerald)
                        } else if item.isReceivingKeyboard {
                            Text("同输")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(BTScreenTheme.brandCyan)
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 26)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(item.isPrimary ? BTScreenTheme.captureEmerald.opacity(0.10) : Color.primary.opacity(0.035))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Quick iOS Actions

    private var quickActionsRow: some View {
        HStack(spacing: 6) {
            popoverQuickButton(title: "主屏", icon: "house.fill") {
                viewModel.sendIOSQuickAction(.home)
            }
            popoverQuickButton(title: "软键盘", icon: "keyboard.chevron.compact.down") {
                viewModel.sendIOSQuickAction(.toggleSoftKeyboard)
            }
            popoverQuickButton(title: "截屏", icon: "camera.viewfinder") {
                viewModel.sendIOSQuickAction(.screenshot)
            }
        }
    }

    private func popoverQuickButton(title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(BTScreenTheme.brandSapphire)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 48)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.045))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            }
        }
        .buttonStyle(.plain)
    }

    // MARK: - Footer

    private var footerActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if viewModel.hasAvailableUpdateBadge,
               let candidate = viewModel.updateStatus.availableCandidate {
                let accentColor = candidate.isPrerelease ? BTScreenTheme.warningAmber : BTScreenTheme.captureEmerald
                Button {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    openWindow(id: "dashboard")
                    viewModel.requestedSidebarSection = .settings
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accentColor)
                        Text(candidate.isPrerelease
                             ? "发现预览版 v\(candidate.version.description)"
                             : "发现新版本 v\(candidate.version.description)")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 4)
                        Text("升级")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(accentColor)
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(accentColor.opacity(0.11))
                    )
                }
                .buttonStyle(.plain)
            }

            HStack {
                Button {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    openWindow(id: "dashboard")
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "macwindow")
                            .font(.system(size: 11.5))
                        Text("主窗口")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.primary)

                Spacer()

                Button {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    openWindow(id: "dashboard")
                    viewModel.navigateToSoftwareUpdateAndCheck()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 10.5))
                        Text("检查更新")
                            .font(.system(size: 11.5))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)

                Spacer()

                Button {
                    viewModel.shutdown()
                    NSApplication.shared.terminate(nil)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "power")
                            .font(.system(size: 10.5))
                        Text("退出")
                            .font(.system(size: 12))
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Visual Helpers

    private var statusColor: Color {
        if viewModel.isCapturing { return BTScreenTheme.captureEmerald }
        switch viewModel.connectionState {
        case .idle: return BTScreenTheme.neutralSlate
        case .advertising, .connecting: return BTScreenTheme.brandCyan
        case .connected: return BTScreenTheme.brandSapphire
        case .error: return BTScreenTheme.dangerCoral
        }
    }

    private var statusSubtext: String {
        if viewModel.isCapturing { return "正在控制 \(viewModel.activePrimaryAlias)" }
        switch viewModel.connectionState {
        case .idle: return "未广播"
        case .advertising: return "等待连接「\(viewModel.hostBluetoothName)」"
        case .connecting: return "连接中..."
        case .connected: return "\(viewModel.activePrimaryAlias) 已连接"
        case .error: return "连接异常"
        }
    }
}
