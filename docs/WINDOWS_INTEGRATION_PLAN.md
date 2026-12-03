# btScreen 无缝衔接 Windows 电脑技术方案与实施记录

> **状态**：已实现（Phase 1 纯蓝牙免安装直连 + Phase 2 局域网双向助手 `btScreen-WinAgent` 全链路落地）  
> **目标**：在不破坏现有 macOS ⇄ iOS 极简体验的前提下，将 `btScreen` 的真实比例多屏排列、边缘无感滑屏、肌肉记忆快捷键与局域网高速互传无缝扩展至 **Windows 10 / Windows 11** 电脑，支持 **Windows + Mac + iPhone / iPad 多设备同屏混排**。

---

## 一、总体路线：双轨并行的对称跨端架构

针对不同 Windows 使用环境（严管办公电脑禁止安装第三方程序 vs. 个人 / 开发电脑追求极致双向无缝），项目采用**双轨并发架构**与对称多端仓库布局（`macos/` + `windows/` + `protocol/`）：

```mermaid
flowchart LR
    subgraph Mac["macOS 主机 (macos/)"]
        Capture["MacInputCaptureEngine\n静默边缘拦截 & ⌘Tab 动态穿透"]
        Injector["MacInputInjector\nCGEvent 反向键鼠注入"]
        Router["VirtualDisplayRouter\n1:1 真实物理毫米比例 & 真实回边对齐"]
        Encoder["HIDReportEncoder\niOS / Windows 快捷键自适应映射"]
        Transfer["LocalTransferServer\nHTTP 阅后即焚互传页"]
    end

    subgraph Phase1["轨道一：纯蓝牙免安装模式 (零客户端)"]
        BLE["BLEHIDPeripheralTransport\nBLE HID-over-GATT (0x1812) 加密绑定"]
    end

    subgraph Phase2["轨道二：局域网轻量助手模式 (Wire Protocol v1)"]
        LAN["BTScreenLAN (Network + CryptoKit)\nX25519 + HKDF + ChaCha20-Poly1305\nBonjour _btscreen._tcp · 1–2ms"]
        WinAgent["btScreen-WinAgent.exe (windows/)\n纯 Rust 单文件托盘助手"]
    end

    Capture --> Router --> Encoder
    Encoder --> BLE --> WinPC1["Windows 10/11\n(免装任何软件 / 支持锁屏输密码)"]
    Encoder --> LAN <--> WinAgent <--> WinPC2["Windows 10/11\n(双向互控 / EDID 自动对齐 / 原生剪贴板与拖文件)"]
    LAN --> Injector
    Transfer <--> WinPC1
```

### 两种模式核心能力对比

| 能力维度 | 轨道一：纯蓝牙免安装模式（BLE 直连） | 轨道二：局域网轻量助手模式（`btScreen-WinAgent`） |
| :--- | :--- | :--- |
| **Windows 端安装要求** | **零安装**（系统蓝牙直接配对，办公锁权限电脑可用） | 运行单文件 Rust 托盘程序 `btScreen-WinAgent.exe`（免管理员安装） |
| **锁屏 / 登录界面可用性** | **支持**（开机 PIN / 密码界面即可直接输入） | 用户登录后自动接管 |
| **控制方向** | **单向**：Mac 键鼠 → 控制 Windows + iPhone | **双向**：Mac ⇄ Windows 互控（含 `MacInputInjector` 反向注入） |
| **延迟与刷新率** | 7.5–15 ms（受蓝牙连接间隔限制） | **1–2 ms（绕过 BLE 节流，支持 `Int16` 高精度鼠标与 120Hz/144Hz 高刷）** |
| **光标边缘对齐精度** | `TrackpadProcessor.scaledMoveDelta` 校准后的影子光标（建议关闭 Windows「提高指针精确度」） | **100% 像素级真实坐标对齐**（EDID 物理尺寸上报 + `EnterEdge` / `ReturnEdge` 实时对齐） |
| **跨机复制粘贴与传文件** | 浏览器打开 `/setup` 网页一键下载 / 复制（绝不向 Windows 发送 iOS 鼠标侧键 4/5） | **原生全自动**：Mac `⌘⇧V` 经 LAN 推送图文 + `Ctrl+V`，Windows → Mac 剪贴板回传，拖拽直传文件 |

---

## 二、仓库与模块映射（对称布局）

