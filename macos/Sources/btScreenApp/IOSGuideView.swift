import SwiftUI
import BTScreenCore

public struct IOSGuideView: View {
    public enum IOSVersionGroup: String, CaseIterable, Identifiable {
        case ios26AndLater
        case ios15To18
        case windows10And11

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .ios26AndLater:
                return "iOS 26 / 27（新版）"
            case .ios15To18:
                return "iOS 15 – 18"
            case .windows10And11:
                return "Windows 10 / 11"
            }
        }

        var accessibilityMenuName: String {
            switch self {
            case .ios26AndLater:
                return "无障碍"
            case .ios15To18:
                return "辅助功能"
            case .windows10And11:
                return "蓝牙与局域网"
            }
        }

        var fullKeyboardPath: String {
            switch self {
            case .ios26AndLater:
                return "设置 › 无障碍 › 键盘与打字 › 完全键盘控制 › 关闭"
            case .ios15To18:
                return "设置 › 辅助功能 › 键盘 › 完全键盘控制 › 关闭"
            case .windows10And11:
                return ""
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
        AdaptivePageContainer {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: selectedVersion == .windows10And11 ? "Windows 连接指南" : "手机设置指南") {
                    HStack(spacing: 8) {
                        versionPicker
                        Button("返回连接", action: onJumpToConnection)
                            .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                    }
                }

                if selectedVersion == .windows10And11 {
                    windowsSetupChecklistCard
                    windowsShortcutsCard
                } else {
                    setupChecklistCard
                    shortcutsCard
                }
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
                        .frame(height: 24)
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
        .padding(2.5)
        .background {
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
    }

    // MARK: - 1. Unified Pairing & Version-Accurate Accessibility Checklist

    private var setupChecklistCard: some View {
        let menu = selectedVersion.accessibilityMenuName
        return VStack(alignment: .leading, spacing: 7) {
            SectionHeaderView(
                title: "蓝牙连接与必改设置（\(selectedVersion.title)）",
                subtitle: selectedVersion == .ios26AndLater
                    ? "新版系统已将「辅助功能」更名为「无障碍」"
                    : "适用于 iOS 15 至 iOS 18 系统",
                icon: "cursorarrow.click"
            )

            VStack(spacing: 5) {
                settingPathRow(
                    label: "连接蓝牙",
                    value: "手机「设置 › 蓝牙」底部点「\(viewModel.hostBluetoothName)」（若无光标可点 ⓘ 忽略重连）",
                    badge: "第 1 步",
                    badgeColor: BTScreenTheme.brandSapphire
                )

                settingPathRow(
                    label: "开启鼠标光标",
                    value: "设置 › \(menu) › 触控 › 辅助触控 › 开启「辅助触控」",
                    badge: "必开",
                    badgeColor: BTScreenTheme.captureEmerald
                )

                settingPathRow(
                    label: "去掉蓝色框线",
                    value: "\(selectedVersion.fullKeyboardPath)（若开了「切换控制」也请关闭）",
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
                    value: "设置 › \(menu) › 触控 › 辅助触控 › 设备 › 点「\(viewModel.hostBluetoothName)」绑定按钮",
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
        }
        .glassCard()
    }

    // MARK: - 2. Two-Column Shortcuts Cheat Sheet

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderView(title: "控制手机常用快捷键", icon: "keyboard")

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                spacing: 6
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

    // MARK: - 3. Windows 10 / 11 LAN & BLE Setup Guide

    private var windowsSetupChecklistCard: some View {
        let codeDisplay = viewModel.windowsPairingCode.isEmpty ? "见连接页" : viewModel.windowsPairingCode
        return VStack(alignment: .leading, spacing: 7) {
            SectionHeaderView(
                title: "Windows 10 / 11 连接与推荐设置",
                subtitle: "支持局域网毫秒级双向互控（推荐），也支持免装软件纯蓝牙直连",
                icon: "desktopcomputer"
            )

            VStack(spacing: 5) {
                settingPathRow(
                    label: "局域网配对",
                    value: "在 Windows 运行单文件 btScreen-WinAgent.exe，连接端口 \(viewModel.windowsLANPortDisplay) 并输入配对码「\(codeDisplay)」",
                    badge: "1–2ms 推荐",
                    badgeColor: BTScreenTheme.captureEmerald
                )

                settingPathRow(
                    label: "双向与互传",
                    value: "局域网绑定后自动读取 EDID 物理尺寸，支持 Mac ⇄ Win 双向滑屏、跨机剪贴板与边缘拖文件",
                    badge: "自动对齐",
                    badgeColor: BTScreenTheme.brandCyan
                )

                settingPathRow(
                    label: "免装蓝牙连",
                    value: "办公电脑不便运行程序时，在 Windows「设置 › 蓝牙和其他设备」配对「\(viewModel.hostBluetoothName)」即可直控",
                    badge: "免安装",
                    badgeColor: BTScreenTheme.brandSapphire
                )

                settingPathRow(
                    label: "切换 Win 模式",
                    value: "若走纯蓝牙直连，请在「设备连接」画板右下角点击 [Win] 并选择 14\" / 16\" / 24\" / 27\" 屏幕规格",
                    badge: "蓝牙必选",
                    badgeColor: BTScreenTheme.warningAmber
                )

                settingPathRow(
                    label: "指针精度提示",
                    value: "纯蓝牙模式下，建议在「控制面板 › 鼠标 › 指针选项」关闭「提高指针精确度」以消除边缘回滑漂移",
                    badge: "蓝牙可选",
                    badgeColor: BTScreenTheme.neutralSlate
                )
            }
        }
        .glassCard()
    }

    private var windowsShortcutsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionHeaderView(
                title: "控制 Windows 自动快捷键映射（保留 Mac 肌肉记忆）",
                icon: "keyboard"
            )

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)],
                spacing: 6
            ) {
                shortcutRow(keys: ["⌘", "C", "/", "V"], label: "自动映射为 Ctrl+C / V / X / A / Z / S / F")
                shortcutRow(keys: ["⌘", "Tab"], label: "自动映射为 Windows Alt+Tab 切窗")
                shortcutRow(keys: ["⌘", "⇧", "V"], label: "局域网同步 Mac 剪贴板并自动 Ctrl+V")
                shortcutRow(keys: ["⌘", "Q"], label: "自动映射为 Alt+F4 关闭当前窗口")
                shortcutRow(keys: ["⌘", "Space"], label: "唤起 Windows 搜索（Win+S）")
                shortcutRow(keys: ["⌘", "⇧", "3"], label: "调用 Windows 截屏工具（Win+Shift+S）")
                shortcutRow(keys: ["⇪"], label: "切换 Windows 输入法（默认 Win+Space）")
                shortcutRow(keys: ["⌘", "←", "/", "→"], label: "行首 Home / 行尾 End（⌥+左右按词跳转）")
            }
        }
        .glassCard()
    }

    // MARK: - Uniform Row Builders

    private func settingPathRow(label: String, value: String, badge: String, badgeColor: Color) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(label)
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 78, alignment: .leading)

            Text(value)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary.opacity(0.84))
                .lineLimit(1)
                .minimumScaleFactor(0.90)

            Spacer(minLength: 6)

            Text(badge)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(badgeColor)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(Capsule().fill(badgeColor.opacity(0.12)))
        }
        .padding(.horizontal, 11)
        .frame(height: 31)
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
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    } else {
                        KeycapView(key, compact: true)
                    }
                }
            }
            .frame(minWidth: 78, alignment: .leading)

            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.primary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background {
            RoundedRectangle(cornerRadius: BTScreenTheme.tileCornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.035))
        }
    }
}
