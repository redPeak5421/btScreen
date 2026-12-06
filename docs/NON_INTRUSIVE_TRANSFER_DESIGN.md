# btScreen 非侵入式免同 Wi-Fi 文件与剪贴板互传架构设计

> **文档状态**：macOS 端已全量实现并验收通过（Wire Protocol v1.1 + BLE Bulk 2M PHY + Tier 2 OOB ICE + iOS P2P/1.5s AirDrop Watchdog + 单射频零断网守卫）  
> **覆盖范围**：`Mac ⇄ Windows 10/11`、`Mac ⇄ iPhone / iPad`（严格维持 iOS 端零第三方 App 约束）  
> **核心目标**：在**绝不断网**、**绝不抢占/劣化现有 Wi-Fi 信道**、**不要求双端处于同一 Wi-Fi** 的前提下，实现低延迟剪贴板（文本 / 截图）与全尺寸文件（含文件夹归档）的无感可靠互传。

---

## 一、四大硬性设计红线与断网 / 抢占通道根因剖析

### 1.1 为什么传统「免同 Wi-Fi 互传」方案会导致断网与卡顿？

市面上多数跨设备快传工具采用「拉起临时热点（SoftAP / Mobile Hotspot）」「朴素 Wi-Fi Direct」或「无约束 USB 虚拟网卡」实现离线直连，它们在工程实践中反复触发**外网中断**与**射频卡顿**，根本原因来自操作系统网络栈与单射频 Wi-Fi 芯片的两个底层机制：

| 传统方案 | 故障表现 | 底层根因剖析 |
| :--- | :--- | :--- |
| **SoftAP / 手机个人热点** | 双方或一方瞬间断网；企业 VPN 掉线；iPhone 耗电发热 | 客户端加入热点时被迫断开原有 STA Wi-Fi，默认路由 `0.0.0.0/0` 被改写至无外网或高计费的热点网关；即使双网卡并存，DHCP 下发 **Option 3（Default Gateway）** 与 **Option 6（DNS Server）** 会覆盖原系统主出口与内网 DNS 解析。 |
| **朴素 Wi-Fi Direct（无信道协同 / 含路由配置）** | ① 浏览器/IM 断网；② Wi-Fi 吞吐腰斩、会议卡顿；③ BLE 键鼠明显漂移掉帧 | **① 路由劫持（NCSI / Metric 抢占）**：Windows 网络栈在新增虚拟网卡后，若 DHCP/自动配置写入了网关或接口跃点数（Interface Metric）低于主网卡，Windows `NCSI`（Network Connectivity Status Indicator）会触发默认路由切换，把外网与 VPN 流量导入无外网的 P2P 虚口。<br>**② MCC（Multi-Channel Concurrent）射频信道抢占**：绝大多数消费级笔记本网卡仅有一套射频收发前端（Single Radio）。若 P2P Group Owner（GO）随机工作在非 STA 信道（如公司 Wi-Fi 在 5GHz Ch 149，P2P 选在 2.4GHz Ch 6 或 5GHz Ch 36），网卡固件被迫进入 **MCC 时分切换**，通过 NoA（Notice of Absence）静默窗在双信道间来回跳变。每次切换损耗 2–5 ms PLL 锁相与收发队列暂停，导致原有 Wi-Fi 吞吐下降 **50%–70%**，同时触发 Wi-Fi / 蓝牙芯片的 2.4GHz **PTA（Packet Traffic Arbitration）** 抢占，给正在运行的 BLE HID 键鼠引入 **30–50 ms 抖动**。 |
| **无约束 USB NCM / RNDIS 虚拟网卡** | 插线瞬间公司内网/代理失效，终端 SSH 断开 | macOS 的网络服务顺序（Network Service Order）或 Windows 自动跃点机制常将新插入的高速率有线/USB 网卡置于 Wi-Fi 之前；一旦该接口宣告默认路由或触发代理策略重算，正在进行的互联网长连接即刻中断。 |
| **纯 mDNS / Bonjour 单一局域网发现** | 企业网、有线+无线混接、iPhone 5G 下完全无法发现设备 | 现有 `LANWindowsTransport`（`_btscreen._tcp`）与 `windows/src/discovery.rs`（UDP `224.0.0.251:5353`）依赖二层组播，在**企业 AP 隔离、VLAN 划分（有线 PC + 无线 Mac）、组播过滤、iPhone 5G 蜂窝**场景下完全失效；且 `LocalTransferServer.lanIPv4Address()` 当前仅取单一私有 IPv4 并显式排除 `169.254.*` 与 P2P 接口。 |

### 1.2 四大硬性设计红线（Hard Invariants）

本架构将以下四条原则定义为**不可违背的工程不变量**，任何通道实现若违反任一条即禁止上线：

1. **红线一：零默认路由与零 DNS 侵入（Zero Default Route / Zero DNS Mutation）**
   - 所有用于辅助直连的虚拟/点对点接口（USB4/Thunderbolt Bridge、iPhone USB 网卡、瞬态 Wi-Fi Direct 虚拟网卡）**严禁配置默认网关（禁止 DHCP Option 3）与 DNS（禁止 DHCP Option 6）**。
   - 仅允许使用 **IPv6 Link-Local（`fe80::/10%<zone_id>`）** 或无网关 **IPv4 APIPA（`169.254.0.0/16`，仅主机直连路由）**。
   - Windows 端对直连虚拟网卡通过 IP Helper API 强制锁定 **`InterfaceMetric = 9999`**、**`UseAutomaticMetric = false`**、**`SkipAsSource = true`**，确保任何系统外网流量、NCSI 探活与企业 VPN 绝不会误选直连通道。
2. **红线二：零 MCC 信道抢占与射频零劣化（Zero MCC Channel Contention）**
   - 剪贴板文本、截图及 `< 5 MB` 常见文件**严禁触发任何 Wi-Fi 角色切换或信道变更**，优先走纯蓝牙 5.x（BLE）或既有路由可达接口。
   - 仅在离线超大文件（`> 5 MB`）且无有线/跨网直连时，才按需启动瞬态直连；在 Wi-Fi 射频复用场景必须强制执行 **SCC（Single-Channel Concurrent，单信道跟随）** 协商，且在传输结束后 **5 秒空闲自动销毁**（Ephemeral Teardown）。
   - **绝对禁区**：当 macOS 仅靠单一 Wi-Fi 接口连网时，**绝不允许**断开 macOS 当前 Wi-Fi 去接入对端 SoftAP/GO。
3. **红线三：全链路端到端加密与零明文落盘（E2E ChaCha20-Poly1305 & Zero Plaintext Logging）**
   - 无论底层物理承载是 BLE、跨 VLAN TCP/QUIC、Thunderbolt Bridge 还是瞬态 Wi-Fi Direct，均严格复用 `protocol/wire_v1.md` 的零 PKI 加密体系：**X25519 + HKDF-SHA256 + HMAC-SHA256 + ChaCha20-Poly1305**（32 字节持久化 `LTK`，定向 `c2s_key` / `s2c_key` 与严格递增 64 位 Nonce + AAD）。
   - 严格遵循 `AGENTS.md` 安全红线：零遥测上报；严禁将剪贴板明文、文件内容、临时口令或密钥写入磁盘日志；接收端临时 `.part` 文件在取消、超时或 SHA-256 校验失败时立刻删除。
4. **红线四：iOS / iPadOS 零第三方 App 约束（Zero iOS Companion App Requirement）**
   - Mac ⇄ iPhone/iPad 核心互传路径**不依赖在 iOS 上安装第三方 App**，完整复用系统原生 BLE HID（`0x1812`）、Apple 快捷指令（`ShortcutProvisioner` 双模 `AEA1` 签名）、`LocalTransferServer` 多接口/USB/P2P 通道以及系统原生 AirDrop（`awdl0` 硬件时分直连）。

---

## 二、总体架构：多通道自适应瀑布流互传引擎（Multi-Path Transfer Fabric）

### 2.1 分层架构与多路径拓扑

在现有 `btScreen` 架构中，`LANWindowsTransport`（TCP）、`BLEHIDPeripheralTransport`（BLE HOGP）和 `LocalTransferServer`（HTTP）各自耦合了具体的传输方式与业务调用（见 `AppViewModel.dropFiles` / `triggerCrossDevicePaste`）。新架构引入统一的 **`Multi-Path Transfer Fabric`** 中间层，将「**传输语义与加密协议**」与「**物理承载通道**」彻底解耦，同时将**高实时性 HID 控制面**与**大载荷数据面**隔离调度：

