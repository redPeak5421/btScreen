# btScreen — macOS 跨屏键鼠 & 无感互传（iOS / iPadOS / Windows 10 & 11）

通过 **BLE HID-over-GATT (`0x1812`)** 与 **零 PKI 加密局域网通道（`Wire Protocol v1`）**，将 Mac 的键盘与触控板无缝扩展至多台 **iPhone / iPad** 及 **Windows 10 / 11** 电脑，提供真实物理尺寸比例多屏排列、边缘无感穿梭、Mac 肌肉记忆快捷键自动映射、双向剪贴板与文件直传及基于 GitHub Releases 的应用内自动升级：

- **iOS / iPadOS 零客户端安装**：iPhone / iPad 直接在「设置 › 蓝牙」连接本机即可使用，双模兼容有 / 无同一 Apple ID。
- **Windows 双轨接入（免装蓝牙 + 局域网毫秒级双向助手）**：
  - **纯蓝牙免安装模式**：办公电脑无需安装任何程序，系统蓝牙直接配对即用，支持锁屏界面输入密码与 Mac 快捷键自动转换。
  - **Windows 桌面版安装包（`btScreen-Setup-<ver>-windows-x64.exe`）**：标准 Inno Setup 6 安装向导（支持自定义安装路径、免 UAC 当前用户默认安装、系统托盘开机自启、升级自动平滑关闭旧进程与系统设置标准卸载）；内置 **Windows 原生 WinRT BLE HID (`0x1812`)** 直连控制 iPhone / iPad / Android 手机（按平台自动区分 iOS/macOS `Ctrl → ⌘` 与 Android/Windows 原生 `Ctrl` 快捷键，支持顶部控制胶囊 HUD、后台安全隐藏光标、边缘滑入/回滑返回、`Ctrl+Alt+Tab` 秒切与 `Esc × 3` 紧急退出），以及 **Win ↔ Win / Win ↔ Mac** 加密局域网通道（**X25519 + HKDF-SHA256 + HMAC-SHA256 + ChaCha20-Poly1305**），提供 **1–2ms / 120Hz** 零漂移互控、自动识别对端系统与蓝牙预制尺寸的多屏画板、可实时开关的局域网对等服务、本地配置持久化、应用内 GitHub Releases 更新器（支持 Release / Pre-release 通道 + SHA-256 校验）、双向剪贴板与 SHA-256 文件直传。
- **隐私安全**：零遥测上报、零按键与剪贴板内容落盘；局域网通信强制双向认证与流式 AEAD 加密；应用内升级直连 GitHub Releases 并强制校验统一 `SHA256SUMS.txt` 与 macOS 代码签名。

---

## 核心特性

1. **多设备跨平台键鼠路由**：同时并发运行 BLE HID 与局域网加密通道，支持 Mac + Windows + 多台 iPhone / iPad 同屏混排、单主控秒切（`⌃⌥⌘Tab`）、多机键盘同输与键鼠全同步。
2. **真实物理比例多屏画板 + 边缘无感穿梭**：按毫米级真实尺寸渲染 Mac、iPhone / iPad 及 Windows 显示器（14" / 16" / 24" / 27" 或 EDID 实测尺寸），鼠标推过绿线即刻滑入目标设备，回滑自动返回 Mac。
3. **Mac 肌肉记忆快捷键自适应映射**：
   - 控制 **iOS / iPadOS**：完整支持主屏、Spotlight、截屏、`⌘+Tab` 独立手机应用与媒体键。
   - 控制 **Windows**：自动将 `⌘+C/V/X/A/Z/S/F` 转为 `Ctrl+...`、`⌘+Tab` 转为 `Alt+Tab` 保持态、`⌘+Q` 转为 `Alt+F4`、`⌘+Space` 转为 `Win+S`、`⌘+⇧+3/4` 转为 `Win+Shift+S`、`⇪/🌐` 转为 `Win+Space`（可配 `Ctrl+Space` / `Shift`）。
