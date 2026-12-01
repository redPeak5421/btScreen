import AppKit
import SwiftUI
import BTScreenCore
import BTScreenUpdate

public struct SoftwareUpdateView: View {
    @ObservedObject public var viewModel: AppViewModel

    public init(viewModel: AppViewModel) {
        self.viewModel = viewModel
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "版本与更新") {
                    HStack(spacing: 8) {
                        Button {
                            viewModel.openGitHubReleasesPage()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "safari")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("GitHub Releases")
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))

                        Button {
                            viewModel.checkForUpdates(userInitiated: true)
                        } label: {
                            HStack(spacing: 5) {
                                if case .checking = viewModel.updateStatus {
                                    ProgressView()
                                        .controlSize(.small)
                                        .scaleEffect(0.70)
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

                currentVersionCard
                releaseStatusCard
                securityNoteFooter
            }
            .padding(BTScreenTheme.pagePadding)
        }
    }

    // MARK: - Card 1: Installed Version & Update Preferences

    private var currentVersionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(BTScreenTheme.brandGradient)
                        .frame(width: 50, height: 50)
                        .shadow(color: BTScreenTheme.brandSapphire.opacity(0.30), radius: 6, x: 0, y: 2)

                    Image(systemName: "keyboard.badge.ellipsis")
                        .font(.system(size: 21, weight: .semibold))
                        .foregroundStyle(.white)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("btScreen")
                            .font(.system(size: 16, weight: .bold, design: .rounded))

