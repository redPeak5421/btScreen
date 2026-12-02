import SwiftUI
import BTScreenCore

public struct IOSGuideView: View {
    public enum IOSVersionGroup: String, CaseIterable, Identifiable {
        case ios26AndLater
        case ios15To18

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .ios26AndLater:
                return "iOS 26 / 27（新版）"
            case .ios15To18:
                return "iOS 15 – 18"
            }
        }

        var accessibilityMenuName: String {
            switch self {
            case .ios26AndLater:
                return "无障碍"
            case .ios15To18:
                return "辅助功能"
            }
        }

        var fullKeyboardPath: String {
            switch self {
            case .ios26AndLater:
                return "设置 › 无障碍 › 键盘与打字 › 完全键盘控制 › 关闭"
            case .ios15To18:
                return "设置 › 辅助功能 › 键盘 › 完全键盘控制 › 关闭"
            }
        }
    }

    @ObservedObject public var viewModel: AppViewModel
    public var onJumpToConnection: () -> Void

    @State private var selectedVersion: IOSVersionGroup = .ios26AndLater

    public init(viewModel: AppViewModel, onJumpToConnection: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.onJumpToConnection = onJumpToConnection
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "手机设置指南") {
                    HStack(spacing: 8) {
                        versionPicker
                        Button("返回连接", action: onJumpToConnection)
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                    }
                }

                pairingCard
                virtualMouseCard
                shortcutsCard
            }
            .padding(BTScreenTheme.pagePadding)
        }
    }

    // MARK: - iOS Version Switcher

    private var versionPicker: some View {
        HStack(spacing: 3) {
            ForEach(IOSVersionGroup.allCases) { group in
                let isSelected = selectedVersion == group
                Button {
                    withAnimation(.easeInOut(duration: 0.14)) {
                        selectedVersion = group
                    }
                } label: {
                    Text(group.title)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? .white : .secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background {
                            if isSelected {
                                Capsule(style: .continuous)
                                    .fill(BTScreenTheme.brandSapphire)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }

    // MARK: - 1. Bluetooth Connection

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: "1. 连接蓝牙", icon: "iphone.radiowaves.left.and.right")

            settingPathRow(
                label: "配对连接",
                value: "手机「设置 › 蓝牙」› 在下方列表点击「\(viewModel.hostBluetoothName)」",
                badge: "第 1 步",
                badgeColor: BTScreenTheme.brandSapphire
            )

            settingPathRow(
                label: "连接无光标",
                value: "如连接后没有鼠标圆点，先完成下方「开启鼠标光标」；仍无效则在蓝牙中点 ⓘ「忽略此设备」重连一次",
                badge: "常见问题",
                badgeColor: BTScreenTheme.neutralSlate
            )
        }
        .glassCard()
    }

    // MARK: - 2. Version-Specific iOS Accessibility Paths

    private var virtualMouseCard: some View {
        let menu = selectedVersion.accessibilityMenuName
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(
                title: "2. 手机必改设置（\(selectedVersion.title)）",
                subtitle: selectedVersion == .ios26AndLater
                    ? "新版系统中原「辅助功能」已更名为「无障碍」"
                    : "适用于 iOS 15 至 iOS 18 系统",
                icon: "cursorarrow.click"
            )

            settingPathRow(
                label: "开启鼠标光标",
                value: "设置 › \(menu) › 触控 › 辅助触控 › 开启「辅助触控」",
                badge: "必开",
                badgeColor: BTScreenTheme.captureEmerald
            )

            settingPathRow(
                label: "去掉蓝色框线",
                value: "\(selectedVersion.fullKeyboardPath)（若开启了「切换控制」也请关闭）",
                badge: "必关",
                badgeColor: BTScreenTheme.warningAmber
            )

            settingPathRow(
                label: "隐藏悬浮白点",
                value: "设置 › \(menu) › 触控 › 辅助触控 › 关闭「始终显示菜单」",
                badge: "推荐",
                badgeColor: BTScreenTheme.brandCyan
            )

            settingPathRow(
                label: "传文件侧键",
                value: "设置 › \(menu) › 触控 › 辅助触控 › 设备 › 点「\(viewModel.hostBluetoothName)」或「自定义更多按钮…」",
                badge: "互传用",
                badgeColor: BTScreenTheme.brandSapphire
            )

            settingPathRow(
                label: "减弱光标吸附",
                value: "设置 › \(menu) › 指针控制 › 关闭「指针动画」",
                badge: "可选",
                badgeColor: BTScreenTheme.neutralSlate
            )
        }
        .glassCard()
    }

    // MARK: - 3. Shortcuts Cheat Sheet

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: "3. 控制手机常用快捷键", icon: "keyboard")

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                spacing: 8
            ) {
                shortcutRow(keys: ["⌘", "C", "/", "V"], label: "手机内复制 / 粘贴 / 全选(⌘A)")
                shortcutRow(keys: ["⌘", "⇧", "V"], label: "将电脑剪贴板粘贴到手机")
                shortcutRow(keys: ["⌘", "H"], label: "返回手机主屏幕")
                shortcutRow(keys: ["⌘", "Space"], label: "打开搜索 / 快速切换应用")
                shortcutRow(keys: ["⇪"], label: "切换手机中英文输入法")
                shortcutRow(keys: ["⌘", "⇧", "3"], label: "手机截屏")
                shortcutRow(keys: ["⇧", "Return"], label: "聊天输入换行")
                shortcutRow(keys: ["F7–F12"], label: "控制音乐播放与手机音量")
            }
        }
        .glassCard()
    }

    // MARK: - Uniform Row Builders

    private func settingPathRow(label: String, value: String, badge: String, badgeColor: Color) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .frame(width: 84, alignment: .leading)

            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(.primary.opacity(0.82))
                .fixedSize(horizontal: false, vertical: true)

            Spacer(minLength: 6)

            Text(badge)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(Capsule().fill(badgeColor.opacity(0.12)))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(minHeight: 38)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }

    private func shortcutRow(keys: [String], label: String) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 3) {
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    if key == "/" {
                        Text("/")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    } else {
                        KeycapView(key, compact: true)
                    }
                }
            }
            .frame(minWidth: 82, alignment: .leading)

            Text(label)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }
}