4. **跨机剪贴板 & 边缘拖文件**：
   - **Windows 局域网助手**：双向原生剪贴板（文本 + PNG 截图）与文件分块直传（SHA-256 校验），控制 Windows 时按 `⌘+⇧+V` 自动推送剪贴板并触发 `Ctrl+V`。
   - **iOS / iPadOS**：利用 5 键 HID 鼠标侧键（按钮 4 / 5）静默唤醒快捷指令，经局域网流式 HTTP 通道阅后即焚拉取文件与剪贴板；办公网纯蓝牙直连 Windows 时亦可通过 `/setup` 网页一键下载。
5. **跨平台 CI 与标准安装包分发**：GitHub Actions 自动构建 macOS Universal（`.dmg` / `.pkg` / `.zip`）与 Windows x64 标准安装程序（`btScreen-Setup-<ver>-windows-x64.exe`），合并统一 `SHA256SUMS.txt` 并支持正式版与预览版（Pre-release）自动发布。

---

## 系统版本要求

- **macOS（宿主端）**：macOS 14.0 Sonoma 及以上（Apple Silicon `arm64` / Intel `x86_64` Universal）
- **iOS / iPadOS（被控端）**：全功能推荐 iOS 15.0+ / iPadOS 15.0+（基础蓝牙键鼠支持 iOS 13.4+）
- **Windows（双向 / 被控端）**：Windows 10 (1809+) / Windows 11（`x64`）

---

## 首次配对与设置路径

### iPhone / iPad（纯蓝牙零安装）
- **蓝牙连接**：`设置 › 蓝牙` › 点击本机电脑名称完成配对
- **开启鼠标光标（必开）**：
  - **iOS 26 / 27（新版）**：`设置 › 无障碍 › 触控 › 辅助触控 › 开启`
  - **iOS 15 – 18**：`设置 › 辅助功能 › 触控 › 辅助触控 › 开启`
- **关闭蓝色选中框（必关）**：
  - **iOS 26 / 27（新版）**：`设置 › 无障碍 › 键盘与打字 › 完全键盘控制 › 关闭`
  - **iOS 15 – 18**：`设置 › 辅助功能 › 键盘 › 完全键盘控制 › 关闭`

### Windows 10 / 11
- **标准安装包安装（推荐，支持 BLE 直控手机 + 局域网 Win ↔ Win / Win ↔ Mac 双向互控）**：
  1. 下载并运行 `btScreen-Setup-<ver>-windows-x64.exe`，可自由选择安装目录（默认安装到 `%LocalAppData%\Programs\btScreen`，无需管理员权限；也可选择为所有用户安装），可勾选创建桌面快捷方式与开机静默自启。
  2. **直连控制手机**：在界面点击「开启手机蓝牙连接」，手机打开「设置 › 蓝牙」连接本机电脑名称，开启辅助触控即可滑过绿线操控手机（支持 `Ctrl+A/C/V/X/Z` 自动转 `⌘`、`Ctrl+Alt+Tab` 一键切换、`Esc × 3` 紧急返回）。
  3. **局域网电脑互控**：软件自动启动局域网加密配对服务（端口 `58221`）并广播 `_btscreen._tcp`，输入对方 IP 与 6 位配对码即可完成首次绑定，后续免码自动重连。
- **纯蓝牙免安装模式（零客户端）**：
  1. 在 Windows「设置 › 蓝牙和其他设备」配对本机 Mac。
  2. 在 Mac 端画板右下角将该设备切换为 `[Win]` 并选择显示器规格（14" / 16" / 24" / 27"）。
  3. 可选：在 Windows「控制面板 › 鼠标 › 指针选项」取消勾选「提高指针精确度」以消除蓝牙影子光标回滑漂移。

---

## 仓库目录结构（对称多端布局）