```mermaid
flowchart TD
    subgraph AppLayer["应用与调度层 (AppViewModel / WinAgent Coordinator)"]
        ClipTrig["剪贴板触发器 (Cmd+Shift+V / 双向监听)"]
        FileTrig["文件投送触发器 (边缘拖拽 / NSOpenPanel)"]
        Fabric["Multi-Path Transfer Fabric 决策引擎\n载荷分级 · 路径评分 · 断点续传 · 零断网守卫"]
    end

    subgraph ProtoLayer["传输无关协议层 (Wire Protocol v1.1)"]
        StreamAbs["TransferStreamChannel 统一抽象\n0x30..0x36 剪贴板/文件分块 + SHA-256 + LZ4/LZFSE"]
        Crypto["E2E 加密会话层\nX25519 + HKDF-SHA256 + ChaCha20-Poly1305"]
        QosGate["HID 优先防饥饿闸门\n鼠标/键盘 (0x20..0x23) 绝对优先抢占"]
    end

    subgraph WinPaths["Mac ⇄ Windows 三级无损承载"]
        W_T1["Tier 1: BLE 5.x 2M PHY 离线底座\nCustom Bulk GATT (512B MTU) / L2CAP CoC\n零网络 · 80-180 KB/s"]
        W_T2["Tier 2: BLE 带外信令 + 多接口直连\nUSB4/Thunderbolt fe80:: · 跨 VLAN 单播 TCP/QUIC\n免 mDNS · 50 MB/s - 2 GB/s"]
        W_T3["Tier 3: 按需瞬态 SCC Wi-Fi Direct\nWin Virtual Adapter (Metric=9999 无网关)\n锁 STA 同信道 · 5s 空闲销毁 · 30-80 MB/s"]
    end

    subgraph IOSPaths["Mac ⇄ iPhone / iPad 零 App 承载"]
        I_P1["路径 A: LocalTransferServer 多接口/USB/P2P\nincludePeerToPeer + .local + USB 充电线网卡\n同网或插线 0 弹窗直拉"]
        I_P2["路径 B: 纯蓝牙离线剪贴板\nBLE HID ASCII 直打 + Base64 离线快捷指令兜底\n零 Wi-Fi / 零蜂窝"]
        I_P3["路径 C: 1.5s 超时无感回退 AirDrop\nNSSharingService(.sendViaAirDrop) -> awdl0\n硬件时分 · 50-100 MB/s · 不断 5G/Wi-Fi"]
    end

    ClipTrig --> Fabric
    FileTrig --> Fabric
    Fabric --> StreamAbs --> Crypto --> QosGate
    QosGate --> W_T1
    QosGate --> W_T2
    QosGate --> W_T3
    Fabric --> I_P1
    Fabric --> I_P2
    Fabric --> I_P3
```

### 2.2 自适应瀑布流选择与降级时序

```mermaid
sequenceDiagram
    participant User as 用户操作
    participant Fabric as Transfer Fabric 决策器
    participant BLE as Tier 1 BLE 控制与数据通道
    participant Direct as Tier 2 多接口直连
    participant SCC as Tier 3 瞬态 SCC 直连
    participant Peer as 对端设备

    User->>Fabric: 触发剪贴板同步或拖拽文件 (检测 size 与 MIME)
    alt 载荷 <= 64 KB (纯文本/代码/URL)
        alt Tier 2 已在线且健康
            Fabric->>Direct: 发送 0x30 ClipboardTicket (inline_utf8, <2ms)
            Direct-->>Peer: 写入剪贴板 + 0x33 ClipboardAck
        else 无网络或跨网未建链
            Fabric->>BLE: 通过 BLE Bulk GATT 发送加密 0x30 帧 (<15-80ms)
            BLE-->>Peer: 写入剪贴板 + 0x33 ClipboardAck (零 Wi-Fi 触碰)
        end
    else 载荷 64 KB - 5 MB (截图/文档/小文件)
        Fabric->>BLE: 发送 0x16 EndpointCandidates (交换 USB/LAN 候选地址)
        BLE->>Peer: 加密送达候选地址表
        par Happy Eyeballs 并发探测 (总预算 400ms)
            Fabric->>Direct: 探测路径 1: Thunderbolt/USB4 fe80:: Link-Local
        and
            Fabric->>Direct: 探测路径 2: 跨 VLAN 单播 TCP / UDP QUIC
        end
        alt Tier 2 建链成功
            Fabric->>Direct: 全速流式传输 0x32/0x35 (可选 LZ4, SHA-256 校验)
            Direct-->>Peer: 0x36 FileAck(0)
        else Tier 2 全部不可达 (100% 离线或 AP 隔离)
            Fabric->>BLE: 自动降级至 BLE 2M PHY 滑动窗口传输 (截图转 WebP 1-2.5s)
            BLE-->>Peer: 流式重组 + SHA-256 校验 + 0x36 FileAck(0)
        end
    else 载荷 > 5 MB (大文件/归档目录)
        Fabric->>Direct: 优先复用或 400ms 探测 Tier 2 (Thunderbolt / 跨 VLAN)
        alt Tier 2 可达
            Fabric->>Direct: 高速加密直传 + 断点续传校验
        else Tier 2 不可达 (离线/AP 隔离)
            Fabric->>BLE: 发送 0x17 ChannelUpgradeReq (附带 STA 信道与 SCC 能力)
            BLE->>Peer: 校验零断网红线与同信道条件
            alt 满足零断网 SCC 条件
                Peer-->>BLE: 0x17 ChannelUpgradeAck (ephemeral PSK + fe80:: + port)
                Fabric->>SCC: 建立无网关 Link-Local 通道 (Metric=9999)
                SCC->>Peer: 30-80 MB/s 加密分块直传 + 0x36 FileAck(0)
                SCC->>SCC: 传输结束空闲 5s 自动销毁虚拟网卡/GO
            else 双端均单 Wi-Fi 且信道冲突
                Fabric-->>User: 提示可选方案 (插 USB 线 / 后台 BLE 慢传 / iOS 自动转 AirDrop)
            end
        end
    end
```

### 2.3 传输无关抽象层：`TransferStreamChannel`

为了在不重写 `0x30..0x36` 业务逻辑（`LANWindowsTransport.swift`、`windows/src/clipboard.rs`、`windows/src/drag_drop.rs`）的前提下无缝接入 BLE Bulk、跨 VLAN 单播、Thunderbolt Bridge 与瞬态 SCC 直连，在 Swift（`BTScreenCore`）和 Rust（`windows/src/transfer_fabric.rs`）中建立对称抽象接口：

```swift
// macos/Sources/BTScreenCore/TransferStreamChannel.swift
public enum TransferBearerKind: String, Codable, Sendable {
    case bleL2CAP              // BLE 5.x L2CAP CoC (零网络)
    case bleBulkGATT           // BLE 5.x Custom Bulk GATT 512B MTU (零网络, Win 零驱动主力)
    case usbThunderboltBridge  // USB4 / Thunderbolt Bridge fe80:: (零 Wi-Fi 占用)
    case lanDirectUnicast      // 同网或跨 VLAN 单播 TCP/QUIC (BLE 带外交换地址)
    case ephemeralWifiDirectSCC // 瞬态单信道并发 Wi-Fi Direct (Metric=9999, 无网关)
    case iosLocalHTTP          // LocalTransferServer (同网 / USB 网卡 / P2P)
    case iosAirDropFallback    // NSSharingService(.sendViaAirDrop) -> awdl0
}

public struct TransferChannelMetrics: Sendable {
    public let bearer: TransferBearerKind
    public let estimatedBytesPerSec: Int
    public let rttMilliseconds: Double
    public let maxChunkBytes: Int          // BLE: 496B-4KB; TCP/Bridge: 64KB-256KB
    public let touchesWiFiRadio: Bool      // 零抢占审计标志
    public let touchesIPRouting: Bool      // 零断网审计标志 (硬约束必须为 false)
}

public protocol TransferStreamChannel: AnyObject, Sendable {
    var peerID: String { get }
    var metrics: TransferChannelMetrics { get }
    var isConnected: Bool { get }
    /// 发送已封装 Wire Protocol v1.1 加密帧（内部按承载特性分片与流控）
    func sendSealedRecord(_ sealedRecord: Data, priority: TransferQoSPriority) async throws
    /// 异步接收完整重组的加密记录，交由 LANCryptoSession.openFrame 解密
    var inboundSealedRecords: AsyncThrowingStream<Data, Error> { get }
    /// 优雅关闭并在瞬态承载下触发资源销毁
    func teardown(reason: String) async
}
```

Rust 端在 `windows/src/transfer_fabric.rs` 中定义完全对称的异步/线程安全接口，使现有的 `session.rs` / `peer_server.rs` 中与 `TcpStream` 紧耦合的 `EncryptedSender` / `EncryptedReceiver` 改为面向 `TransferStreamChannel` 读写加密记录字节流，所有 `FileReceiver` 增量 SHA-256 校验、路径消毒（防 `..` 与 DOS 保留名）与 `ClipboardManager` 逻辑 **100% 原地复用**：

