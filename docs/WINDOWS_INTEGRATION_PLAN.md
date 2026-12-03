# btScreen 无缝衔接 Windows 电脑技术方案与路线图

> **状态**：规划方案（Ready for Implementation）  
> **目标**：在不破坏现有 macOS ⇄ iOS 极简体验的前提下，将 `btScreen` 的真实比例多屏排列、边缘无感滑屏、肌肉记忆快捷键与局域网高速互传无缝扩展至 **Windows 10 / Windows 11** 电脑，支持 **Windows + Mac + iPhone / iPad 多设备同屏混排**。

---

## 一、总体路线：双轨渐进式架构

针对不同 Windows 使用环境（严管办公电脑禁止安装第三方程序 vs. 个人/开发电脑追求极致双向无缝），采用**双轨并行、分阶段演进**方案：

```mermaid
flowchart LR
    subgraph Mac["macOS 主机 (btScreen)"]
        Capture["MacInputCaptureEngine\n静默边缘拦截 & 光标隐藏"]
        Router["VirtualDisplayRouter\n1:1 真实物理毫米比例排列"]
        Encoder["HIDReportEncoder\niOS / Windows 快捷键自适应映射"]
        Transfer["LocalTransferServer\n局域网加密流式互传"]
    end

    subgraph Phase1["阶段一：纯蓝牙免安装模式 (零客户端)"]
        BLE["BLE HID-over-GATT (0x1812)\n加密绑定直连 HidBthLE.sys"]
    end

    subgraph Phase2["阶段二：局域网轻量助手模式 (双向通用控制)"]
        LAN["BTScreenLAN (TLS + mDNS)\n1~2ms 120Hz 零漂移通道"]
        WinAgent["btScreen-WinAgent.exe\n单文件托盘助手 (~3MB)"]
    end

    Capture --> Router --> Encoder
    Encoder --> BLE --> WinPC1["Windows 10/11\n(免装任何软件 / 支持锁屏输密码)"]
    Encoder --> LAN <--> WinAgent <--> WinPC2["Windows 10/11\n(双向互控 / 原生复制粘贴 & 拖文件)"]
    Transfer <--> WinAgent
```

### 两种模式核心能力对比

| 能力维度 | 阶段一：纯蓝牙免安装模式（BLE 直连） | 阶段二：局域网轻量助手模式（LAN Agent） |
| :--- | :--- | :--- |
| **Windows 端安装要求** | **零安装**（系统蓝牙直接配对，办公锁权限电脑可用） | 运行单文件托盘程序 `btScreen-WinAgent.exe`（免管理员安装） |
| **锁屏 / 登录界面可用性** | **支持**（开机 PIN / 密码界面即可直接输入） | 用户登录后自动接管（注册系统服务后可支持锁屏） |
| **控制方向** | **单向**：Mac 键鼠 → 控制 Windows + iPhone | **双向**：Mac ⇄ Windows 互控，且支持 Windows 键鼠经 Mac 滑入 iPhone |
| **延迟与刷新率** | 7.5–15 ms（受蓝牙连接间隔限制） | **1–2 ms（原生支持 120Hz / 144Hz 高刷显示器）** |
| **光标边缘对齐精度** | 影子光标推算（建议关闭 Windows「提高指针精确度」消除漂移） | **100% 像素级真实坐标对齐**（自动读取 EDID 物理尺寸与真实光标位置） |
| **跨机复制粘贴与传文件** | 浏览器打开局域网互传页一键下载/复制 | **原生全自动**：Mac `⌘C` → Windows `⌘V` 直接粘贴图文/文件，边缘拖拽直传 |

---

## 二、现有模块复用评估

当前代码库约 **75%–80%** 的基础设施可直接复用，无需重构主干：