```text
btScreen/
├── macos/                      # macOS Swift Package（macOS 14+）
│   ├── Package.swift
│   ├── Sources/
│   │   ├── BTScreenCore/       # HID 描述符、键码/Windows快捷键映射、触控板曲线、VirtualDisplayRouter
│   │   ├── BTScreenBluetooth/  # CoreBluetooth BLE HID-over-GATT 多中心外设广播与枚举保护
│   │   ├── BTScreenLAN/        # Network.framework + CryptoKit 零 PKI 加密局域网通道 (Wire v1)
│   │   ├── BTScreenInput/      # MacInputCaptureEngine 全局拦截盾牌 + MacInputInjector 反向注入器
│   │   ├── BTScreenTransfer/   # 局域网 HTTP 阅后即焚文件/剪贴板服务与 iOS 快捷指令配置
│   │   ├── BTScreenUpdate/     # GitHub Releases 自动更新器（SHA-256 + 代码签名校验）
│   │   ├── BTScreenDeviceStub/ # ⌘+Tab 独立设备应用代理进程
│   │   └── btScreenApp/        # SwiftUI + AppKit 主界面、真实比例多屏画板、菜单栏与 HUD
│   └── Tests/                  # Swift 单元测试 + protocol/test_vectors.json 跨端一致性测试
├── windows/                    # Windows 10/11 原生桌面 GUI 对等端（Slint Fluent + Win32 托盘，单文件 btScreen-WinAgent.exe）
│   ├── Cargo.toml
│   ├── ui/                     # Slint 主界面（统一 DWM 标题栏深浅色风格、自动匹配多屏画板、软件更新与行为设置）
│   └── src/                    # main (GUI) / device_profile / settings / updater / window_chrome / capture_hud / peer_server / ble_hid_peripheral / bluetooth_enum / protocol / crypto / scancode / display_edid / input_inject / input_capture / clipboard / drag_drop / discovery / session / tray
├── protocol/                   # 跨端唯一协议真相源
│   ├── wire_v1.md              # Wire Protocol v1 二进制帧与 X25519+ChaCha20-Poly1305 握手规范
│   └── test_vectors.json       # Swift 与 Rust 共同通过的确定性加密/帧/扫描码黄金测试向量
├── scripts/                    # macOS & Windows 构建、打包与发布脚本
├── .github/workflows/          # ci.yml（双端测试）、release-macos.yml（自动发布 macOS）、release-windows.yml（按需发布 Windows）
└── docs/                       # 架构设计与技术方案文档
```

---

## 构建、测试与发布命令

### macOS 宿主端
```bash
# 运行全部 Swift 单元测试与跨端协议向量测试
swift test --package-path macos

# 编译 Release 并组装本机 build/btScreen.app
./scripts/build_app.sh

# 安装至 /Applications/btScreen.app 并启动
./scripts/install_app.sh

# 打包 Universal 双架构分发包（build/dist/：.dmg / .pkg / .zip / SHA256SUMS.txt）
./scripts/package_release.sh
```

### Windows 桌面端与标准安装包（Inno Setup 6）
```powershell
# 运行全部 Rust 单元测试与跨端协议向量测试
cargo test --manifest-path windows/Cargo.toml

# 构建 Release 并编译 Inno Setup 6 安装包至 build/dist/btScreen-Setup-<ver>-windows-x64.exe 与 SHA-256
.\scripts\build_win_agent.ps1
```

### 分平台发布（GitHub Actions）
- **macOS 自动发布**（`.github/workflows/release-macos.yml`）：推送形如 `v1.4.0`（正式版）或 `v1.4.0-rc.2`（自动标记为 GitHub Pre-release 预览版）的版本标签，或手动 `workflow_dispatch`，自动编译并发布 macOS Universal（`.dmg` / `.pkg` / `.zip`），并自动保留/合并同版本已有的非 macOS `SHA256SUMS.txt` 校验行。
- **Windows 按需发布**（`.github/workflows/release-windows.yml`）：仅通过 GitHub Actions 手动 `workflow_dispatch` 按需触发，不随每次打 tag 重复打包；发布时可将 Windows x64 安装程序（`btScreen-Setup-<ver>-windows-x64.exe`）直接追加合并到同名 Release 及 `SHA256SUMS.txt`。

---

## 技术文档

- [Wire Protocol v1 协议规范](protocol/wire_v1.md)
- [Windows 无缝衔接架构方案与实施记录](docs/WINDOWS_INTEGRATION_PLAN.md)