```rust
// windows/src/transfer_fabric.rs
pub enum TransferPriority {
    Control,   // 0x10..0x17 心跳、边缘切换、候选地址协商
    Clipboard, // 0x30..0x33 剪贴板票据与分块
    BulkFile,  // 0x34..0x36 大文件分块（受 HID 优先级闸门节流）
}

pub trait TransferStreamChannel: Send + Sync {
    fn peer_id(&self) -> [u8; 16];
    fn bearer_kind(&self) -> TransferBearerKind;
    fn max_chunk_bytes(&self) -> usize;
    fn touches_wifi_radio(&self) -> bool;
    /// 发送一条完整加密 Wire Protocol v1.1 记录（不含 4B TCP 长度前缀或由承载自行封装）
    fn send_sealed_record(&self, record: &[u8], priority: TransferPriority) -> anyhow::Result<()>;
    /// 阻塞/超时读取下一条完整加密记录，交由 EncryptedReceiver::open_record 解密
    fn recv_sealed_record(&self, timeout: std::time::Duration) -> anyhow::Result<Option<Vec<u8>>>;
    /// 优雅关闭；若为 Tier 3 瞬态 SCC 虚拟网卡，触发 5s 空闲回收或立即销毁
    fn teardown(&self, reason: &str);
}
```

### 2.4 按载荷分级的自适应瀑布流路由表

| 载荷分级 | 典型内容 | Mac ⇄ Windows 路由瀑布流（按序降级） | Mac ⇄ iPhone/iPad 路由瀑布流（免装 App） | 自动恢复与断点续传 |
| :--- | :--- | :--- | :--- | :--- |
| **小型载荷 (`< 64 KB`)** | 纯文本、代码段、链接、剪贴板小文本 | ① 已有 Tier 2（USB4/跨 VLAN TCP，`<2 ms`）<br>② **Tier 1 BLE Bulk GATT / L2CAP**（`<15–80 ms`，零网络触发） | ① `LocalTransferServer`（`.local` 同网/USB 线，Button 5 静默拉取）<br>② **纯蓝牙 HID 离线兜底**（ASCII 直打或短中文 Base64 快捷指令） | 单帧 `ClipboardTicket` 内联（`inline_utf8`）或 1–2 分块，失败 500 ms 内原地重发。 |
| **中型载荷 (`64 KB – 5 MB`)** | Retina 截图、PNG 图片、PDF、Office 文档、源码包 | ① 已有 Tier 2（USB4/跨 VLAN）<br>② BLE 交换 `0x16` 候选地址并 400 ms 竞速建链 Tier 2<br>③ **Tier 1 BLE 5.x 2M PHY**（截图自动压缩 WebP/LZ4，1–2.5 s 传完，绝不碰 Wi-Fi） | ① `LocalTransferServer`（`.local` 同网 / USB 充电线网卡 / P2P）<br>② **`1.5 s` 未拉取自动回退原生 AirDrop（`awdl0`）** | 启用 Wire v1.1 分块序号 + `FileAck(3)` 断点续传；链路中途升级（BLE → Tier 2）可从 `confirmed_offset` 无缝接力。 |
| **大型载荷 (`> 5 MB`)** | 视频、安装包、多文件归档、工程文件夹 | ① Tier 2（Thunderbolt Bridge 10 Gbps / 有线+无线跨 VLAN 单播）<br>② **Tier 3 按需瞬态 SCC Wi-Fi Direct**（严格校验零断网与同信道，30–80 MB/s，5 s 空闲回收）<br>③ 信道冲突时提示用户选择插 USB 线或后台降速传 | ① `LocalTransferServer`（同网或 USB 充电线高速流式下载，64 KB 分块）<br>② **`1.5 s` 未拉取自动回退原生 AirDrop（`awdl0`，50–100 MB/s，不断 5G/Wi-Fi）** | 基于 `transfer_id` + `.part-<uuid>` 落盘缓存与增量 SHA-256 断点续传（支持最高 4 GB 单归档）。 |

---

## 三、Mac ⇄ Windows 免同 Wi-Fi 三级无损互传机制

### 3.1 Tier 1（100% 离线零网络底座）：BLE 5.x 2M PHY 高速数据通道

当双机处于**完全离线、无路由器、企业严苛 AP 隔离、或者仅通过 BLE 配对**时，Tier 1 提供**绝对零网络依赖、零路由修改、零 Wi-Fi 射频接触**的全双工加密互传通道。

#### 3.1.1 双轨承载选型：L2CAP CoC 与 Custom Bulk GATT 的工程现实

- **承载 1A — macOS `CBPeripheralManager.publishL2CAPChannel(withEncryption: true)`（LE Credit-Based Flow Control）**：
  - macOS 原生支持发布加密动态 LE PSM（`0x0080..0x00FF`），建立面向流的点对点 L2CAP 通道（无需 ATT 头部开销，BLE 5.0 2M PHY 下有效吞吐可达 **150–260 KB/s**）。
  - 在 `BLEHIDPeripheralTransport` 同一外设实例上发布 L2CAP PSM，并通过下述自定义 GATT Service 的只读特征 `L2CAP_PSM` 暴露给对端。
  - **关键平台边界**：桌面版 Windows 10/11 的公开 WinRT API（`Windows.Devices.Bluetooth`）长期**未向普通用户态进程开放自定义 BLE L2CAP CoC Socket**（仅支持 Classic RFCOMM 或底层内核驱动）。因此 L2CAP CoC 面向 Mac ⇄ Mac、未来 Windows 新版 API 或可选 iOS Companion；**Mac ⇄ Windows 零驱动生产主力必须由承载 1B（Custom Bulk GATT）原生支撑**。
- **承载 1B — Custom Bulk GATT Service（WinRT 零驱动全版本兼容主力）**：
  - Windows 端 `windows/Cargo.toml` 已集成官方 WinRT crate `windows 0.58`（启用 `Devices_Bluetooth_GenericAttributeProfile`、`Storage_Streams`），无需管理员权限、无需安装任何内核驱动，即可作为 GATT Client（或对称作为 `GattServiceProvider`）直接与 macOS 通信。
  - **与现有 `0x1812` HOGP 服务的无冲突共存设计**：
    - 在 `BLEHIDPeripheralTransport.swift` 的 GATT 初始化链 `Battery (0x180F) → DeviceInfo (0x180A) → HID (0x1812)` **之后**追加独立的自定义 128-bit Primary Service `btScreen Bulk Transfer Service`（UUID：`B75C0001-4E54-4B31-9A20-0000B75C0001`）。
    - **绝不把 Bulk UUID 塞进广播包 `CBAdvertisementDataServiceUUIDsKey`**（保持广播包精简仅含 `0x1812`，避免超出 31 字节广播上限或干扰 Windows `HidBthLE.sys` 首次 4 秒 PnP 枚举）。Windows `btScreen-WinAgent` 在设备配对后按已知绑定设备地址通过 `BluetoothLEDevice::FromBluetoothAddressAsync` 主动发现 `B75C0001-...` 服务即可。

#### 3.1.2 Custom Bulk GATT 特征表与 512B ATT MTU 滑动窗口流控

| 特征名称 | 128-bit UUID 末段 | 属性与加密权限 | 职责 |
| :--- | :--- | :--- | :--- |
| `CAPABILITY_PSM` | `...B75C0002` | `Read` (`readEncryptionRequired`) | 返回版本、最大支持分片尺寸、动态 L2CAP PSM（`0x0000` 表示仅用 GATT）及主机 `device_id`（16B）。 |
| `BULK_DOWNLINK` (Mac→Win) | `...B75C0003` | `Notify` (`notifyEncryptionRequired`) | macOS 通过 `updateValue` 下发带 8B 分片头的密文块；每次最多 `min(central.maximumUpdateValueLength, 509)` 字节。 |
| `BULK_UPLINK` (Win→Mac) | `...B75C0004` | `WriteWithoutResponse` (`writeEncryptionRequired`) | Windows 通过 `GattWriteOption::WriteWithoutResponse` 流水线高速上行；单包最高 509 字节（`GattSession.MaxPduSize - 3`）。 |
| `FLOW_CONTROL` | `...B75C0005` | `Notify` + `WriteWithoutResponse` (EncryptionRequired) | 双向信用令牌（Credit）授予、选择性 NACK 重传请求与 **HID 抢占暂停信号**。 |

**抗丢包与 HID 零卡顿调度机制**：
1. **链路层调优**：Windows 客户端打开 `GattSession` 后设置 `MaintainConnection = true` 并监听 `MaxPduSizeChanged`（Windows 10 1903+ 与 macOS 14+ 自动协商至 **ATT MTU = 517B**、BLE 5.0 **2M PHY**、Link Layer Data Length Extension **251B**）。
2. **应用层 Credit 滑动窗口**：接收方初始授予 `W = 16` 个 PDU 信用（约 8 KB 在途窗口），每消费 4 个 PDU 回传 `GRANT_CREDITS(+4)`；当 `CBPeripheralManager.updateValue` 返回 `false` 时，严格等待 `peripheralManagerIsReady(toUpdateSubscribers:)` 回调续传，绝不忙等丢包。
3. **HID 绝对优先抢占（Anti-Starvation）**：`BLEHIDPeripheralTransport` 的发包队列划分为 `P0 (HID Keyboard/Pointer/Consumer)` 与 `P1 (BLE Bulk Data)`。当检测到鼠标指针移动或键盘按下事件时，**P0 立即抢占发送槽**，并将 P1 的每 15 ms 连接间隔配额上限压低至 60%；指针静止 100 ms 后恢复 P1 100% 满速发包。