| 现有模块 / 文件 | 复用度 | Windows 衔接中的职责与改动范围 |
| :--- | :---: | :--- |
| `Sources/BTScreenCore/VirtualDisplayRouter.swift` | **95%** | 已支持任意物理毫米尺寸 1:1 比例映射与四边阻尼穿梭；仅需新增真实对端坐标回调接口（供阶段二消除漂移）。 |
| `Sources/btScreenApp/DisplayCanvasView.swift` | **90%** | 已支持真实比例画布与 Mac 实时光标点；新增 Windows 笔记本/显示器图标与预设切换即可。 |
| `Sources/BTScreenInput/MacInputCaptureEngine.swift` | **100%** | 单窗口静默聚焦、不弹主界面、彻底隐藏电脑光标等能力对 Windows 目标完全通用。 |
| `Sources/BTScreenCore/HIDReportEncoder.swift` | **75%** | 需按目标设备的系统类型（`iOS` vs `Windows`）分流快捷键映射逻辑。 |
| `Sources/BTScreenBluetooth/BLEHIDPeripheralTransport.swift` | **90%** | 已具备全部 HID 特征的 `.readEncryptionRequired` 加密属性与 Boot/Report 双模支持；仅需优化首次配对枚举等待窗口。 |
| `Sources/BTScreenTransfer/LocalTransferServer.swift` | **85%** | 现成提供 `pairKey` 鉴权流式文件下载；阶段二可扩展双向 `POST /push` 接口供 Windows 反向传回 Mac。 |

---

## 三、阶段一详细设计：纯蓝牙免安装模式（仅改 Mac 端）

> **目标**：不写任何 Windows 客户端代码，仅升级 Mac 端 `btScreen`，即可让任意 Windows 10/11 电脑在「设置 › 蓝牙和其他设备」中直接连接 Mac，享受边缘滑屏控制与 Mac 习惯快捷键。

### 1.1 设备系统档案与真实物理屏幕预设（`Contracts.swift`）

1. 在 `DeviceScreenPlacement`（或 `SavedDeviceRecord`）中新增向后兼容字段 `targetOS: TargetOperatingSystem`（默认 `.ios`，可选 `.windows`）。
2. 扩展 `DeviceFormFactorPreset`，补充常见 PC 屏幕真实物理尺寸（毫米）与逻辑分辨率：
   - `.iphone`：`65.5 × 142.2 mm`（`393 × 852`）
   - `.ipad`：`166.0 × 240.0 mm`（`820 × 1180`）
   - `.windowsLaptop14`（14" 16:10/16:9 笔记本）：`302.0 × 189.0 mm`（`1920 × 1200`）
   - `.windowsLaptop16`（15.6"/16" 笔记本）：`345.0 × 215.0 mm`（`1920 × 1200`）
   - `.windowsMonitor24`（24" 桌面显示器）：`531.0 × 299.0 mm`（`1920 × 1080`）
   - `.windowsMonitor27`（27" 桌面显示器）：`597.0 × 336.0 mm`（`2560 × 1440`）
3. 在 `DisplayCanvasView` 右下角快捷控制胶囊中，当设备设为 Windows 时，将 `[iPhone / iPad]` 切换器自动切换为 `[14" / 16" / 24" / 27"]` 显示器规格选择，并渲染显示器/笔记本外观轮廓。

### 1.2 Mac 肌肉记忆 → Windows 快捷键无感映射（`HIDReportEncoder.swift`）

在 Windows 上，HID `leftGUI`（Mac 的 `⌘`）对应 **`Win` 键**。若原样透传 `⌘+C / ⌘+V`，会误触 `Win+C`（Copilot）与 `Win+V`（剪贴板面板）。当目标设备 `targetOS == .windows` 且开启快捷键转换时，`HIDReportEncoder` 执行以下状态化转换：