                        StatusBadgePill(
                            text: "\(viewModel.currentAppVersionDisplay) (Build \(viewModel.currentAppBuildDisplay))",
                            color: BTScreenTheme.brandSapphire,
                            icon: "checkmark.seal.fill"
                        )
                    }

                    HStack(spacing: 6) {
                        Text("发布源：github.com/\(viewModel.githubRepositorySlug)")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(.secondary)

                        if let lastCheck = viewModel.settings.lastUpdateCheckTimestamp {
                            Text("· 上次检查 \(Self.dateTimeFormatter.string(from: lastCheck))")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .lineLimit(1)
                }

                Spacer(minLength: 8)
            }

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                spacing: 10
            ) {
                preferenceToggleRow("启动时自动检查新版本", isOn: $viewModel.settings.autoCheckUpdatesOnLaunch)
                preferenceToggleRow("接收预览版更新 (Pre-release)", isOn: $viewModel.settings.includePrereleaseUpdates)
            }
        }
        .glassCard()
    }

    // MARK: - Card 2: Dynamic Update Status & One-Click Upgrade

    @ViewBuilder
    private var releaseStatusCard: some View {
        switch viewModel.updateStatus {
        case .idle:
            VStack(alignment: .leading, spacing: 10) {
                SectionHeaderView(
                    title: "在线升级管理",
                    subtitle: "通过 GitHub Releases 自动分发与校验",
                    icon: "arrow.down.circle.fill"
                )

                Text("点击右上角「检查更新」，应用将查询 GitHub 仓库最新 Release 版本，校验 SHA-256 摘要与 macOS 代码签名后自动完成替换升级与重启。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .glassCard()

        case .checking:
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)

                VStack(alignment: .leading, spacing: 3) {
                    Text("正在连接 GitHub Releases 检查更新…")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text("仓库：\(viewModel.githubRepositorySlug)")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .frame(minHeight: 54)
            .glassCard()

        case .upToDate(let current, let checkedAt, let note):
            HStack(spacing: 14) {
                ZStack {
                    Circle()
                        .fill(BTScreenTheme.captureEmerald.opacity(0.14))
                        .frame(width: 44, height: 44)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(BTScreenTheme.captureEmerald)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text("当前已是最新版本（v\(current)）")
                        .font(.system(size: 14, weight: .bold))
                    Text(note ?? "检查时间：\(Self.dateTimeFormatter.string(from: checkedAt))")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 0)
            }
            .glassCard(highlighted: true, accentColor: BTScreenTheme.captureEmerald)

        case .updateAvailable(let candidate):
            candidateDetailCard(candidate: candidate, activeState: .available)

        case .downloading(let candidate, let received, let total):
            candidateDetailCard(candidate: candidate, activeState: .downloading(received: received, total: total))

        case .verifying(let candidate):
            candidateDetailCard(candidate: candidate, activeState: .verifying)

        case .readyToInstall(let artifact):
            candidateDetailCard(candidate: artifact.candidate, activeState: .ready(artifact: artifact))

        case .installing(let version):
            HStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                VStack(alignment: .leading, spacing: 3) {
                    Text("正在安装 btScreen v\(version) 并自动重启…")
                        .font(.system(size: 13.5, weight: .bold))
                    Text("即将安全退出当前进程并切换至新版本")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .glassCard(highlighted: true, accentColor: BTScreenTheme.captureEmerald)

        case .failed(let message):
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(BTScreenTheme.dangerCoral)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("检查或下载更新未成功")
                            .font(.system(size: 13.5, weight: .bold))
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }

                HStack(spacing: 8) {
                    Button("重试检查") {
                        viewModel.checkForUpdates(userInitiated: true)
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .primary, compact: true))

                    Button("打开 GitHub Releases 手动下载") {
                        viewModel.openGitHubReleasesPage()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }
            }
            .glassCard(highlighted: true, accentColor: BTScreenTheme.dangerCoral)
        }
    }

    // MARK: - Candidate Release Detail & Progress Card

    private enum CandidateVisualState {
        case available
        case downloading(received: Int64, total: Int64)
        case verifying
        case ready(artifact: PreparedUpdateArtifact)
    }

    private func candidateDetailCard(
        candidate: ReleaseUpdateCandidate,
        activeState: CandidateVisualState
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                SectionHeaderView(
                    title: candidate.title,
                    subtitle: candidate.publishedAt.map { "发布于 \(Self.dateFormatter.string(from: $0))" },
                    icon: "sparkles"
                )

                if candidate.isPrerelease {
                    StatusBadgePill(text: "预览版", color: BTScreenTheme.warningAmber, icon: "flask.fill")
                } else {
                    StatusBadgePill(
                        text: "新版本 v\(candidate.version.description)",
                        color: BTScreenTheme.captureEmerald,
                        isPulsing: true
                    )
                }
            }

            if let asset = candidate.primaryAsset {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(BTScreenTheme.brandSapphire)

                    Text(asset.name)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)

                    if let sizeText = candidate.formattedAssetSize {
                        Text("· \(sizeText)")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    if asset.inlineSHA256Hex != nil || candidate.checksumAsset != nil {
                        StatusBadgePill(
                            text: "SHA-256 校验",
                            color: BTScreenTheme.brandCyan,
                            icon: "checkmark.shield.fill"
                        )
                    }

                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.035))
                }
            }

            // Release Notes Box
            ScrollView {
                Text(candidate.releaseNotes)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(minHeight: 84, maxHeight: 170)
            .background {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .fill(Color.black.opacity(0.05))
            }
            .overlay {
                RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
            }

            // Progress / Verification / Action Row
            switch activeState {
            case .available:
                HStack(spacing: 8) {
                    if let asset = candidate.primaryAsset {
                        Button {
                            viewModel.downloadAndInstallUpdate(autoInstallWhenReady: asset.kind == .appZip)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.system(size: 13, weight: .semibold))
                                Text(asset.kind.actionButtonLabel)
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .capture))
                    } else {
                        Button {
                            NSWorkspace.shared.open(candidate.htmlURL)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "safari.fill")
                                Text("前往 GitHub Release 下载")
                            }
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .primary))
                    }

                    Button("查看发布页") {
                        NSWorkspace.shared.open(candidate.htmlURL)
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary))

                    if viewModel.settings.skippedUpdateVersion != candidate.version.description {
                        Button("忽略此版本") {
                            viewModel.skipAvailableUpdateVersion()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                    }
                }

            case .downloading(let received, let total):
                VStack(alignment: .leading, spacing: 8) {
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
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)

                        Spacer(minLength: 8)

                        Button("取消下载") {
                            viewModel.cancelUpdateDownload()
                        }
                        .buttonStyle(TactilePillButtonStyle(variant: .stop, compact: true))
                    }
                }

            case .verifying:
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在校验 SHA-256 哈希摘要与 macOS 应用签名…")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .frame(height: 34)

            case .ready(let artifact):
                HStack(spacing: 8) {
                    Button {
                        viewModel.applyReadyUpdateAndRelaunch()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "bolt.circle.fill")
                                .font(.system(size: 13, weight: .semibold))
                            Text(
                                isAppBundlePayload(artifact)
                                    ? "立即替换安装并重启 btScreen"
                                    : "打开已校验安装包"
                            )
                        }
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .capture))

                    Button("在 Finder 中查看") {
                        viewModel.revealPreparedUpdateInFinder()
                    }
                    .buttonStyle(TactilePillButtonStyle(variant: .secondary))
                }
            }
        }
        .glassCard(highlighted: true, accentColor: BTScreenTheme.captureEmerald)
    }

    // MARK: - Footer Security & TCC Note

    private var securityNoteFooter: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.shield.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(BTScreenTheme.captureEmerald)
                Text("安全升级机制：直接对接 GitHub 官方 Releases API，强制校验 SHA-256 与代码签名，失败自动回滚。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.system(size: 11.5))
                    .foregroundStyle(BTScreenTheme.brandSapphire)
                Text("提示：覆盖升级完成后，如全局切屏快捷键未响应，前往「系统设置 › 隐私与安全性 › 辅助功能」将 btScreen 开关先关再开一次即可。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 4)
    }

    // MARK: - Helpers

    private func isAppBundlePayload(_ artifact: PreparedUpdateArtifact) -> Bool {
        if case .appBundle = artifact.payload { return true }
        return false
    }

    private func formatByteProgress(received: Int64, total: Int64) -> String {
        let recvMB = Double(received) / (1024.0 * 1024.0)
        if total > 0 {
            let totalMB = Double(total) / (1024.0 * 1024.0)
            let pct = Int((Double(received) / Double(total) * 100.0).rounded())
            return String(format: "已下载 %.1f / %.1f MB (%d%%)", recvMB, totalMB, min(max(pct, 0), 100))
        }
        return String(format: "已下载 %.1f MB", recvMB)
    }

    private func preferenceToggleRow(_ title: String, isOn: Binding<Bool>) -> some View {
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

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private static let dateTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()
}