#### 3.1.3 吞吐与延迟预算（实测级工程估算）

在典型 BLE 5.0/5.3 2M PHY 环境下（Connection Interval `15 ms`，每间隔 4–6 个 251B LL PDU 聚合传输，扣除 L2CAP/ATT/8B 分片头/ChaCha20-Poly1305 16B Tag 开销后有效载荷率约 82%）：

- **稳态有效吞吐**：**80 – 180 KB/s**（Custom Bulk GATT 实测通常稳定在 90–140 KB/s；L2CAP CoC 可达 150–260 KB/s）。
- **典型场景时延预算**：
  - **纯文本 / 代码片段（`1 – 4 KB`）**：`15 – 45 ms`（几乎与局域网无异，实现零感知跨机粘贴）。
  - **Retina 屏幕截图（原始 PNG ~1.2 MB）**：当路由决定走 Tier 1 时，发送端触发**无损/高保真 WebP（q=90）或 LZ4 预处理**，体积缩减至 `150 – 320 KB`，传输耗时 **`1.0 – 2.5 s`**，接收端还原为标准 PNG/DIB 写入剪贴板。
  - **中小型文档 / 附件（`1 – 5 MB`）**：耗时 `8 – 45 s`，后台异步执行并显示进度条，全程 **0 Wi-Fi 占用、0 外网波动、键鼠零卡顿**。

---

### 3.2 Tier 2（企业跨 VLAN / 有线+无线异构网 / 雷电直连）：BLE 带外信令辅助的多接口直连

在大量企业与开发场景中，Mac 和 Windows **并非完全隔离，只是不在同一个 Wi-Fi 广播域**：
- **有线 + 无线异构**：Windows 台式机插公司千兆以太网（`10.20.1.55`），MacBook 连公司 5GHz Wi-Fi（`10.20.8.19`），三层单播路由互通，但路由器禁止跨 VLAN 转发 mDNS（`224.0.0.251`）。
- **禁用组播的企业 Wi-Fi**：同 SSID 下 AP 屏蔽 Bonjour 组播，但允许点对点单播 TCP。
- **雷电 / USB4 线直连（零 Wi-Fi 极致高速）**：双机间插一根 USB4 / Thunderbolt 线，macOS 自动拉起 Thunderbolt Bridge（`bridge0` / `enX`），Windows 自动拉起 USB4 P2P Ethernet，双方自动生成无网关的 **IPv6 Link-Local（`fe80::`）** 或 APIPA（`169.254.x.x`），带宽 **10–20 Gbps**，但当前 mDNS 与 `lanIPv4Address()` 均未利用该链路。

#### Out-of-Band BLE ICE Candidate Exchange 工作流程

利用已经建立加密绑定的 **Tier 1 BLE 通道作为带外信令平面（Out-of-Band Signaling）**，跳过脆弱的二层组播发现：

1. **全接口候选地址采集（严格剔除 VPN 与虚拟黑洞）**：
   - macOS 使用 `getifaddrs()` + `NWPathMonitor`，Windows 使用 Win32 `GetAdaptersAddresses(AF_UNSPEC, ...)`，枚举所有 `UP & RUNNING` 物理/直连接口，**过滤** `utun*`、`ipsec*`、`ppp*`、`wintun*`、`Hyper-V vSwitch`、`Docker/WSL` 虚拟网桥；
   - 按如下确定性优先级排序并封装为 `0x16 EndpointCandidates` 帧：
     1. **Priority 100 — `usb_thunderbolt_ll`**：USB4 / Thunderbolt Bridge 上的 IPv6 Link-Local（`fe80::/10`）与 IPv4 APIPA（`169.254.x.x`，显式标注接口索引以便绑定 `sin6_scope_id`）。
     2. **Priority 80 — `wired_lan_unicast`**：有线以太网私有单播 IPv4（`10/8`, `172.16/12`, `192.168/16`）与 IPv6 ULA（`fc00::/7`）。
     3. **Priority 60 — `wifi_lan_unicast`**：当前已连接 Wi-Fi 网卡的单播 IPv4/IPv6 + `LANWindowsTransport` TCP 监听端口（默认 `58221`）及未来 UDP QUIC 端口。
2. **BLE 加密带外交换与零输入认证**：
   - 双方在 BLE 加密会话上互发 `0x16 EndpointCandidates`。
   - **免重复配对码绑定**：若两机已通过 BLE 配对且其中一方尚未建立 LAN `LTK`，可通过 BLE 加密会话派发一次性 `bootstrap_token`（有效期 30 秒，单次消费），在 Tier 2 TCP 三握手（`ClientHello`）中作为临时配对密钥派生 `LTK`——用户**永远不必手抄 IP 地址或重复输入 6 位配对码**。
3. **Happy Eyeballs 并发竞速探测（400 ms 预算）**：
   - 发起方按优先级每间隔 `50 ms` 并发拨号候选地址（针对 IPv6 `fe80::` 逐个绑定本地同类型直连接口 `scope_id`）；
   - 最先完成 TCP 连接与 Wire Protocol v1 三握手（`ClientHello → ServerHello → ClientAuth`）的通道自动提升为活跃 Tier 2 `TransferStreamChannel`，其余未完成连接立刻 `cancel()`；
   - **零侵入保障**：仅发起标准出站单播连接，**不修改任何路由、不创建虚拟网卡、不触碰 Wi-Fi 硬件状态**。

---

### 3.3 Tier 3（离线超大文件 `> 5 MB`）：按需瞬态 SCC `Microsoft Wi-Fi Direct Virtual Adapter`

当且仅当满足全部三个触发闸门时，引擎才考虑启动 Tier 3：
1. 待传输载荷 **大于 `5 MB`**（或批量多文件总大小 `> 5 MB`）；
2. Tier 2 并发探测全部失败（确认处于纯离线、无路由器或彻底 AP 隔离环境）；
3. 零断网前置检查通过（详见下方「平台单射频守卫」）。

#### 3.3.1 核心机制：SCC（Single-Channel Concurrent）信道跟随与零 MCC 防护

为了防止触发 MCC（多信道时分切换）导致的吞吐暴跌与 HID 卡顿，Tier 3 在拉起无线直连前必须通过 BLE `0x17 ChannelUpgradeReq` 完成**射频信道审计**：

1. **双端 STA 信道探测**：
   - **Windows 端**：调用 `WlanOpenHandle` + `WlanQueryInterface(wlan_intf_opcode_channel_number)` 获取当前主 STA Wi-Fi 信道号（例如 `Ch 149` / 5GHz）以及网卡并发能力（判断是否支持硬件 SCC 虚拟接口）。
   - **macOS 端**：调用 `CoreWLAN` `CWWiFiClient.shared().interface()?.wlanChannel()` 获取当前主 STA Wi-Fi 信道与频段，并检查主出口是否位于有线网卡（`enX` Ethernet）或处于纯离线无 Wi-Fi 状态。
2. **严格平台单射频守卫（诚实面对 macOS 底层约束）**：
   - **关键约束说明**：macOS 并未向第三方 App 公开类似 Windows `WiFiDirectAdvertisementPublisher` 的自定义 P2P GO 底层驱动 API（苹果私有 `awdl0` 仅对系统服务开放，且 `CWInterface.associate(to:)` 会断开 macOS 当前已连接的 Wi-Fi STA）。因此，为 100% 死守「绝不断网」红线，Tier 3 的启用矩阵必须严格分级：

| 当前双端网络状态 | 是否允许自动拉起 Tier 3 瞬态 Wi-Fi Direct | 执行机制与零断网保障 |
| :--- | :--- | :--- |
| **场景 1：Mac 未连 Wi-Fi（纯离线 / 高铁飞机 / Mac 插有线网）+ Win 连 Wi-Fi 或离线** | **允许自动拉起（SCC 无感直连）** | Windows 拉起 `Microsoft Wi-Fi Direct Virtual Adapter`（Autonomous GO，**强制锁定在 Win 当前 STA 信道实现 SCC**）；Mac 空闲 Wi-Fi 网卡作为 STA 接入该临时 SSID，**禁用 DHCP 网关（仅链路本地地址）**，Mac 有线外网与 Win Wi-Fi 外网 **100% 不断网**。 |
| **场景 2：Mac 已连 Wi-Fi（且无第二张网卡）+ Win 已连同/异信道 Wi-Fi** | **禁止静默切网（红线拦截）** | 因 macOS 无法在不暴露私有 `awdl0` 的情况下维持原 Wi-Fi STA 同时加入外部 WPA2 GO，强行关联会直接断开 Mac 外网！引擎自动阻断静默切换，向用户呈现三选一轻量建议：① 插 USB-C/雷电线秒走 Tier 2（10 Gbps）；② 后台走 Tier 1 BLE 续传；③ 外接副 USB Wi-Fi 适配器自动接管 Tier 3。 |
| **场景 3（远期原生标准）：双端支持跨生态 Wi-Fi Aware (NAN / macOS 26+ & Windows WFA NAN)** | **允许自动拉起（标准 NAN 数据面）** | 随 Apple `WiFiAware.framework`（iOS 26 / macOS 26）与 Windows 原生 NAN 接口成熟，后续可在 Tier 3 中新增 `wifi_aware_nan` 承载，无需断开 STA 即可硬件级时分直连，上层协议与加密零改动。 |

