import SwiftUI
import BTScreenCore

public enum SidebarSection: String, CaseIterable, Identifiable {
    case connection
    case fileTransfer
    case trackpadHotkey
    case iosGuide
    case permissionsPrivacy
    case softwareUpdate

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .connection: return "连接与多屏"
        case .fileTransfer: return "无感互传"
        case .trackpadHotkey: return "触控与热键"
        case .iosGuide: return "iOS 设置"
        case .permissionsPrivacy: return "权限与日志"
        case .softwareUpdate: return "版本与更新"
        }
    }

    public var icon: String {
        switch self {
        case .connection: return "display.2"
        case .fileTransfer: return "arrow.up.doc.on.clipboard"
        case .trackpadHotkey: return "hand.draw"
        case .iosGuide: return "iphone"
        case .permissionsPrivacy: return "lock.shield"
        case .softwareUpdate: return "arrow.down.circle"
        }
    }
}

public struct MainDashboardView: View {
    @ObservedObject public var viewModel: AppViewModel
    @State private var selectedSection: SidebarSection = .connection
    @State private var columnVisibility: NavigationSplitViewVisibility = .all

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebarContent
                .navigationSplitViewColumnWidth(
                    min: BTScreenTheme.sidebarWidth,
                    ideal: BTScreenTheme.sidebarWidth,
                    max: BTScreenTheme.sidebarWidth
                )
        } detail: {
            detailContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 700, minHeight: 480)
        .task {
            viewModel.bootstrap()
        }
        .onChange(of: viewModel.requestedSidebarSection) { _, requested in
            guard let requested else { return }
            withAnimation(.easeInOut(duration: 0.14)) {
                selectedSection = requested
            }
            viewModel.requestedSidebarSection = nil
        }
    }

    // MARK: - Sidebar

    private var sidebarContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(viewModel.isCapturing ? BTScreenTheme.captureGradient : BTScreenTheme.brandGradient)
                        .frame(width: 30, height: 30)

                    Image(systemName: viewModel.isCapturing ? "keyboard.fill" : "keyboard")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("btScreen")
                        .font(.system(size: 14.5, weight: .bold, design: .rounded))
                    Text("蓝牙键鼠 · \(viewModel.currentAppVersionDisplay)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.top, 14)
            .padding(.bottom, 16)

            VStack(spacing: 4) {
                ForEach(SidebarSection.allCases) { section in
                    SidebarRow(
                        section: section,
                        isSelected: selectedSection == section,
                        badgeColor: badgeColor(for: section)
                    ) {
                        withAnimation(.easeInOut(duration: 0.14)) {
                            selectedSection = section
                        }
                    }
                }
            }
            .padding(.horizontal, 10)

            Spacer(minLength: 12)

            sidebarLiveStatusChip
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
        }
    }

    private var sidebarLiveStatusChip: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 7) {
                StatusPulseDot(
                    color: statusColor,
                    isPulsing: viewModel.isCapturing || viewModel.isAdvertising,
                    size: 7
                )
                .frame(width: 12, height: 12)

                Text(viewModel.statusBadgeTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 0)
            }

            if viewModel.canStartCapture {
                Button {
                    viewModel.toggleCapture()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: viewModel.isCapturing ? "stop.fill" : "play.fill")
                            .font(.system(size: 9.5, weight: .bold))
                        Text(viewModel.isCapturing ? "返回 Mac" : "接管")
                            .font(.system(size: 11.5, weight: .semibold))
                        Spacer(minLength: 0)
                        Text(viewModel.settings.toggleHotkey.displayString)
                            .font(.system(size: 10, weight: .medium, design: .rounded))
                            .opacity(0.85)
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(
                    TactilePillButtonStyle(
                        variant: viewModel.isCapturing ? .stop : .capture,
                        compact: true
                    )
                )
            }
        }
        .padding(10)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(.regularMaterial)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    viewModel.isCapturing
                        ? BTScreenTheme.captureEmerald.opacity(0.45)
                        : Color.primary.opacity(0.08),
                    lineWidth: 0.8
                )
        }
    }

    // MARK: - Detail Router

    @ViewBuilder
    private var detailContent: some View {
        switch selectedSection {
        case .connection:
            ConnectionView(
                viewModel: viewModel,
                onOpenPermissions: { selectedSection = .permissionsPrivacy },
                onOpenGuide: { selectedSection = .iosGuide },
                onOpenTransfer: { selectedSection = .fileTransfer }
            )
        case .fileTransfer:
            FileTransferView(
                state: viewModel.transferPanelState,
                enableCrossDevicePaste: $viewModel.settings.enableCrossDevicePaste,
                forceOfflineShortcutTemplate: $viewModel.settings.forceOfflineShortcutTemplate,
                onDropFiles: { urls in viewModel.dropFiles(urls) },
                onPickFiles: { viewModel.pickAndSendFiles() },
                onTriggerCrossDevicePaste: { viewModel.triggerCrossDevicePaste() },
                onPushShortcutAirDrop: { isFile in viewModel.pushShortcutViaAirDrop(isFileDrop: isFile) },
                onOpenSetupOnPhoneViaBLE: { viewModel.openTransferSetupOnPhoneViaBLE() },
                onTypeEndpointViaBLE: { isFile in viewModel.typeTransferEndpointViaBLE(isFileDrop: isFile) },
                onPulseMouseSideButton: { btn in viewModel.pulseMouseSideButton(btn) },
                onRegeneratePairKey: { viewModel.regenerateTransferPairKey() }
            )
        case .trackpadHotkey:
            TrackpadHotkeyView(viewModel: viewModel)
        case .iosGuide:
            IOSGuideView(
                viewModel: viewModel,
                onJumpToConnection: { selectedSection = .connection }
            )
        case .permissionsPrivacy:
            PermissionsPrivacyView(viewModel: viewModel)
        case .softwareUpdate:
            SoftwareUpdateView(viewModel: viewModel)
        }
    }

    // MARK: - Helpers

    private func badgeColor(for section: SidebarSection) -> Color? {
        switch section {
        case .connection:
            if viewModel.isCapturing { return BTScreenTheme.captureEmerald }
            if viewModel.connectionState.isConnected { return BTScreenTheme.brandSapphire }
            return nil
        case .permissionsPrivacy:
            return viewModel.permissions.accessibility == .granted ? nil : BTScreenTheme.warningAmber
        case .softwareUpdate:
            return viewModel.hasAvailableUpdateBadge ? BTScreenTheme.captureEmerald : nil
        case .fileTransfer, .trackpadHotkey, .iosGuide:
            return nil
        }
    }

    private var statusColor: Color {
        if viewModel.isCapturing { return BTScreenTheme.captureEmerald }
        switch viewModel.connectionState {
        case .idle: return BTScreenTheme.neutralSlate
        case .advertising, .connecting: return BTScreenTheme.brandCyan
        case .connected: return BTScreenTheme.brandSapphire
        case .error: return BTScreenTheme.dangerCoral
        }
    }
}

// MARK: - Sidebar Row

private struct SidebarRow: View {
    let section: SidebarSection
    let isSelected: Bool
    let badgeColor: Color?
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: section.icon)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? BTScreenTheme.brandSapphire : .secondary)
                    .frame(width: 18, alignment: .center)

                Text(section.title)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                Spacer(minLength: 4)

                if let badgeColor {
                    Circle()
                        .fill(badgeColor)
                        .frame(width: 6.5, height: 6.5)
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        isSelected
                            ? BTScreenTheme.brandSapphire.opacity(0.13)
                            : (isHovered ? Color.primary.opacity(0.045) : Color.clear)
                    )
            }
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
