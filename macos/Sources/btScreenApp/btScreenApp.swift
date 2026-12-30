import AppKit
import SwiftUI

// MARK: - AppKit Delegate for Clean Lifecycle & Dock Reopen

@MainActor
public final class BTScreenAppDelegate: NSObject, NSApplicationDelegate {
    public weak var viewModel: AppViewModel?
    public var openDashboardWindow: (() -> Void)?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
        viewModel?.bootstrap()
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // Never auto-open the main dashboard window while capturing input for iPhone.
        if viewModel?.isCapturing == true {
            return false
        }
        if !flag {
            openDashboardWindow?()
        }
        NSApplication.shared.activate(ignoringOtherApps: true)
        return true
    }

    public func applicationWillTerminate(_ notification: Notification) {
        viewModel?.shutdown()
    }
}

// MARK: - Main SwiftUI Application Entry Point

@main
public struct BTScreenApp: App {
    @NSApplicationDelegateAdaptor(BTScreenAppDelegate.self) private var appDelegate
    @StateObject private var viewModel: AppViewModel

    public init() {
        let sharedViewModel = AppViewModel()
        _viewModel = StateObject(wrappedValue: sharedViewModel)
        appDelegate.viewModel = sharedViewModel
    }

    public var body: some Scene {
        Window("btScreen", id: "dashboard") {
            DashboardSceneContainer(viewModel: viewModel, appDelegate: appDelegate)
        }
        .defaultSize(width: 880, height: 600)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    appDelegate.openDashboardWindow?()
                    viewModel.navigateToSoftwareUpdateAndCheck()
                }
                .keyboardShortcut("u", modifiers: [.command])
            }
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .undoRedo) {
                Button("撤销") {
                    NSApp.sendAction(Selector(("undo:")), to: nil, from: nil)
                }
                .keyboardShortcut("z", modifiers: [.command])

                Button("重做") {
                    NSApp.sendAction(Selector(("redo:")), to: nil, from: nil)
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .pasteboard) {
                Button("剪切") {
                    NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("x", modifiers: [.command])

                Button("拷贝") {
                    NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("c", modifiers: [.command])

                Button("粘贴") {
                    NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("v", modifiers: [.command])

                Button("全选") {
                    NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil)
                }
                .keyboardShortcut("a", modifiers: [.command])
            }
            CommandMenu("控制") {
                Button(viewModel.isCapturing ? "停止接管返回 Mac" : "开始接管控制 iPhone") {
                    viewModel.toggleCapture()
                }
                .disabled(!viewModel.canStartCapture)

                Button("切换下一台主控设备") {
                    viewModel.cyclePrimaryDevice()
                }
                .disabled(viewModel.deviceListEntries.count < 2)

                Button(
                    viewModel.settings.multiDeviceRoutingMode == .singlePrimary
                        ? "开启多设备键盘同输"
                        : "恢复单设备主控模式"
                ) {
                    viewModel.setMultiDeviceRoutingMode(
                        viewModel.settings.multiDeviceRoutingMode == .singlePrimary
                            ? .keyboardBroadcast
                            : .singlePrimary
                    )
                }

                Divider()

                Button("返回 iPhone 主屏 (Home)") {
                    viewModel.sendIOSQuickAction(.home)
                }
                .disabled(!viewModel.canStartCapture)

                Button("唤起 / 收起 iPhone 软键盘") {
                    viewModel.sendIOSQuickAction(.toggleSoftKeyboard)
                }
                .disabled(!viewModel.canStartCapture)

                Button("强制释放全部按键") {
                    viewModel.sendIOSQuickAction(.releaseAll)
                }
            }
        }

        MenuBarExtra {
            MenuBarPopoverView(viewModel: viewModel)
        } label: {
            menuBarIconLabel
        }
        .menuBarExtraStyle(.window)
    }

    @ViewBuilder
    private var menuBarIconLabel: some View {
        if viewModel.isCapturing {
            Label("btScreen 正在控制", systemImage: "keyboard.fill")
        } else if viewModel.connectionState.isConnected {
            Label("btScreen 已连接", systemImage: "keyboard.badge.ellipsis")
        } else {
            Label("btScreen", systemImage: "keyboard")
        }
    }
}

// MARK: - Dashboard Scene Wiring Wrapper

private struct DashboardSceneContainer: View {
    @ObservedObject var viewModel: AppViewModel
    let appDelegate: BTScreenAppDelegate
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        MainDashboardView(viewModel: viewModel)
            .onAppear {
                appDelegate.viewModel = viewModel
                appDelegate.openDashboardWindow = {
                    openWindow(id: "dashboard")
                }
            }
    }
}