#### 3.3.2 Windows 瞬态虚拟网卡「零断网加固」实施细节

在 Windows `btScreen-WinAgent` 侧拉起 Autonomous GO 时，严格执行以下系统级网络隔离配置：

1. **临时高熵凭据（BLE 密文下发）**：
   - 使用 WinRT `Windows.Devices.WiFiDirect.WiFiDirectAdvertisementPublisher` 开启 `IsAutonomousGroupOwnerEnabled = true`，通过 `LegacySettings` 注入随机生成的临时 SSID（如 `DIRECT-bt-<6位随机>`）与 256-bit 熵派生的 WPA2-PSK 密码；该密码**仅经由已加密的 BLE `0x17` 帧传输，永不落盘、永不显示在日志中**。
2. **强制无网关 + `InterfaceMetric = 9999` + `SkipAsSource = true`**：
   - 虚拟网卡（`Microsoft Wi-Fi Direct Virtual Adapter`）出现后，通过 Win32 IP Helper API 立即锁定其接口属性：
     - 调用 `GetIpInterfaceEntry` → 设置 `UseAutomaticMetric = FALSE`、`Metric = 9999`、`SitePrefixLength = 0` → `SetIpInterfaceEntry`（IPv4 与 IPv6 均执行）；
     - 校验路由表确保该接口 `InterfaceLuid` 下**不存在** `0.0.0.0/0` 或 `::/0` 路由；若系统 ICS/热点辅助服务误注入了默认路由，立刻 `DeleteIpForwardEntry2` 剔除；
     - 对该虚拟网卡单播地址调用 `SetUnicastIpAddressEntry` 设置 **`SkipAsSource = TRUE`**，阻止浏览器、系统更新与后台进程使用该网卡作为源地址发包；
     - 仅在 Link-Local IPv6（`fe80::...%<ifIndex>`）或无网关 APIPA（`169.254.x.x/16`）上绑定 `btScreen` 加密数据面监听端口。
3. **吞吐预期与 5 秒空闲自动销毁（Ephemeral Teardown）**：
   - 5GHz SCC 稳定吞吐：**30 – 80 MB/s**（1 GB 视频约 15–30 秒传完）。
   - **自动回收与防残留 Watchdog**：
     - 最后一个 `FileAck(0)` 返回后启动 **5 秒空闲计时器**；超时无新大文件入队即主动发送 `0x17 ChannelUpgrade(action=Teardown)`，调用 `publisher.Stop()` 销毁虚拟网卡与 GO；
     - 若进程异常崩溃或 BLE 断链超过 10 秒，Windows 端由内置生命周期看门狗自动关闭 `WiFiDirectAdvertisementPublisher`（WinRT 对象随进程句柄回收，天然防幽灵热点残留）。

---

## 四、Mac ⇄ iPhone / iPad（免安装第三方 App 约束下）免同 Wi-Fi 互传机制

在 iOS 端不安装任何第三方 App 的硬约束下，现有 `btScreen` 已打通「BLE 鼠标侧键 4/5 → Apple 快捷指令 → `LocalTransferServer` HTTP 拉取」闭环。但当前实现（见 `LocalTransferServer.swift` L284、L434 与 `AppViewModel.swift` L2012）依赖单一固定私有 IPv4，在 **iPhone 用 5G、企业 AP 隔离、换 Wi-Fi 导致 IP 变动、或纯离线** 时均会拉取失败。本节设计三层协同升级方案：

### 4.1 升级一：`LocalTransferServer` 多接口 + P2P + USB 充电线通道（不断 5G / 不需同 Wi-Fi）

1. **启用 `Network.framework` P2P 与全双栈监听**：
   - 在 `LocalTransferServer.tryBindListener(on:)`（`LocalTransferServer.swift` L283）中升级参数：
     ```swift
     let params = NWParameters.tcp
     params.allowLocalEndpointReuse = true
     params.includePeerToPeer = true // 允许接受系统 P2P 链路传入，不改变任何路由表
     ```
   - 同步为 `NWListener` 挂载 Bonjour 服务声明（`_http._tcp` 仅本地绑定），使 iPhone 的 `URLSession`（Apple 快捷指令底层 `is.workflow.actions.downloadurl`）能够通过 mDNS 解析 `<LocalHostName>.local`。
2. **默认使用 `.local` 域名替代写死 IPv4**：
   - 将 `AppViewModel.swift` 中生成快捷指令的 `useIPAddress: true` 升级为默认优先 **`bonjourHostName()`（`http://<MacName>.local:58220/pull/<kind>?key=...`）**，并保留 IPv4 备选页。
   - **核心红利**：当用户给 iPhone 插上 USB-C / Lightning 线连到 Mac 充电（仅需系统信任，**无需开启个人热点**），macOS 与 iOS 会自动协商 USB 辅助链路（`enX` / `bridge` 上的 IPv6 Link-Local `fe80::`）并自动通过 mDNS 解析 `<MacName>.local`！此时：
     - **iPhone 继续走 5G 蜂窝上网（0 断网）**；
     - **Mac 继续走公司 Wi-Fi / 有线上网（0 断网）**；
     - 快捷指令拉取 `http://<MacName>.local:58220/pull/file?key=...` 直接命中 USB 链路本地通道，实现 **15–40 MB/s 零弹窗高速静默传输**。
3. **完善 `LocalTransferServer` 地址筛选策略**：
   - 解除 `LocalTransferServer.swift` L434 对 `169.254.*` 的一刀切丢弃：在仅用于 `/setup` 页面诊断展示时区分主局域网 IP 与 USB 链路本地地址，确保监听器始终接受来自 `en*`、`bridge*` 与 IPv6 `fe80::` 的合法带 `pairKey` 请求，且**仍维持严格的常量时间 `pairKey` 鉴权（`403 Forbidden`）与阅后即焚 TTL**。

### 4.2 升级二：纯蓝牙离线剪贴板路径（零 Wi-Fi / 零蜂窝 / 零插线）

当 iPhone 处于飞行模式（仅开蓝牙）或彻底跨网且未插线时，针对高频剪贴板文本同步提供两级纯蓝牙离线兜底：

1. **L1 瞬发路径 — ASCII / URL / 代码 / 验证码直打**：
   - 复用现有 `LocalTransferServer.stageCurrentPasteboard().plainASCIIFallback` 与 `ShortcutProvisioner.hidKeystrokesForASCII(_:)`（扩展支持至 512 字符并过滤控制字符）。
   - 当检测到上次 HTTP 拉取超时（进入离线态）或用户显式勾选「纯蓝牙文本粘贴」时，Mac 触发 `⌘+⇧+V` 后跳过无效 HTTP 等待，直接经 BLE HID 键盘把 ASCII 文本高可靠键入当前光标焦点。
2. **L2 离线中文 / Unicode 兜底 — 快捷指令 Base64 离线解码通道**：
   - 针对 `< 500 字节` 的中文、Emoji 或多行短文本，提供可选的离线快捷指令模板 `btScreen离线剪贴板`（同样使用 `ShortcutProvisioner` `AEA1` 签名）：
     1. 鼠标侧键 5 脉冲唤起快捷指令，动作 `Ask for Input (Text)` 聚焦文本输入框；
     2. Mac 等待 `350 ms` 后将 UTF-8 文本编码为纯 ASCII 的 `BTS1:<Base64>:<CRC16>`，经 BLE HID 键盘发送并按下 `Return`；
     3. 快捷指令内置 `Split Text` → `Base64 Decode` → `Set Clipboard (Local Only)`，随后 Mac 补发 `⌘+V`。
   - **客观性能边界**：受 `BLEHIDPeripheralTransport.swift` L648 为保障 iOS `UIKeyCommand` 稳定而设定的 `24 ms` 键盘状态最小间隔约束，HID 键入有效速率约为 `35–65 chars/s`（约 25–48 B/s），因此严格限定仅用于 **`<= 500 字节` 纯离线短文本**（3–10 秒完成）；超过该阈值或包含图片/文件时，立即交由下方 AirDrop 路径处理。

### 4.3 升级三：跨网大文件与截图 `1.5 秒` 无感回退原生 AirDrop（`awdl0` 硬件时分直连）

Apple 原生 AirDrop 底层由 **BLE 发现 + `awdl0`（Apple Wireless Direct Link）硬件级时分并发直连**构成：Wi-Fi 芯片固件自动对齐时隙并保持原有 STA 关联与 iPhone 5G 蜂窝在线，**完全无需同 Wi-Fi、无需路由器、零断网**，实测吞吐高达 **50 – 100 MB/s**。