| 用户在 Mac 键盘按下的组合键 | 发送给 Windows 的实际 HID 报文 | 用途说明 |
| :--- | :--- | :--- |
| `⌘ + C / V / X / A / Z / S / F` | `Ctrl + C / V / X / A / Z / S / F` | 复制、粘贴、剪切、全选、撤销、保存、查找 |
| `⌘ + W / T / N / R / L / P` | `Ctrl + W / T / N / R / L / P` | 浏览器与编辑器标签页管理、地址栏、打印 |
| `⌘ + ⇧ + Z` | `Ctrl + Y` | 重做（Redo） |
| `⌘ + Tab`（按住 `⌘` 连续点按 `Tab`） | 按住 `Left Alt` + 点按 `Tab`，松开 `⌘` 时释放 `Alt` | **Windows 原生 `Alt+Tab` 窗口切换器闭环** |
| `⌘ + Q` | `Alt + F4` | 关闭当前 Windows 窗口 |
| `⌘ + Space` / `⌥ + Space` | `Win + S`（或可配置 `Alt + Space` 适配 PowerToys） | 打开系统搜索 |
| `⌘ + ⇧ + 3` / `⌘ + ⇧ + 4` | `Win + Shift + S` | 调用 Windows 原生截图工具 |
| `CapsLock` / `🌐 Fn` / `⌃ + Space` | `Win + Space` | 切换 Windows 中英文输入法 |
| `⌘ + ← / →` | `Home` / `End` | 光标跳至行首 / 行尾 |
| `⌥ + ← / →` | `Ctrl + ← / →` | 按单词左右跳转光标 |
| `⌘ + Backspace` | `Delete`（或 `Shift + Home` → `Backspace`） | 向后删除 / 习惯对齐 |
| 物理 `⌃ (Control)` 单按或组合 | 可选保留为 `Ctrl` 或映射为 `Win`（如 `⌃+L` 锁屏 `Win+L`） | 保留调用 Windows 系统热键能力 |

### 1.3 Windows `HidBthLE.sys` 蓝牙配对与枚举稳定性（`BLEHIDPeripheralTransport.swift`）

- **加密属性现状**：`buildHIDService()` 已在所有 HID Input / Output / Report Map 特征上声明 `.readEncryptionRequired` 与 `.notifyEncryptionRequired`，满足 Windows `HidBthLE.sys` 强制 SMP 加密绑定的安全要求。
- **需修复的关键时序问题**：
  - 当前 `scheduleServiceChangedIfNeeded()` 设有 **800ms** 定时器，用于检测未及时订阅鼠标通道的旧缓存 iPhone 并主动移除重建 `0x1812` 服务。
  - Windows 首次蓝牙配对时，系统 PnP 管理器枚举 `PnP ID (0x2A50)` → 读取 `Report Map (0x2A4B)` → 加载 `mouhid.sys` / `kbdhid.sys` → 写入 CCCD 订阅通常耗时 **1.5s – 3.5s**。800ms 重建服务会打断 Windows 驱动初始化，导致显示「驱动程序错误」。
  - **改造点**：只要对端已发生过 `Report Map (0x2A4B)` 读取请求，或正处于首次连接的前 `4.0s` 枚举窗口内，禁止自动拆毁重建 `0x1812` 服务；仅对「已配对历史 iOS 设备且超过 3.5s 完全未读最新描述符」的场景触发缓存刷新。
- **Windows 指南页补充**：在 `IOSGuideView`（升级为「设备指南」）顶部分段器增加 `Windows 10 / 11` 页签，提示关闭 `设置 › 蓝牙和其他设备 › 鼠标 › 其他鼠标设置 › 指针选项 › 提高指针精确度`，使蓝牙影子光标滑入/滑回边缘零漂移。

### 1.4 免装端网页互传页增强（`LocalTransferServer.swift`）

- 为现成 `/setup` 页面增加 **Windows 浏览器视图**：当检测到桌面端 `User-Agent` 访问时，直接展示「待接收文件一键下载卡片」与「待同步剪贴板一键复制框」，无需安装任何程序即可在办公网内跨机收发文件。

---

## 四、阶段二详细设计：局域网轻量助手模式（`btScreen-WinAgent`）

