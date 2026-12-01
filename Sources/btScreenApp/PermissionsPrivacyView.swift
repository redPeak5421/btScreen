import AppKit
import SwiftUI
import BTScreenCore

public struct PermissionsPrivacyView: View {
    @ObservedObject public var viewModel: AppViewModel
    @State private var isLogExpanded = false
    @State private var didCopyLog = false

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "权限与日志") {
                    HStack(spacing: 8) {
                        Button("定位 App") {
                            viewModel.revealAppInFinder()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                        .help("在 Finder 中定位 btScreen.app，可直接拖入系统权限列表")

                        Button("刷新") {
                            viewModel.refreshPermissions()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                    }
                }

                permissionsListCard
                diagnosticLogCard

                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 11.5))
                        .foregroundStyle(BTScreenTheme.captureEmerald)
                    Text("本地直连运行 · 零遥测 · 零按键与剪贴板落盘（仅版本检查访问 GitHub Releases）")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)
            }
            .padding(BTScreenTheme.pagePadding)
        }
        .onAppear {
            viewModel.refreshPermissions()
        }
    }

    // MARK: - 3 Uniform Permission Rows

    private var permissionsListCard: some View {
        VStack(spacing: 10) {
            PermissionRow(
                title: "蓝牙",
                reason: "广播 BLE 虚拟鼠标与键盘",
                icon: "dot.radiowaves.left.and.right",
                status: viewModel.permissions.bluetooth,
                primaryTitle: nil,
                onPrimary: nil,
                onSettings: { viewModel.openBluetoothSettings() }
            )

            PermissionRow(
                title: "辅助功能",
                reason: "接管键鼠输入与全局切屏热键",
                icon: "figure.stand.line.dotted.figure.stand",
                status: viewModel.permissions.accessibility,
                primaryTitle: viewModel.permissions.accessibility == .granted ? nil : "授权",
                onPrimary: { viewModel.requestAccessibility() },
                onSettings: { viewModel.openAccessibilitySettings() }
            )

            PermissionRow(
                title: "输入监控",
                reason: "增强底层键鼠捕获（可选）",
                icon: "keyboard.badge.eye",
                status: viewModel.permissions.inputMonitoring,
                primaryTitle: viewModel.permissions.inputMonitoring == .granted ? nil : "授权",
                onPrimary: { viewModel.requestInputMonitoring() },
                onSettings: { viewModel.openInputMonitoringSettings() }
            )
        }
        .glassCard()
    }

    // MARK: - Collapsible Diagnostic Log

    private var diagnosticLogCard: some View {
        DisclosureGroup(isExpanded: $isLogExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("仅含蓝牙与系统状态事件")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    Spacer(minLength: 8)

                    Button(didCopyLog ? "已复制" : "复制") {
                        copyLogsToPasteboard()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                    Button("清空") {
                        viewModel.clearDiagnosticLogs()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
                .padding(.top, 8)

                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(viewModel.diagnosticLogs.reversed()) { entry in
                            HStack(alignment: .top, spacing: 8) {
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.tertiary)

                                Text(entry.category.rawValue)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(categoryColor(entry.category))
                                    .frame(width: 30)
                                    .padding(.vertical, 1)
                                    .background(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .fill(categoryColor(entry.category).opacity(0.13))
                                    )

                                Text(entry.message)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.primary)
                                    .textSelection(.enabled)

                                Spacer(minLength: 0)
                            }
                        }
                    }
                    .padding(10)
                }
                .frame(height: 150)
                .background {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .fill(Color.black.opacity(0.06))
                }
                .overlay {
                    RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                }
            }
        } label: {
            SectionHeaderView(
                title: "运行日志",
                subtitle: "\(viewModel.diagnosticLogs.count) 条",
                icon: "terminal.fill"
            )
        }
        .glassCard()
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

    private func categoryColor(_ category: DiagnosticEntry.Category) -> Color {
        switch category {
        case .bluetooth: return BTScreenTheme.brandSapphire
        case .capture: return BTScreenTheme.captureEmerald
        case .permission: return BTScreenTheme.warningAmber
        case .update: return BTScreenTheme.brandCyan
        case .system: return BTScreenTheme.neutralSlate
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - Uniform Permission Row

private struct PermissionRow: View {
    let title: String
    let reason: String
    let icon: String
    let status: PermissionStatus
    let primaryTitle: String?
    let onPrimary: (() -> Void)?
    let onSettings: () -> Void

    private var statusTitle: String {
        switch status {
        case .granted: return "已授权"
        case .denied: return "未授权"
        case .undetermined: return "待确认"
        }
    }

    private var statusColor: Color {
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
                    .fill(statusColor.opacity(0.13))
                    .frame(width: 34, height: 34)
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(statusColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                    StatusBadgePill(text: statusTitle, color: statusColor)
                }

                Text(reason)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                if let primaryTitle, let onPrimary {
                    Button(primaryTitle, action: onPrimary)
                        .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))
                }

                Button("设置", action: onSettings)
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 58)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
        .overlay {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
        }
    }
}