在 `AppViewModel` 与 `LocalTransferServer` 中建立 **1.5 秒 Pull Watchdog 自动回退状态机**：

```mermaid
stateDiagram-v2
    [*] --> StagedHTTP : 拖入文件或剪贴板大图 (stageFiles / stagePasteboard)
    StagedHTTP --> WaitingPull : 发出 BLE 鼠标侧键 4/5 脉冲 + 启动 1.5s Watchdog
    WaitingPull --> HTTPStreaming : 1.5s 内收到合法 GET /pull 请求 (同网或 USB 线)
    HTTPStreaming --> Completed : 流式传输完成 + 阅后即焚清理
    WaitingPull --> AirDropFallback : 1.5s 无 HTTP 连接 (iPhone 在 5G 或 AP 隔离)
    AirDropFallback --> AirDropInvoked : 撤销 HTTP Ticket + 调用 NSSharingService(.sendViaAirDrop)
    AirDropInvoked --> Completed : awdl0 硬件直传 50-100 MB/s (不断 5G/Wi-Fi)
    Completed --> [*]
```

**工程落地要点**：
- **防止重复打包**：`LocalTransferServer.stageFiles` 对单文件直接引用原路径，对多文件/文件夹暂存原始 `[URL]` 列表；若触发 `1.5 s` 超时回退，直接将**原始 `[URL]`** 传入已有 `ShortcutProvisioner.shareViaAirDrop(fileURLs:)`，iPhone 收到后无需再手动解压 ZIP，同时立即取消未消费的 HTTP Ticket 释放 `/tmp` 空间。
- **跨网剪贴板截图回退**：当用户按 `⌘+⇧+V` 推送 Mac 剪贴板 PNG 截图且 `1.5 s` 内未被 iPhone HTTP 拉取时，自动将内存 PNG 暂存为带随机前缀的临时 `.png`（发送完成 30 秒后自动粉碎），并弹出轻量 HUD 按钮或按配置自动唤起 AirDrop 传图到相册/剪贴板。
- **智能记忆免重复等待**：若同一台 iPhone 在 10 分钟内连续两次触发 HTTP 超时，会话级状态标记 `preferAirDropDirect = true`，后续大文件直达 AirDrop（`0 ms` 等待），直到检测到该设备有新的 HTTP 连接或用户手动重置。

### 4.4 远期可选演进评估：iOS App Clip / Companion Extension（`CBL2CAPChannel`）

| 评估维度 | 当前零 App 架构（Shortcuts + Multi-IF HTTP + AirDrop） | 可选增强：iOS App Clip / 轻量 Companion (`CBL2CAPChannel`) |
| :--- | :--- | :--- |
| **用户安装门槛** | **零 App 安装**（系统自带快捷指令 + AirDrop，开箱即用） | 需 Apple Developer 审核上架 App Store / 配置 Associated Domains 触发 App Clip |
| **纯蓝牙离线带宽** | 仅支持 HID 短文本（~40 B/s）；大图/文件依赖 USB 或 AirDrop | iOS 11+ 原生开放 `CBPeripheral.openL2CAPChannel(psm)`，可直连 Mac `publishL2CAPChannel`，解锁 **150–250 KB/s 纯蓝牙静默图文互传** |
| **iPhone → Mac 反向传输** | 需通过系统分享菜单（AirDrop）或网页上传 | Share Extension 可通过 L2CAP CoC 或单播加密流一键反向同步剪贴板与文件 |
| **后台保活限制** | 无后台进程保活问题（由系统蓝牙 HID 侧键与 AirDrop 接管） | iOS 严格限制后台常驻 BLE 数据连接，锁屏或切后台数分钟后会被挂起 |
| **架构定位结论** | **必选主干（永久保留 100% 独立闭环）** | **Phase C+ 可选 Opt-in 增强模块**，复用同一套 `Wire Protocol v1.1` 与 `L2CAP PSM` 发布能力，绝不绑架核心用户体验 |

---

## 五、Wire Protocol v1.1 兼容扩展规范

为保持与 `protocol/wire_v1.md`（v1.0）及 `protocol/test_vectors.json` 的 **100% 前向与后向兼容**，Wire Protocol v1.1 遵循三项兼容守则：
1. 三握手明文帧（`0x01 ClientHello` / `0x02 ServerHello` / `0x03 ClientAuth`）与加密记录封装（`[4B BE Length][ChaCha20-Poly1305 Ciphertext || 16B Tag]`）**字节格式零改动**，`protocol_version` 维持 `0x01`。
2. 能力发现通过 `0x10 DeviceInfo` 的 JSON 可选扩展字段协商：新增 `"protocol_minor": 1` 与 `"capabilities": ["ble_bulk_v1", "ice_oob_v1", "scc_upgrade_v1", "file_resume_v1", "lz4", "lzfse", "webp_clip"]`；v1.0 旧端按标准 JSON 解析自动忽略未知键，继续纯 v1.0 运行。
3. 所有新增控制帧与传输扩展仅在**已建立的 ChaCha20-Poly1305 加密通道**（或 BLE 加密链路 + 应用层 AEAD 双重保护）内传输。

### 5.1 新增控制与多路径协商帧（`0x16..0x17`）

| Type | Name | 承载方向 | Payload 格式与语义 |
| :--- | :--- | :--- | :--- |
| `0x16` | `EndpointCandidates` | 双向（通常经 BLE Tier 1 下发） | **UTF-8 JSON**，用于带外交换多接口直连候选地址与当前 STA Wi-Fi 信道。 |
| `0x17` | `ChannelUpgrade` | 双向（加密通道内） | **`[1B action][16B upgrade_uuid][UTF-8 JSON body]`**，协调 Tier 2 切换或 Tier 3 瞬态 SCC 通道建立与销毁。 |

#### `0x16 EndpointCandidates` JSON Schema

```json
{
  "generation_id": 3,
  "ttl_ms": 15000,
  "wifi_sta": {
    "connected": true,
    "band": "5ghz",
    "channel": 149,
    "bandwidth_mhz": 80,
    "supports_scc_go": true
  },
  "candidates": [
    {
      "id": "cand-tb0",
      "kind": "usb_thunderbolt_ll",
      "ip": "fe80::1c2d:3eff:fe4f:5a6b",
      "port": 58221,
      "transport": "tcp",
      "scope_hint": "thunderbolt_bridge",
      "priority": 100,
      "mtu": 1500
    },
    {
      "id": "cand-eth0",
      "kind": "wired_lan_unicast",
      "ip": "10.20.1.55",
      "port": 58221,
      "transport": "tcp",
      "priority": 80,
      "mtu": 1500
    },
    {
      "id": "cand-eth0-quic",
      "kind": "wired_lan_unicast",
      "ip": "10.20.1.55",
      "port": 58222,
      "transport": "quic",
      "priority": 75,
      "mtu": 1350
    }
  ],
  "ltk_fingerprint_sha256_prefix": "9f86d081884c7d65",
  "oob_bootstrap_token_b64": "<可选 32B 一次性令牌，仅在尚未持久化 LAN LTK 时生成>"
}
```
> 若双端比对 `ltk_fingerprint_sha256_prefix` 命中已持久化 `LTK`，Tier 2/3 新通道直接走 `ClientHello(mode = 0x01 ReconnectWithLTK)` 零交互认证；未命中时方使用 `oob_bootstrap_token_b64` 一次性派生并落盘 `LTK`。

#### `0x17 ChannelUpgrade` 二进制与 JSON 规范

```text
+--------------------+--------------------------+-------------------------------+
| Action (1B, u8)    | UpgradeUUID (16B, RFC4122)| JSON Body (0..N bytes, UTF-8) |
+--------------------+--------------------------+-------------------------------+
```

- `Action` 枚举值：
  - `0x01 = ChannelUpgradeReq`：请求方声明目标层级、载荷体积、本地 STA 信道与零断网守卫标志（macOS 单 Wi-Fi 联网时 `can_join_without_drop` 强制为 `false`）。
  - `0x02 = ChannelUpgradeAck`：响应方返回仲裁结果与瞬态接入参数（仅在已加密通道内传递，绝不明文落盘）。
  - `0x03 = ChannelUpgradeReady`：新通道完成 Wire v1 三握手与 `HeartbeatPing/Pong` 验证后发送，通知双方将 `transfer_id` 切换或断点续传至新通道。
  - `0x04 = ChannelUpgradeTeardown`：传输完成或 5 秒空闲超时后显式通知对端立刻销毁瞬态接口与临时凭据。

`ChannelUpgradeReq`（`Action = 0x01`）JSON Body 示例：
```json
{
  "target_tier": "tier3_scc_wfd",
  "transfer_id": "550e8400-e29b-41d4-a716-446655440000",
  "payload_bytes": 83886080,
  "local_sta_channel": 149,
  "local_sta_band": "5ghz",
  "can_join_without_drop": true
}
```