> **目标**：对允许运行小工具的个人/开发 Windows 电脑，提供媲美苹果「通用控制（Universal Control）」的**毫秒级双向互控、真实像素边缘对齐、免配置双向剪贴板同步与边缘拖拽传文件**。

### 2.1 新增模块划分

1. **macOS 端新增 `Sources/BTScreenLAN` 模块**：
   - 实现 `LANWindowsTransport: HIDTransport`，无缝接入现有 `AppViewModel` 与 `HIDPipelineWorker`。
   - 基于 `Network.framework`（`NWListener` + `NWBrowser`）广播/发现 `_btscreen._tcp` 服务。
   - 采用 **6 位一次性配对码 + TLS 1.3 PSK（基于 SPAKE2 / HKDF 派生长期会话密钥）**，杜绝局域网内未授权主机窃听或注入键鼠。
2. **Windows 端新建独立目录 `WindowsAgent/`**：
   - 使用 **Rust**（或 **Go**）编写纯静态编译的单文件托盘程序 `btScreen-WinAgent.exe`（体积 ~3MB，零外部 DLL / 运行时依赖，支持 Windows 10 1809+ / Windows 11 `x64` 与 `ARM64`）。
   - 核心调用链：
     - 显示器拓扑与物理尺寸：`EnumDisplayMonitors` + 注册表/GDI `GetDeviceCaps(HORZSIZE / VERTSIZE)` 自动读取显示器真实物理毫米尺寸与 DPI 缩放比例，连接后自动上报给 Mac 画布，**无需用户手动选择显示器尺寸**。
     - 键鼠注入（被控态）：`SendInput`（支持高精度相对鼠标、滚轮 `MOUSEEVENTF_WHEEL / HWHEEL` 与扫描码 `KEYEVENTF_SCANCODE`）。
     - 边缘检测与反向接管（主控态）：`SetWindowsHookEx(WH_MOUSE_LL | WH_KEYBOARD_LL)`，仅在鼠标推过紧邻 Mac 的屏幕边缘时拦截 Windows 本机输入并隐藏光标，反向回传给 Mac。

### 2.2 局域网实时协议设计（Wire Protocol v1）

采用单一加密连接上的轻量二进制帧（`[1B FrameType][2B PayloadLen][Payload]`，`TCP_NODELAY = true`）：

- **握手与显示器元数据（控制面）**：
  - `0x01 Hello / PairVerify`：交换协议版本、设备名称、系统类型（`Windows`）、逻辑分辨率 `(width, height)` 与物理毫米尺寸 `(widthMM, heightMM)`。
  - `0x02 EnterEdge(edge, normalizedRatio)`：Mac 滑入 Windows 时携带精确边缘百分比 `0.0...1.0`，Windows 助手立即调用 `SetCursorPos` 将真实鼠标精准定位在该边缘对应像素处并显示光标。
  - `0x03 ReturnEdge(edge, normalizedRatio)`：当 Windows 真实鼠标（`GetCursorPos`）触碰相邻边缘并继续向外推满 `14pt` 阻尼阈值时，Windows 助手立即隐藏本机光标并发回 `ReturnEdge`，Mac 端在完全一致的物理高度唤醒光标——**彻底根除相对鼠标漂移问题**。
- **高频键鼠流（数据面，1000Hz 兼容）**：
  - 直接复用现有 `KeyboardReport (8B)`、`PointerReport (5B)` 与 `ConsumerReport (2B)` 载荷结构，序列化零额外开销。
- **Windows → Mac → iPhone 级联穿梭**：
  - 当 Windows 处于主控态向 Mac 发送键鼠流时，Mac 端喂入 `VirtualDisplayRouter`：光标可先在 Mac 桌面正常操作；若继续向右滑出 Mac 右边缘进入已连接蓝牙的 iPhone，Mac 自动切入 `BLEHIDPeripheralTransport` 转发至 iPhone，实现一套 Windows 键鼠横跨三台设备。

