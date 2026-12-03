# btScreen — macOS 蓝牙跨屏键鼠 & 无感文件互传

通过标准蓝牙 **BLE HID-over-GATT (`0x1812`)** 将 Mac 的键盘与触控板模拟为原生蓝牙组合外设，直连多台 iPhone / iPad，并提供模拟多屏边缘穿梭、`⌘+Tab` 独立手机应用切换、局域网阅后即焚文件/剪贴板投送与基于 GitHub Releases 的应用内自动升级：

- **零手机客户端安装**：iPhone / iPad 直接在「设置 → 蓝牙」连接本机即可使用。
- **双模兼容 Apple ID**：无论是否登录同一 Apple ID / iCloud 均可运行。
- **隐私安全**：零遥测上报、零按键与剪贴板内容落盘；局域网临时互传强制随机配对密钥鉴权、阅后即焚；应用内升级直连 GitHub Releases 并强制校验 SHA-256 与 macOS 代码签名。

---

## 核心特性

1. **多设备蓝牙键鼠与同输路由**：支持同时连接多台 iPhone / iPad，支持单主控秒切（`⌃⌥⌘Tab`）、多机键盘同输、键鼠全同步三种模式。
2. **多屏排列画板 + 边缘无感穿梭**：在画板中自由将手机停靠于 Mac 屏幕左 / 右 / 上 / 下边缘（或手机串联），鼠标推过屏幕边缘即刻滑入手机，回滑自动返回 Mac。
3. **`⌘+Tab` 独立手机应用**：每台在线手机自动生成独立命名的 macOS 应用图标，支持通过 `⌘+Tab` 在 Mac 应用与多台手机间闭环切换。
4. **无感传文件 & 跨机粘贴（`⌘+⇧+V`）**：利用 5 键 HID 鼠标侧键（按钮 4 / 5）静默唤醒 iOS 快捷指令，经局域网流式通道高速拉取文件、文件夹或剪贴板图文。
5. **软件内部在线升级（GitHub Releases）**：支持启动自动检查或菜单栏 `⌘+U` 手动检查 GitHub 仓库最新 Release，下载后自动校验 `SHA256SUMS.txt` 与应用代码签名，原子替换并自动重启生效。

---

## 系统版本要求

- **macOS（宿主端）**：macOS 14.0 Sonoma 及以上（Apple Silicon `arm64` / Intel `x86_64` 通用）
- **iOS / iPadOS（被控端）**：全功能推荐 iOS 15.0+ / iPadOS 15.0+（基础蓝牙键鼠支持 iOS 13.4+）

---

## 手机端首次设置路径

- **蓝牙连接**：`设置 › 蓝牙` › 点击电脑名称完成配对
- **开启鼠标光标（必开）**：
  - **iOS 26 / 27（新版）**：`设置 › 无障碍 › 触控 › 辅助触控 › 开启`
  - **iOS 15 – 18**：`设置 › 辅助功能 › 触控 › 辅助触控 › 开启`
- **关闭蓝色选中框（必关）**：
  - **iOS 26 / 27（新版）**：`设置 › 无障碍 › 键盘与打字 › 完全键盘控制 › 关闭`
  - **iOS 15 – 18**：`设置 › 辅助功能 › 键盘 › 完全键盘控制 › 关闭`

---

## 构建、安装与版本发布管理

```bash
# 1. 编译 Release 并组装本机 build/btScreen.app
./scripts/build_app.sh

# 2. 安装至 /Applications/btScreen.app 并启动
./scripts/install_app.sh

# 3. 打包 Universal 双架构分发安装包（输出至 build/dist/：.dmg / .pkg / .zip / SHA256SUMS.txt）
./scripts/package_release.sh

# 4. 打包并一键发布新版本至 GitHub Releases（供软件内部升级自动拉取）
./scripts/publish_release.sh 1.3.3

# 5. 运行全量单元测试
swift test
```

---

## 模块架构

- `Sources/BTScreenCore`：5 键鼠标 + 6KRO 键盘 + Consumer 复合 HID 描述符、键码与系统快捷键映射、触控板加速度曲线、`VirtualDisplayRouter` 多屏影子光标路由与边缘校准引擎。
- `Sources/BTScreenBluetooth`：`CoreBluetooth` BLE HID-over-GATT 多中心外设广播、每设备独立 FIFO 发送队列与 GATT Service Changed 动态刷新。
- `Sources/BTScreenInput`：独立高优线程 `CGEventTap` 键鼠接管、全屏无感光标盾牌、边缘进入/跳回光标锚定、`⌘+Tab` 穿透放行与系统权限检测。
- `Sources/BTScreenTransfer`：`Network.framework` 局域网分块流式 HTTP 传输服务（`pairKey` 鉴权）与 Apple ID / 免 Apple ID 双模快捷指令配对引擎。
- `Sources/BTScreenUpdate`：GitHub Releases 语义化版本检测、分块下载进度、`SHA256SUMS.txt` / GitHub `digest` 完整性校验、代码签名校验与原子回滚替换重启器。
- `Sources/BTScreenDeviceStub`：轻量级 `⌘+Tab` 单设备独立应用代理进程。
- `Sources/btScreenApp`：原生 SwiftUI + AppKit 主控界面、可视化多屏画板、版本更新管理页、屏幕边缘拖拽投送浮层、菜单栏弹窗与顶部状态胶囊 HUD。

---

## 路线图（Roadmap）

- [Windows 电脑无缝衔接技术方案与路线图](docs/WINDOWS_INTEGRATION_PLAN.md)：涵盖**阶段一（纯蓝牙免安装直连 Windows）**与**阶段二（局域网双向通用控制助手 `btScreen-WinAgent`）**的完整架构与实施计划。