`ChannelUpgradeAck`（`Action = 0x02`）JSON Body 示例：
```json
{
  "status": "accepted",
  "operating_channel": 149,
  "scc_locked": true,
  "ephemeral_ssid": "DIRECT-bt-9A4F2C",
  "ephemeral_psk": "<256-bit CSPRNG hex/base64url>",
  "link_local_ipv6": "fe80::2a1b:3cff:fe4d:5e6f",
  "apipa_ipv4": "169.254.142.19",
  "port": 58225,
  "idle_teardown_sec": 5
}
```
> `status` 拒绝码包含 `"rejected_mcc_risk"`（双端处于不同信道且不支持无损 SCC）、`"rejected_single_radio_drop"`（会中断当前主 Wi-Fi）与 `"unsupported"`。

### 5.2 剪贴板与文件帧（`0x30..0x36`）v1.1 兼容扩展

#### 5.2.1 `0x30 ClipboardTicket` 可选压缩字段

在原有 JSON 上追加向后兼容的可选字段：
```json
{
  "ticket_id": "<uuid>",
  "mime_types": ["image/webp", "image/png"],
  "byte_length": 184320,
  "original_byte_length": 1245184,
  "compression": "webp",
  "inline_utf8": null
}
```
接收端若支持 `image/webp` 则在 `0x31 ClipboardPullRequest` 中指定 `"preferred_mime": "image/webp"`，显著降低 BLE 通道截图传输耗时。

#### 5.2.2 `0x34 FileOffer` 断点续传与压缩扩展

在原有 JSON 上追加可选字段（缺省值与 v1.0 行为 100% 一致）：
```json
{
  "transfer_id": "<uuid>",
  "filename": "project-snapshot.tar",
  "total_bytes": 52428800,
  "sha256_hex": "<完整未压缩原始文件的 64 位小写 SHA-256>",
  "resume_offset": 0,
  "chunk_size": 65536,
  "compression": "lz4",
  "content_mime": "application/x-tar"
}
```
- **智能压缩策略**：针对已压缩格式（`.zip`、`.png`、`.jpg`、`.mp4`、`.dmg`、`.gz`、`.pdf`）强制设为 `"none"` 避免白耗 CPU；针对源码、日志、JSON、CSV、未压缩位图自动启用 **`lz4`**（跨端零依赖高速度）或 macOS-to-macOS **`lzfse`**。

#### 5.2.3 `0x32 ClipboardChunk` / `0x35 FileChunk` 的 `flags` 位域扩展

原 v1.0 布局 `[16B uuid][4B BE u32 seq][1B flags][payload]` **字节结构不变**，扩展 `flags` 未使用的保留位：

| Bit | 掩码 | 常量名 | 含义 |
| :--- | :--- | :--- | :--- |
| bit 0 | `0x01` | `CHUNK_FLAG_FINAL` | 最后一个分块（**与 v1.0 100% 兼容**） |
| bit 1 | `0x02` | `CHUNK_FLAG_COMPRESSED_LZ4` | 本块 payload 为 LZ4 block 压缩，解压前带 4B BE 原始长度头 |
| bit 2 | `0x04` | `CHUNK_FLAG_COMPRESSED_LZFSE` | 本块 payload 为 Apple LZFSE 压缩 |
| bit 3 | `0x08` | `CHUNK_FLAG_RESUME_SYNC` | 续传对齐块，payload 前 8 字节为 BE `u64 byte_offset`，用于跨通道接力校准 |

#### 5.2.4 `0x36 FileAck` 向后兼容断点续传回应

- **v1.0 兼容定长形式（17 字节）**：`[16B transfer_uuid][1B status]`（`0=ok`, `1=rejected`, `2=checksum_mismatch`）。
- **v1.1 续传协商扩展形式（57 字节，仅当 `status == 0x03`）**：
  ```text
  [0..16]  transfer_uuid     (16B)
  [16]     0x03              (status = ResumeOfferAccepted)
  [17..25] confirmed_offset  (8B, BE u64: 接收端已落盘 .part 的连续有效字节偏移)
  [25..57] partial_sha256    (32B: 接收端对 [0..confirmed_offset) 计算的 SHA-256 摘要)
  ```
  发送端收到 `status == 0x03` 后，校验本地文件 `[0..confirmed_offset)` 的 SHA-256 与 `partial_sha256` 一致，随即从 `confirmed_offset` 继续发送 `FileChunk`（首块置位 `CHUNK_FLAG_RESUME_SYNC`）；若不一致则回退从偏移 `0` 重传。

### 5.3 BLE Bulk GATT 分片封装头与滑动窗口流控协议

由于单条加密 Wire 记录（如 64 KB `FileChunk` 加密后为 `65,574` 字节）远大于单次 BLE ATT 有效负载（最大 `509` 字节），在 `BULK_DOWNLINK` / `BULK_UPLINK` 特征上引入 **8 字节分片封装头（`BLEBulkFragmentHeader`）**：

```text
 0                   1                   2                   3
 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1 2 3 4 5 6 7 8 9 0 1
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
| Ver(4)|Flg(4) | ChannelID (8) |         RecordSeq (16)        |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|         FragIndex (16)        |         FragTotal (16)        |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
|               Fragment Payload (1 .. MTU - 3 - 8 bytes)       |
+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+-+
```

- `Ver`（4 bit）：固定 `0x1`。
- `Flg`（4 bit）：`bit 0` = 首片（`START`），`bit 1` = 末片（`END`），`bit 2` = 请求立即回执（`ACK_REQ`）。
- `ChannelID`（8 bit）：`0x00 = Control (0x10..0x17)`、`0x01 = Clipboard (0x30..0x33)`、`0x02 = File (0x34..0x36)`，允许多逻辑流独立调度、控制消息永不被大文件阻塞。
- `RecordSeq`（16 bit BE）：按 `ChannelID` 递增的加密记录序号，重组完成后交付 `LANRecordFramer` / `LANCryptoSession`。
- `FragIndex` / `FragTotal`（各 16 bit BE）：支持单条加密记录最多拆分为 65,535 片（远超 16 MiB 协议上限）。

**`FLOW_CONTROL` 特征控制帧（固定 6 字节）**：

```text
+------------+--------------+--------------------+--------------------+
| Op (1B)    | ChannelID(1B)| ValueA (2B, BE u16)| ValueB (2B, BE u16)|
+------------+--------------+--------------------+--------------------+
```
- `Op = 0x01 (GRANT_CREDITS)`：`ValueA` = 新增允许发送的分片数（信用窗口），`ValueB` = 保留 `0`。
- `Op = 0x02 (NACK_FRAG)`：`ValueA` = 缺失的 `RecordSeq`，`ValueB` = 起始缺失的 `FragIndex`，触发发送方精准重传而不丢弃整条加密记录。
- `Op = 0x03 (PAUSE_FOR_HID)`：`ValueA` = 暂停毫秒数（如 `40` ms），当鼠标高速移动且 BLE TX 积压时快速让渡空口带宽。

### 5.4 `protocol/test_vectors.json` 黄金向量扩展清单

后续落地 Phase A/B 时，必须在 `protocol/test_vectors.json` 中同步补充并由 `swift test` 与 `cargo test` 双向验证：
1. `endpoint_candidates_v11`：`0x16 EndpointCandidates` JSON 序列化/反序列化及多接口优先级排序校验。
2. `channel_upgrade_v11`：`0x17 ChannelUpgrade`（`Req / Ack / Ready / Teardown`）二进制头部 + JSON 编解码校验。
3. `file_ack_resume_compat`：`0x36 FileAck` 17 字节（v1.0）与 57 字节（v1.1 `status=3` 续传摘要）双格式互解析校验。
4. `ble_bulk_fragment_reassembly`：模拟 `MTU=247` 与 `MTU=517` 下 64 KB 密文记录的 8B 头分片、乱序重排与 `NACK_FRAG` 恢复测试向量。

---

## 六、分阶段实施路线图（Phase A / B / C）与零断网量化验收测试矩阵

### 6.1 分阶段实施路线图