| 目录 / 模块 | 职责与实现要点 |
| :--- | :--- |
| `protocol/wire_v1.md` & `protocol/test_vectors.json` | 跨端协议唯一真相源，包含二进制帧规范、X25519 + HKDF-SHA256 + HMAC-SHA256 + ChaCha20-Poly1305 确定性测试向量与 USB HID ↔ Windows Scancode 映射向量，由 `swift test` 与 `cargo test` 双向验证。 |
| `macos/Sources/BTScreenCore` | `TargetOperatingSystem`、`TransportKind`、`RemoteDisplayDescriptor`、`DeviceFormFactorPreset`（含 14"/16"/24"/27" Windows 预设）、`DeviceScreenPlacement`（含 EDID 自定义宽高毫米与逻辑分辨率）、`HIDReportEncoder` 双系统快捷键引擎、`TrackpadProcessor.scaledMoveDelta` 与 `VirtualDisplayRouter` 边缘比例/回边计算。 |
| `macos/Sources/BTScreenBluetooth` | `BLEHIDPeripheralTransport` 加密 HID 服务与 Windows `HidBthLE.sys` 首次配对 4 秒枚举保护窗口（防止过早拆毁重建 `0x1812` 服务导致驱动报错）。 |
| `macos/Sources/BTScreenLAN` | `LANWindowsTransport`（实现 `HIDTransport`）：Bonjour `_btscreen._tcp`（默认端口 `58221`）、6 位一次性配对码 + 5 次失败限速轮换、三握手互认（`ClientHello` / `ServerHello` / `ClientAuth`）派生 32 字节 LTK 持久化、双向 ChaCha20-Poly1305 加密流、高频键鼠 / 边缘穿梭 / 剪贴板与分块文件传输。 |
| `macos/Sources/BTScreenInput` | `MacInputCaptureEngine`（针对 Windows 目标自动临时关闭 macOS `⌘+Tab` 穿透，并在返回 Mac 或切回 iOS 时恢复；同时透传注入事件防回环）+ `MacInputInjector`（`CGEvent` 6KRO 键盘差分、多显示器光标钳位、拖拽/多击/滚轮与 `releaseAll`）。 |
| `macos/Sources/btScreenApp` | `AppViewModel` 并发管理 `bleTransport` + `lanTransport` 统一设备列表、`HIDPipelineWorker` 局域网免节流直发与 Windows 宏、`DisplayCanvasView` 渲染 Windows 显示器/笔记本轮廓与 `[iOS / Win]` + `[14"/16"/24"/27"]` 快捷切换、`ConnectionView` 集成 Windows 配对码卡片、`IOSGuideView` 增加 `Windows 10 / 11` 指南分栏。 |
| `windows/src/*` | 纯 Rust 单文件 Windows 助手：`protocol.rs`、`crypto.rs`（`curve25519-dalek` + `ring`）、`scancode.rs`、`display_edid.rs`、`input_inject.rs`、`input_capture.rs`、`clipboard.rs`、`drag_drop.rs`、`discovery.rs`、`session.rs`、`tray.rs`。 |

---

## 三、轨道一实现细节：纯蓝牙免安装模式

### 1.1 设备系统档案与真实物理屏幕预设
- `DeviceScreenPlacement` 新增向后兼容字段 `targetOS`（默认 `.ios`）以及可选 EDID 实测字段 `customWidthMM` / `customHeightMM` / `customLogicalWidth` / `customLogicalHeight`。
- `DeviceFormFactorPreset` 扩展 Windows 规格：
  - `.windowsLaptop14`：`302.0 × 189.0 mm`（`1920 × 1200`）
  - `.windowsLaptop16`：`345.0 × 215.0 mm`（`1920 × 1200`）
  - `.windowsMonitor24`：`531.0 × 299.0 mm`（`1920 × 1080`）
  - `.windowsMonitor27`：`597.0 × 336.0 mm`（`2560 × 1440`）
- `DisplayCanvasView` 自动为大于 Mac 屏幕的 Windows 外接显示器使用单调非负滑移区间（`alignedAxisOrigin` / `computeRatioAlongEdge`），避免拖拽方向反转，并提供 `[iOS / Win]` 与 `[14" / 16" / 24" / 27"]` 快捷胶囊。

### 1.2 Mac 肌肉记忆 → Windows 快捷键无感映射
当目标设备 `targetOS == .windows` 且开启快捷键转换时，`HIDReportEncoder` 与 `HIDPipelineWorker` 协同执行状态化映射：

| 用户在 Mac 键盘按下的组合键 | 发送给 Windows 的实际 HID 报文 | 用途说明 |
| :--- | :--- | :--- |
| `⌘ + C / V / X / A / Z / S / F` | `Ctrl + C / V / X / A / Z / S / F` | 复制、粘贴、剪切、全选、撤销、保存、查找 |
| `⌘ + W / T / N / R / L / P` | `Ctrl + W / T / N / R / L / P` | 浏览器与编辑器标签页管理、地址栏、打印 |
| `⌘ + ⇧ + Z` | `Ctrl + Y` | 重做（Redo） |
| `⌘ + Tab`（按住 `⌘` 连续点按 `Tab`） | 按住 `Left Alt` + 点按 `Tab`，松开 `⌘` 时释放 `Alt` | **Windows 原生 `Alt+Tab` 窗口切换器闭环** |
| `⌘ + Q` | `Alt + F4` | 关闭当前 Windows 窗口 |
| `⌘ + Space` / `⌥ + Space` | `Win + S` | 打开 Windows 系统搜索 |
| `⌘ + ⇧ + 3` / `⌘ + ⇧ + 4` | `Win + Shift + S` | 调用 Windows 原生截图工具 |
| `CapsLock` / `🌐 Fn` / `⌃ + Space` | `Win + Space`（可配置 `Ctrl+Space` / `Shift`） | 切换 Windows 中英文输入法 |
| `⌘ + ← / →` | `Home` / `End` | 光标跳至行首 / 行尾 |
| `⌥ + ← / →` | `Ctrl + ← / →` | 按单词左右跳转光标 |
| `⌘ + ⇧ + V` | LAN 推送剪贴板（文本 / PNG）+ `Ctrl + V` | 跨机原生剪贴板同步并粘贴 |

