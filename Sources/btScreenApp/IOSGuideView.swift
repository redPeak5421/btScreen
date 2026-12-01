import SwiftUI
import BTScreenCore

public struct IOSGuideView: View {
    @ObservedObject public var viewModel: AppViewModel
    public var onJumpToConnection: () -> Void

    public init(viewModel: AppViewModel, onJumpToConnection: @escaping () -> Void = {}) {
        self.viewModel = viewModel
        self.onJumpToConnection = onJumpToConnection
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: BTScreenTheme.sectionSpacing) {
                PageHeaderView(title: "iOS 设置") {
                    Button("返回连接", action: onJumpToConnection)
                        .buttonStyle(TactilePillButtonStyle(variant: .secondary, compact: true))
                }

                pairingCard
                virtualMouseCard
                shortcutsCard
            }
            .padding(BTScreenTheme.pagePadding)
        }
    }

    // MARK: - 1. Pairing

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: "1. 蓝牙配对", icon: "antenna.radiowaves.left.and.right")

            settingPathRow(
                label: "配对路径",
                value: "iPhone 设置 › 蓝牙 › 点击「\(viewModel.hostBluetoothName)」",
                badge: "BLE HID",
                badgeColor: BTScreenTheme.brandSapphire
            )

            settingPathRow(
                label: "多机连接",
                value: "第 2 台手机直接点同名蓝牙即可同时在线，支持 \(viewModel.settings.switchDeviceHotkey.displayString) 秒切或键盘同输",
                badge: "多设备",
                badgeColor: BTScreenTheme.captureEmerald
            )

            settingPathRow(
                label: "重连异常",
                value: "更新后如回主屏/媒体键不生效：蓝牙中「忽略此设备」重配一次",
                badge: "清缓存",
                badgeColor: BTScreenTheme.neutralSlate
            )
        }
        .glassCard()
    }

    // MARK: - 2. Virtual Mouse & Remove Focus Box

    private var virtualMouseCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: "2. 虚拟鼠标与快捷输入", icon: "cursorarrow.click.badge.clock")

            settingPathRow(
                label: "开启虚拟鼠标",
                value: "设置 › 辅助功能 › 触控 › 辅助触控（AssistiveTouch）",
                badge: "必开",
                badgeColor: BTScreenTheme.captureEmerald
            )

            settingPathRow(
                label: "去掉图标框线",
                value: "设置 › 辅助功能 › 键盘 › 完全键盘控制（以及切换控制）",
                badge: "必关",
                badgeColor: BTScreenTheme.warningAmber
            )

            settingPathRow(
                label: "减弱边缘吸附",
                value: "辅助功能 › 指针控制 › 指针动画（关）；无此项则开「动态效果 › 减弱动态效果」",
                badge: "可选",
                badgeColor: BTScreenTheme.neutralSlate
            )

            settingPathRow(
                label: "隐藏悬浮白点",
                value: "辅助触控 › 关闭「始终显示菜单」· 闲置不透明度调至 15%",
                badge: "推荐",
                badgeColor: BTScreenTheme.brandCyan
            )

            settingPathRow(
                label: "聊天回车发送",
                value: "即时通讯应用 › 设置 › 通用 › 开启回车键发送消息",
                badge: "推荐",
                badgeColor: BTScreenTheme.captureEmerald
            )
        }
        .glassCard()
    }

    // MARK: - 3. Shortcuts Cheat Sheet

    private var shortcutsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeaderView(title: "3. macOS 快捷键映射", icon: "keyboard")

            LazyVGrid(
                columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                spacing: 8
            ) {
                shortcutRow(keys: ["⌘", "Space"], label: "搜索 / 快速切 App（或 ⌥Space）")
                shortcutRow(keys: ["⌘", "H"], label: "返回主屏（或 ⌘Q）")
                shortcutRow(keys: ["⇪"], label: "切换中英（或 🌐 / ⌃Space）")
                shortcutRow(keys: ["⌘", "C", "/", "V"], label: "复制 / 粘贴 / ⌘A / ⌘Z")
                shortcutRow(keys: ["F7–F12"], label: "媒体播放 / iPhone 音量")
                shortcutRow(keys: ["⌘", "Tab"], label: "自由进出手机或切回 Mac 应用")
                shortcutRow(keys: ["⌘", "⇧", "V"], label: "同步 Mac 剪贴板图片/文字并粘贴")
                shortcutRow(keys: ["⌘", "⇧", "3"], label: "iPhone 截屏（支持 ⌘⇧4 / ⌥⇧3）")
                shortcutRow(keys: ["⇧", "Return"], label: "聊天换行（Return 发送）")
            }
        }
        .glassCard()
    }

    // MARK: - Uniform Row Builders

    private func settingPathRow(label: String, value: String, badge: String, badgeColor: Color) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.system(size: 12.5, weight: .semibold))
                .frame(width: 84, alignment: .leading)

            Text(value)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 6)

            Text(badge)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(badgeColor)
                .frame(width: 48, height: 22)
                .background(Capsule().fill(badgeColor.opacity(0.12)))
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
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