| 阶段 | 核心交付目标 | 涉及模块与关键改造点 | 风险等级与收益 |
| :--- | :--- | :--- | :--- |
| **Phase A：零风险体验跃升** | ① Mac ⇄ iOS 多接口/USB/`.local` + `1.5s` AirDrop 无感回退<br>② Mac ⇄ iOS 纯蓝牙 ASCII/短中文离线剪贴板<br>③ Wire Protocol v1.1 规范与黄金向量就绪 | - `macos/Sources/BTScreenTransfer/LocalTransferServer.swift`：启用 `includePeerToPeer = true`、注册 Bonjour、支持 `fe80::` / USB 网卡入站、暴露 `onPullActivity` 回调<br>- `macos/Sources/BTScreenTransfer/ShortcutProvisioner.swift`：默认使用 `.local` 地址、新增离线 Base64 快捷指令模板<br>- `macos/Sources/btScreenApp/AppViewModel.swift`：实现 `1.5s` Pull Watchdog 自动回退 `shareViaAirDrop` 与跨网状态记忆<br>- `protocol/wire_v1.md` & `protocol/test_vectors.json`：合并 v1.1 帧与测试向量 | **低风险 / 最高立竿见影收益**<br>彻底解决 iPhone 5G 与企业 AP 隔离下无法传文件/剪贴板的问题，且零路由侵入。 |
| **Phase B：Mac ⇄ Windows 离线 BLE Bulk + 跨网 ICE 直连** | ① 引入 `TransferStreamChannel` 统一抽象层<br>② Tier 1 BLE 5.x Custom Bulk GATT（512B MTU + Credit 流控 + HID 抢占保护）<br>③ Tier 2 BLE 带外交换 `0x16` 候选地址 + Thunderbolt Bridge / 跨 VLAN 并发直连<br>④ 截图 WebP 压缩与文件 `LZ4` + 断点续传 | - `macos/Sources/BTScreenCore/`：新增 `TransferStreamChannel` 与 `MultiPathTransferFabric`<br>- `macos/Sources/BTScreenBluetooth/BLEHIDPeripheralTransport.swift`：挂载 `B75C0001` Custom Bulk GATT Service 与 `publishL2CAPChannel`，实现 P0/P1 双优先级发包调度<br>- `macos/Sources/BTScreenLAN/LANWindowsTransport.swift`：支持多接口候选枚举、Happy Eyeballs 并发探测、IPv6 `scope_id` 拨号与续传<br>- `windows/src/`：新增 `ble_bulk_client.rs`（基于已有 `windows 0.58` WinRT GATT）、`transfer_fabric.rs`、`net_candidates.rs`，扩展 `drag_drop.rs` 续传与 `clipboard.rs` WebP 编解码 | **中风险 / 核心架构成型**<br>实现 Mac ⇄ Windows 100% 离线剪贴板与 `<5 MB` 文件直传，打通企业跨 VLAN 与雷电 10 Gbps 直连，全程不碰 Wi-Fi。 |
| **Phase C：离线超大文件瞬态 SCC Wi-Fi Direct + 远期生态扩展** | ① Tier 3 Windows Autonomous GO 瞬态虚拟网卡（SCC 锁信道 + `Metric=9999` + `SkipAsSource=true` + 5s 自动销毁）<br>② macOS 单射频零断网红线守卫与双网卡/离线接入<br>③ 评估可选 iOS App Clip `CBL2CAPChannel` 与跨生态 Wi-Fi Aware (NAN) | - `windows/src/`：新增 `wifi_direct_scc.rs`（`WiFiDirectAdvertisementPublisher` + `WlanQueryInterface` 信道读取 + IP Helper API `SetIpInterfaceEntry` / `SetUnicastIpAddressEntry` 加固 + 崩溃看门狗）<br>- `macos/Sources/BTScreenTransfer/`：新增 `WiFiChannelInspector`（`CoreWLAN` 信道审计与单射频红线守卫）<br>- `macos/Sources/btScreenApp/`：集成跨信道提示 UI 与传输通道实时状态徽章 | **中高风险 / 补齐最后 1% 纯离线大文件场景**<br>严格受零断网红线与自动化路由/信道审计测试矩阵门禁约束。 |

### 6.2 零断网、零抢占量化验收测试矩阵

每次合并 Phase A / B / C 代码前，必须在真实双机环境（Mac + Windows 11 + iPhone）执行以下量化验收矩阵，**任一红线项不达标即一票否决**：

| 验收编号 | 测试场景与网络拓扑 | 执行方法与自动化验证命令 | 强制通过阈值（Pass Criteria） |
| :--- | :--- | :--- | :--- |
| **V-01 外网零断网压测** | Mac 连企业 Wi-Fi，Win 连有线/Wi-Fi，iPhone 开 5G；连续执行剪贴板与 100 MB 文件互传 | 双端并行运行持续探活与长连接：<br>• macOS：`ping -i 0.2 -c 300 1.1.1.1`<br>• Windows：`Test-NetConnection` + `ping -n 300 1.1.1.1` + 持续 HTTPS 下载流 | ① 外网 ICMP 丢包率 **严格 `0.00%`**；<br>② 长连接（SSH / 会议 WebSocket / 企业 VPN）**0 次重连或断流**；<br>③ Tier 1/2/USB 传输期间外网 RTT P99 增量 **`< 5 ms`**；Tier 3 SCC 期间 RTT P99 增量 **`< 15 ms`**。 |
| **V-02 路由表与 DNS 零变异审计** | 涵盖 Tier 1 / Tier 2（含 Thunderbolt 线）/ Tier 3（SCC 瞬态虚拟网卡）/ iPhone USB 充电线全流程 | **macOS**：传输前/中/后分别采集并比对：<br>`netstat -rn > /tmp/rt_before && scutil --dns > /tmp/dns_before`<br>传输中与结束后执行 `diff -u /tmp/rt_before /tmp/rt_during`<br>**Windows（PowerShell）**：<br>`Get-NetRoute -DestinationPrefix 0.0.0.0/0,::/0 \| Format-Table -AutoSize`<br>`Get-DnsClientServerAddress`<br>`Get-NetIPInterface \| Where-Object InterfaceAlias -Like "*Wi-Fi Direct*" \| Select InterfaceAlias,InterfaceMetric,AutomaticMetric` | ① macOS 与 Windows 的 IPv4/IPv6 `default` 路由表项、主出口网卡与 DNS Resolver **0 字节变更**；<br>② Tier 3 虚拟网卡 `InterfaceMetric == 9999`、`AutomaticMetric == False`、`SkipAsSource == True`，且无 `0.0.0.0/0` 或 `::/0` 路由；<br>③ 传输结束 5 秒后虚拟网卡及临时路由项 **100% 清除**。 |
| **V-03 Wi-Fi 信道零抢占检查** | 传输前、满速传输中、结束后各采样 3 次射频状态 | **macOS**：`sudo wdutil info \| grep -E "Channel\|RSSI\|Tx Rate"`<br>**Windows**：`netsh wlan show interfaces \| findstr /R "Channel Receive Transmit Signal"`<br>同时运行局域网 `iperf3` 背景吞吐基线对比 | ① Tier 1 与 Tier 2 全程 **Wi-Fi 信道号、频宽 0 变化**，背景 `iperf3` 吞吐波动 **`< 3%`**；<br>② Tier 3（SCC 模式）Windows 虚拟 GO 信道与主 STA 信道 **完全一致（0 信道跳变）**，无 MCC 50% 级吞吐塌陷；<br>③ 单 Wi-Fi 联网下的 macOS 实测触发红线守卫，**绝不自动断开当前 Wi-Fi**。 |
| **V-04 BLE HID 键鼠抗卡顿压测** | Tier 1 BLE Bulk 满速发送 3 MB 文件（~120 KB/s），同时在 Mac 上连续画圈移动光标 30 秒并输入 200 字符 | 在 `BLEHIDPeripheralTransport` 诊断计数器统计 HID Pointer/Keyboard `updateValue` 发送间隔直方图 | ① HID 报告发送间隔 **P95 `< 20 ms`**、最大单次阻塞 **`< 40 ms`**；<br>② 键盘按键 **0 丢失、0 粘连**（无松手卡键）；<br>③ 停止鼠标移动 100 ms 后 BLE Bulk 吞吐自动回升至基线 95% 以上。 |
| **V-05 跨网与离线六场景端到端矩阵** | ① 企业 AP 隔离 Wi-Fi；② 有线 PC + Wi-Fi Mac 跨 VLAN；③ iPhone 5G + Mac Wi-Fi；④ 100% 飞行模式离线（仅开蓝牙）；⑤ USB4/雷电线与 iPhone USB 充电线；⑥ 传输中拔线/强杀断点续传 | 逐一执行：2 KB 文本粘贴、Retina 截图粘贴、2 MB PDF 传输、50 MB 归档传输，核对接收文件 SHA-256 与落盘路径 | ① 6 大场景 **100% 无需同一 Wi-Fi 且全部成功**；<br>② iPhone 5G / AP 隔离下 `1.5 s`（±200 ms）内自动拉起原生 AirDrop 且原 HTTP Ticket 立刻释放；<br>③ 中途断开重连后 `FileAck(3)` 从 `confirmed_offset` 续传成功，最终文件 SHA-256 100% 匹配。 |
| **V-06 加密与隐私安全红线验收** | 跨网与直连抓包 + 故障注入 + 磁盘日志审计 | ① Wireshark 抓包检视所有 TCP / BLE Bulk 载荷；<br>② 篡改单个 `FileChunk` 1 字节验证校验拒绝；<br>③ 全局检索 macOS Unified Log 与 Windows `%LOCALAPPDATA%\btScreen` 日志文件 | ① 抓包无任何可读剪贴板文本、文件名明文或临时 PSK（除握手首包协议常量外全为 ChaCha20-Poly1305 密文）；<br>② 篡改块触发 `FileAck(2)` 且 `.part` 文件被立即彻底删除；<br>③ 磁盘日志中 **0 条**剪贴板明文、按键明文、PSK 或 `LTK` 泄漏。 |