---

## 四、轨道二实现细节：零 PKI 加密局域网通道（Wire Protocol v1）

为了彻底消除跨平台 TLS 证书管理与平台差异，Wire Protocol v1（详见 [protocol/wire_v1.md](../protocol/wire_v1.md)）采用 **Noise 风格三握手零 PKI 加密协议**，在 macOS 端 100% 使用系统 `CryptoKit`，在 Windows 端 100% 使用纯 Rust `curve25519-dalek` + `ring`：

1. **长度前缀记录帧**：`[4B BE u32 Length][Record Body]`（上限 `16 MiB`，超限立即断开）。
2. **三握手双向认证（`ClientHello 0x01` → `ServerHello 0x02` → `ClientAuth 0x03`）**：
   - 首次配对（`mode = 0x00`）：6 位数字配对码经 `HKDF-SHA256` 派生 `pair_secret`，与临时 X25519 ECDH 共享密钥混合，通过双向 `HMAC-SHA256` 认证并生成 32 字节长期密钥 `ltk` 持久保存；连续失败 5 次自动触发限速并轮换配对码。
   - 后续重连（`mode = 0x01`）：直接使用已保存的 `ltk` 零交互秒连。
3. **定向 ChaCha20-Poly1305 加密传输**：`c2s_key` / `s2c_key` 独立双向 64 位递增序列号作为 Nonce 与 AAD，防重放与篡改。
4. **帧类型覆盖**：
   - 控制与拓扑（`0x10..0x15`）：`DeviceInfo`（含 EDID 物理尺寸列表）、`HeartbeatPing/Pong`、`EnterEdge`、`ReturnEdge`、`ReleaseAll`
   - 高频数据面（`0x20..0x23`）：`KeyboardReport`、`PointerReport`、`PointerHighRes (Int16)`、`ConsumerReport`
   - 剪贴板与文件直传（`0x30..0x36`）：`ClipboardTicket` / `PullRequest` / `Chunk` / `Ack` 与 `FileOffer` / `FileChunk` / `FileAck`（带 SHA-256 校验）

---

## 五、实施里程碑验收清单

### Milestone 1：蓝牙免安装直连 Windows
- [x] **Step 1.1**：在 `BTScreenCore` 扩展 `TargetOperatingSystem`、`DeviceFormFactorPreset`（14"/16"/24"/27"）与 `DeviceScreenPlacement` 向后兼容解码。
- [x] **Step 1.2**：在 `HIDReportEncoder` 实现 Windows 快捷键映射模式与 `HIDPipelineWorker` Windows 快捷宏（`Win+S`、`Win+Shift+S`、`Win+Space`/`Ctrl+Space`/`Shift`）。
- [x] **Step 1.3**：在 `BLEHIDPeripheralTransport` 落地 Windows `HidBthLE.sys` 首次配对枚举保护期，并用 `TrackpadProcessor.scaledMoveDelta` 消除 BLE 影子光标漂移。
- [x] **Step 1.4**：在 `DisplayCanvasView`、`ConnectionView` 与 `IOSGuideView` 上线 `[iOS / Win]` 切换、显示器轮廓、Windows 配对卡片与 `Windows 10 / 11` 指南分栏。

### Milestone 2：局域网双向无缝助手 `btScreen-WinAgent` 与跨端自动化
- [x] **Step 2.1**：落地 `protocol/wire_v1.md` + `protocol/test_vectors.json` 及 `macos/Sources/BTScreenLAN`（零 PKI X25519 + ChaCha20-Poly1305 + Bonjour `_btscreen._tcp`）。
- [x] **Step 2.2**：完成 `windows/` 纯 Rust 单文件托盘助手（EDID 尺寸读取、`SendInput` 注入、低级钩子边缘回传、双向剪贴板与文件直传）与 `MacInputInjector` 反向键鼠注入。
- [x] **Step 2.3**：完成 `scripts/build_app.sh`（适配 `macos/` 目录 + 本地网络/Bonjour 权限声明）、`scripts/build_win_agent.ps1`、`.github/workflows/ci.yml`（macOS + Windows 双端测试）与 `.github/workflows/release.yml`（双端矩阵打包并合并统一 `SHA256SUMS.txt`）。