### 2.3 原生无感双向剪贴板与边缘拖文件

1. **按需拉取式双向剪贴板（保护隐私与带宽）**：
   - Mac 端监听 `NSPasteboard.general.changeCount`，Windows 端通过 `AddClipboardFormatListener` 监听剪贴板变更。
   - **平时绝不后台自动传输剪贴板正文**：复制时仅广播一条极轻量的 `0x10 ClipboardTicket(ticketID, mimeTypes, byteLength)` 元数据通知。
   - 只有当用户在另一台电脑实际按下粘贴（Mac 端滑入 Windows 按 `⌘V`，或 Windows 滑入 Mac 按 `Ctrl+V`）时，目标端才凭一次性 `ticketID` 通过加密流拉取文本 / PNG 图片 / 文件列表写入本机剪贴板，随后注入粘贴按键，全程 `< 30ms` 无感完成。
2. **文件拖拽直传**：
   - Mac 端将文件拖入 `FileTransferView`、顶部控制栏或直接拖向 Windows 所在的屏幕边缘（触发 `EdgeDropOverlayWindow`），Windows 助手收到 `0x11 FileOffer` 后自动流式下载至 `~/Downloads/btScreen/` 并在托盘气泡提供「打开文件夹 / 复制到剪贴板」快捷入口；反向从 Windows 拖向 Mac 边缘同理。

---

## 五、分步实施计划与验收标准

### Milestone 1：蓝牙免安装直连 Windows（预计改动 5 个文件，纯 Mac 端）
- [ ] **Step 1.1**：在 `Contracts.swift` 增加 `TargetOperatingSystem`（`.ios` / `.windows`）及 14"/16"/24"/27" 真实物理毫米预设，补齐 JSON 向后兼容解码测试。
- [ ] **Step 1.2**：在 `HIDReportEncoder.swift` 实现 Windows 快捷键映射模式（`⌘→Ctrl`、`⌘+Tab→Alt+Tab` 保持态、`⌘+⇧+3/4→Win+Shift+S`、`CapsLock→Win+Space` 等），编写完整单元测试覆盖所有组合键与松键释放不卡键。
- [ ] **Step 1.3**：在 `BLEHIDPeripheralTransport.swift` 优化 `scheduleServiceChangedIfNeeded()` 枚举保护期，确保 Windows 10/11 首次蓝牙配对零报错直连。
- [ ] **Step 1.4**：在 `DisplayCanvasView.swift` 与指南页增加 `iOS / Windows` 设备类型切换与 Windows 指针设置提示。
- **验收标准**：拿一台未安装任何软件的 Windows 10/11 电脑，打开系统蓝牙连接 Mac 后，Mac 鼠标滑过边缘即可丝滑进入 Windows，锁屏输密码、`⌘C/⌘V`、`⌘Tab` 切窗、中英文切换全部符合直觉。

### Milestone 2：局域网双向无缝助手 `btScreen-WinAgent`
- [ ] **Step 2.1**：实现 `Sources/BTScreenLAN`（Bonjour 自动发现 + 6 位配对码 TLS 绑定 + 双向二进制帧编解码）及回环集成测试。
- [ ] **Step 2.2**：初始化 `WindowsAgent/` 工程，完成显示器物理尺寸读取、`SendInput` 注入、边缘碰撞回传与系统托盘 UI，并在 GitHub Actions 增加 `btScreen-WinAgent-x64.exe` 自动构建产物随 Release 一同发布。
- [ ] **Step 2.3**：打通双向按需剪贴板同步（文本 + 截图图片）与屏幕边缘文件拖拽互传。
- **验收标准**：Mac 与 Windows 在同一 Wi‑Fi 下输入配对码绑定后，画布自动按真实显示器大小生成排列；双向滑入滑出像素级精准对齐、延迟 `< 2ms`；在任一端复制文字或截图，滑到另一端直接粘贴生效。
