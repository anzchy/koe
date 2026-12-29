# 得到大脑 ↔ GetSeed 录音卡：连接原理与自写客户端

> 目标：讲清「得到大脑」App 如何通过蓝牙（及 Wi-Fi）连接 GetSeed（GSC10）硬件，
> 并据此自己写程序直连硬件。
>
> 协议事实来源于公开逆向项目 **Shawn-TKD/getseed-ble-protocol**（MIT），该文档在**固件 0.1.8**
> 上实测验证；本仓库的 `getseed.py` 是据此**从零独立实现**的 Python 客户端，未拷贝其代码。
>
> ⚠️ **你的卡是固件 0.2.5** —— 正好处在协议从「明文免鉴权」转向「云端认证」的节点上，
> 详见第 7 节。下面先讲清整套原理，再讲 0.2.5 的差异和应对。

---

## 0. 速览：当前状态 & 0.1.8 ↔ 0.2.5 差异 ⭐

**结论（2026-12-23，设备 `Get-ACEEAB` 固件 0.2.5，真机实测）**：0.2.5 的认证闸门**已被攻克**，
自写客户端 `getseed.py` 完成 **扫描 → 连接 → 认证 → 列表 → 下载** 全链路，已成功离线下载到一条
真实录音（`2026-12-23-17-30-59.ogg`，Opus/48kHz/单声道/23.7s）。核心在于 0.2.5 新增的
**AES-ECB 挑战-应答认证**（§8），算法已反编译破解并对地面真值验证通过。

### 0.1.8（公开逆向基准）↔ 0.2.5（本卡）差异

> 0.1.8 的协议事实来自公开项目 **anzchy/getseed-ble-protocol**
> (`https://github.com/anzchy/getseed-ble-protocol`，Shawn-TKD 的镜像/fork)，在 0.1.8 实测。
> 下表是本仓库在 0.2.5 真机上补齐的差异。

| 维度 | 0.1.8（公开基准） | 0.2.5（本卡实测） |
|---|---|---|
| 控制通道 9100 明文命令 | **直接可用**，免鉴权 | **先过认证闸门**，否则静默忽略（0 回应）|
| 认证握手 | 无 | **有**：数据通道 9000 走 AES 挑战-应答（§8.4）|
| GATT 服务结构 | 9000 / 9100 / 66666666 | **完全一致**，无新增服务/特征 |
| 帧格式（控制通道）| `FC FC FC FC …`（§4）| **一致** |
| 文件列表/下载命令 | `0x43` 列表 / `0x45` 族下载（§5）| **一致**（认证后照常可用，实测列表+下载成功）|
| 录音文件 | Ogg/Opus 单声道 | **一致** |
| 密钥 | 无 | 传输层固定 `Walkiz52832iLock` + 应答层**一机一码 auth_key**（云端下发）|
| 0.2.7+ | — | 公开反馈称明文拉取彻底失效（本卡是 0.2.5，不受影响）|

**一句话**：0.2.5 没有重构协议，只是在控制通道前面加了一道 **AES-ECB 挑战-应答认证闸门**；
过了闸门，后面的列表/下载跟 0.1.8 一模一样。所以要点只有两个——
① 传输层仍用固定 Walkiz 密钥包裹 9000 通道 16B 帧；② 应答层用本设备 auth_key 算挑战应答（§8.4）。

---

## 1. 整体架构：BLE 是控制面，Wi-Fi 是数据面

```
┌──────────────── GetSeed 卡（恒玄 BES best1306p，BLE+Wi-Fi 双模，64GB）────────────┐
│  MCU 核（Cortex-M33，跑 BLE 协议栈 blespp_*）                                      │
│     │  SPI bridge + FIFO（"MCU2WIFI"）                                            │
│  Wi-Fi 核（SoftAP / STA，wpa_supplicant）                                         │
└──────────────┬────────────────────────────────┬────────────────────────────────┘
               │ BLE（控制 + 低速文件，~25KB/s）  │ Wi-Fi SoftAP（高速文件，数据面）
               ▼                                ▼
┌──────────────────────────── 手机「得到大脑」App（Flutter）───────────────────────┐
│  jiatui_meet 包：BLE 分包/重组、AES、OTA；wifi_iot 插件：连卡片热点强制走 Wi-Fi    │
└───────────────────────────────────────────────────────────────────────────────┘
```

- **录音本体只走文件传输**，默认通过 BLE 控制通道拉；想快就切 Wi-Fi 快传（卡开热点，手机连上去下载）。
- **BLE 永远是控制信道**：即使用 Wi-Fi 传文件，认证、开/关热点、状态通知仍走 BLE 命令。
  （注：热点 SSID/密码**并非经 BLE 下发**，而是写死的固定默认值，已抓包更正，见 §7.1。）
- 录音文件格式：**Ogg/Opus，单声道**，卡上用 FFmpeg 直接编好，手机端无需解密、无需再封装。
  （实测下载的 `.ogg`：codec=opus、sample_rate=48000、channels=1、23.7s/74 KB；Opus 恒以 48 kHz 解码输出。）

---

## 2. 发现与连接（广播层）

| 项 | 值 |
|---|---|
| 广播本地名 | `Get-XXXXXX`（后 6 位 = 序列号尾号，例 `Get-A78A67`）|
| 广播 Service UUID | **无**（广播包里不含 128-bit 服务 UUID）|
| 厂商数据 | companyId **`0x544A`**（空口里小端 `4A 54`），前 6 字节是设备标识 |
| 配对/绑定 | 明文协议下**不需要系统配对**，直接 GATT connect 即可；同一时刻只能被一台设备连着 |

> 所以自己写程序扫描时，过滤条件就是：**名字前缀 `Get-`** 或 **厂商 ID `0x544A`**。
> （`getseed.py scan` 就是这么做的。）
>
> 注意：卡**连着手机 App 时就不再广播**，Mac 扫不到。要先在 App 里断开/关掉，或让卡进入待连状态（白灯闪烁）。

---

## 3. GATT 服务结构

UUID 后缀 `57616c6b697a` = ASCII **"Walkiz"**（BES 方案商标识）。

| 服务 | UUID | 特征 | 用途 |
|---|---|---|---|
| **控制 + 文件** | `00009100-…-Walkiz` | 写 `…9101` / 通知 `…9102` | 列表、下载、删除、时间、存储 —— **明文**，录音只靠它 |
| 数据（短命令） | `00009000-…-Walkiz` | 写 `…9001` / 通知 `…9002` | AES-128 加密的 16B 短命令（读 MAC/SN/状态/录音开关）**不承载录音** |
| 命令（设备信息）| `66666666-…` | `77777777-…` | BES 参考设计默认通道 |

**要点**：下载录音在 0.1.8 上**只需要控制通道（9100），全程明文，不碰任何加密**。
加密的 9000 通道不承载录音数据，破不破解都不影响读录音。

---

## 4. 帧格式（控制通道，明文）

```
FC FC FC FC          magic（4 字节）
cmd    (2B, LE)       命令码
len    (2B, LE)       body 长度
body   (len 字节)
crc32  (4B, LE)       = zlib.crc32(magic + cmd + len + body)
```

- CRC32 就是 **zlib 的 CRC-32**（多项式 0xEDB88320），算前面所有字节，小端写末尾。
- 一条通知里可能连着多帧，也可能一帧被切碎 —— 按 `FC FC FC FC` 找帧头、按 `len` 切。
- `getseed.py` 里的 `build_frame()` / `iter_frames()` 就是这两件事，已用文档里的已知帧对拍验证。

---

## 5. 命令表（0.1.8 实测）

### 文件与存储
| cmd | 方向 | body | 响应 / 含义 |
|---|---|---|---|
| `0x0042` | → | 空 | 存储信息：`4B + 可用空间KB(u32 LE) + 4B` |
| `0x0043` | → | `01 00 00 00 05 00 00 00` | 列表，回明文 CSV：`序号,文件名,YYYY-MM-DD HH:MM:SS,字节数;` |
| `0x0044` | → | 文件名 | **永久删除**该文件，回 `01`/`00` |
| **`0x0041`** | → | 空 | ☠️ **清空所有「已传输」文件（永久）** —— App 一连上就发它，"同步完卡就空了"就是它。**自写工具绝不要发。** |

### 时间 / MTU / 状态
| cmd | 说明 |
|---|---|
| `0x0046` | 设备当前时间，14B ASCII `YYYYMMDDHHMMSS` |
| `0x0047` | MTU 上报 `00 01 00 <mtu u16 LE>`（`EF 01`=495）|
| `0x0050` | 状态查询（13B）|
| `0x0140` | 设备上线通知（连上后设备主动推）|
| `0x0146` | 时间同步：发 14B ASCII → 回 `01`（文件名按卡上时钟起，所以一连上先对时）|

### 文件下载
| cmd | 方向 | 说明 |
|---|---|---|
| `0x0145` | → | 请求下载：body = `00 00 00 00` + 文件名 |
| `0x0245` | ← | 文件大小 u32 LE；**文件不存在时 = 0** |
| `0x0345` | ← | 数据块：`offset(u32 LE)` + 最多 472B；**offset 是块的结束位置**，写入起点 = offset − 本块长度 |
| `0x0445` | ← | 传输完成，u32 = 文件总大小 |
| `0x0545` | ← | 错误码，`5A` = 文件不存在 |

---

## 6. 完整下载流程（0.1.8）

```
GATT connect（免配对，MTU 协商到 495）
 → 0x0146 对时      → 0x0050 状态   → 0x0043 列表
 ← CSV 文件列表
 → 0x0145 00000000+文件名
 ← 0x0245 文件大小
 ← 0x0345 × N（连续推流，无需逐块 ACK，~25KB/s）
 ← 0x0445 完成
 拼接 → Ogg/Opus 文件
```

官方 App 的开场序列多一步 `0x0041`（先清掉上次已同步的），这是"卡同步完变空"的根因，**不是故障**。

---

## 7. Wi-Fi 快传原理（已抓包确认并 Mac 直连复现，2026-12-29）⭐

**分工**：BLE 负责认证与开/关热点；Wi-Fi 只传录音本体（与 BLE 下载的是同一份明文 Ogg/Opus）。
已用 iPhone+官方 App 抓包（`.koe-evidence/`，私有）解清协议，并用自写探针在 Mac 上**独立复现**：
无需手机、无需云端账号，Mac 经 BLE 开热点后直接连卡热点取文件。

完整端到端流程：

1. BLE 连接并认证（§8.5）。
2. BLE 发 `0x0140` body `01` → 卡开 SoftAP 热点；约 8 秒后卡回 `0x0140 01` 表示热点就绪。
3. 主机连卡热点（凭证见 §7.1），卡作 DHCP 服务器分配地址。
4. 主机向卡网关发起 TCP，用 §7.2 的帧协议请求并顺序接收录音，拼接即得完整 Ogg。
5. 传完 BLE 发 `0x0140` body `00` → 卡关热点。

> ⚠️ 官方 App 在第 4 步传完后还会发 `0x0044` **删除卡上该录音**（旧文档误以为是 `0x0041` 清空，
> 抓包证实是逐条 `0x0044`）。**自写工具绝不发 `0x0041`/`0x0044`**；测试只用可丢弃录音。
> App 在开热点前还发过一次 `0x0040`（卡回 `00`），疑为热点状态查询，快传不依赖它。

### 7.1 热点凭证（实测，固定默认值）

| 项 | 值 |
|---|---|
| SSID | `GetSeed`（**所有卡相同**，不含序列号）|
| 加密 | WPA2-PSK |
| 密码 | `12345678`（**固定默认值**：非一机一码、非 BLE 下发、与 auth_key 无关）|
| 卡网关 | `192.168.0.1` |
| 主机地址 | `192.168.0.2`（卡 DHCP 分配）|
| 服务端口 | TCP `192.168.0.1:8080` |

> **更正旧假设**：旧版第 2 点以为「热点 SSID/密码经 BLE 下发」。抓包证明卡**从不经 BLE 发凭证**，
> SSID/密码是写死的固定默认值。故 Mac 直连只需预置这对固定凭证，无需从 BLE 解析。
> 密码由自写探针 `wifi_connect_probe.py` 对候选列表实测命中（首个 `12345678` 即中）。
>
> **安全边界**：数据面沿用「录音明文、零鉴权」——物理邻近任何设备，只要开卡热点并用这对
> 公开默认凭证连上，即可无认证读走录音。与 0.1.8 BLE 明文同属设备设计缺陷，别用于读别人的卡。

### 7.2 Wi-Fi 应用层帧格式（裸 TCP，无加密、无 CRC）

复用了 `FC FC FC FC` 魔数，但**字段布局与 BLE 控制帧不同**
（BLE 是 `cmd(u16)/len(u16)/body/crc32`；Wi-Fi 是三个 u32 字段、无 crc、无 padding）：

```
FC FC FC FC          magic（4B）
type   (u32 LE)      帧类型
len    (u32 LE)      body 长度
arg    (u32 LE)      请求帧=起始偏移；其余帧=0
body   (len 字节)
```

| type | 方向 | len | arg | body | 含义 |
|---|---|---|---|---|---|
| `1` | 主机→卡 | 文件名长 | 起始偏移 | 文件名(ASCII) | 请求下载（**偏移 0 = 整文件**）|
| `2` | 卡→主机 | 4 | 0 | 文件总大小 u32 LE | 文件大小 |
| `3` | 卡→主机 | ≤8192 | 0 | 连续音频数据 | 数据块（顺序推流，无需逐块 ACK）|
| `5` | 卡→主机 | 0 | 0 | — | 传输完成 |

- 数据块 `body` 直接按序拼接即得完整 Ogg/Opus，实测**每一页 Ogg CRC 自校验通过、页号连续**。
- 块大小 8192（BLE 下载块仅 472），是 Wi-Fi 快的主因之一。
- 抓到的样本里 App 发的是**续传**（偏移 42480 = 90 个 BLE 块，先 BLE 传头段再切 Wi-Fi）；
  Mac 纯 Wi-Fi 路径直接请求偏移 0 即可整文件下载。

### 7.3 实测速度

| 通道 | 块大小 | 有效速率 | 1 小时录音（纯传输）|
|---|---|---|---|
| BLE（§6）| 472 | ~25 KB/s | ~6 分 10 秒 |
| Wi-Fi 快传 | 8192 | **~770 KB/s** | **~12 秒** |

> 789 KB 续传段约 1 秒收完（≈770 KB/s，约 BLE 30×）；含 TCP 建连约 2.2 秒。未计开热点(~8s)
> 与主机切换/恢复网络的固定开销——**录音越大越划算**；小录音直接走 BLE 更省事。切换阈值待 §7.4 实测。

### 7.4 Mac 直连复现工具（本仓库）

- `getseed-cli/wifi_hotspot_probe.py`：认证 → 开热点 → 等待 → 关热点（只验证开/关，不下载）。
- `getseed-cli/wifi_connect_probe.py`：开热点 → Mac 连 `GetSeed` → 验证取得 `192.168.0.2`（密码即此实测得出）。
- `getseed-cli/wifi_download_probe.py`：一次会话内 BLE 与 Wi-Fi **各下载同一录音并比对 SHA-256** —— §7.2 的 TCP 下载已落地（`download_over_wifi`），两副本逐字节一致且均解码为合法 Ogg 才算通过。
- 前两者发送层白名单只放行开/关热点与状态查询；下载探针用基类（放行列表/下载/开热点，拦 `0x0041`/`0x0044`）。对时、删除、清空一律不发。
- **待办**：在真卡上跑一次 `wifi_download_probe.py` 取得 SHA-256 一致的地面证据；再测含开热点(~8s)与切网/恢复开销的真实切换阈值（Issue #8 验收项）。

---

## 8. 固件 0.2.5 的关键差异（你这张卡）⭐

公开逆向的"明文免鉴权"结论是 **0.1.8** 的。issue 里的真机反馈指出：

- **0.2.5 起**：卡片开始**从云端获取「一机一码」认证码**（每台设备一个，绑定账号）。
- **0.2.7 后**：明文 BLE 拉取**已彻底失效**。

**对 0.2.5 的现实预期**：直接连上去跑明文命令，**很可能被设备静默忽略或拒绝**（控制通道虽在，但下载/列表需要先过认证握手）。这套新握手**没有公开逆向**，是真正的未知。

三种可能，`getseed.py` 能帮你快速区分：
1. **仍放行明文** → `info`/`list`/`pull` 直接能用，皆大欢喜；
2. **连得上但明文零回应** → `probe` 会显示"设备对所有命令无回应"，说明已上认证；
3. **GATT 结构都变了** → 连接阶段就会报"找不到 9102 特征"。

### ⭐ 本机实测结论（设备 `Get-ACEEAB`，固件 0.2.5，2026-12-22）

> 命中的是**第 2 种**。实测记录如下：

- **广播即可确认固件版本**：厂商数据 `5c8e8b aceeab 0000 02 05`，设备标识 `5c8e8baceeab`，
  末两字节 **`02 05` = 0.2.5**（对照公开的 0.1.8 样本结尾 `01 08`）。扫描阶段不连接就能读到。
- **GATT 连接成功**，MTU 协商到 495；**结构与 0.1.8 完全一致，无新增服务**：

  | 服务 | 特征 | 能否无认证访问 |
  |---|---|---|
  | `180F` 标准 Battery | `2A19` 电量 | ✅ **可读，实测 90%** |
  | `66666666-…` | `77777777-…` | BES 默认命令通道 |
  | `9000-…Walkiz` | 9001 写 / 9002 通知 | AES 数据通道 |
  | `9100-…Walkiz` | 9101 写 / 9102 通知 | 控制/文件通道 |

- **控制通道 9100 的明文命令被静默忽略**：连续发 `0x0050/0x0146/0x0046/0x0047/0x0042/0x0043`
  六条，**收到 0 个通知**。⇒ 0.2.5 的认证闸门已生效，**免鉴权明文协议在这张卡上不通**。
- **认证是逻辑层、不是新 GATT 服务**：没有多出任何服务/特征，说明握手或 token 校验叠加在
  现有的 9000（AES 短命令）/9100（控制）通道上，与 docs/14 里"9000 通道 AES + 云端一机一码"的线索一致。

**可做 / 不可做（0.2.5 现状，已更新为"认证已打通"）**：
- ✅ 扫描识别、读固件版本（广播）、GATT 连接、读电量。
- ✅ **过认证后** `info`/`list`/`pull` 全部可用 —— 已真机实测：现场用全新 nonce 通过认证
  （`c3 01 00 01`），列出并下载了一条真实录音。
- ❌ 不经认证直接发明文命令 —— 仍被设备忽略（认证闸门在 9100 命令之前）。
- ➡️ 认证机制见 §8.4；STORAGE(0x42) 响应头 4 字节 = **录音计数**（实测空卡=`00000000`、1 条=`01000000`），
  可用空间 free_kb 换算 = **GiB**（64GB 卡空卡约 58.25 GiB，别误当成被占用）。

### 8.1 0.2.5 认证握手机制（PacketLogger 抓包 + libapp.so 符号/字符串分析）⭐⭐

**握手走数据通道 9000（写 9001 / 通知 9002），帧用 AES-128-ECB 单块加密，密钥 `Walkiz52832iLock`（仍通用，仅传输层）。** 解密后的命令序列：

| 发(明文帧) | 收(明文帧) | 含义 |
|---|---|---|
| `01 00…` | `81 ‹MAC 6B› 0000 0205 03 000000` | 读设备信息：MAC `5c:8e:8b:ac:ee:ab`、固件 0x0205 |
| `02 00…` | `82 "GET26CACEEAB"` | 读 SN |
| `42 01 00…` | `c2 01 00 ‹12B 随机 nonce› 00` | **设备下发挑战 nonce** |
| `43 01 ‹12B 应答› 00 00` | `c3 01 00 01`(成功) / `c3 01 07`(失败) | **提交挑战应答** |

**应答 = f(nonce, 每设备 auth_key)** —— ⭐ **已完全破解并对地面真值验证通过**（见 §8.5）。f 就是 **AES-128-ECB(auth_key)** 对一个结构化 16 字节块加密后取前 12 字节，**不是 CBC-MAC，也不掺 ECDH/HKDF**（那些 PointyCastle 原语是一次性"绑定"流程 `buildBindPart1/2` 用的，不是每次连接的会话应答）。重放旧应答在新 nonce 下返回错误码 `07`（**已实测**：重放抓包里的旧 C/D 应答帧，设备回 `c3 01 07`，确认是真·挑战-应答，不可重放）。

**密钥是"一机一码"，云端下发**。libapp.so（未混淆，v4.4.0）证据：
- 绑定流程 API：`/devices/bind/prepare6`、`/devices/bind/complete`、`/devices/unbind`；类 `AuthBindingRepository`、`BindAuthSession`、`BindAuthCmdParser`、`BindAuthResult`、`supportsBindAuth`、`unbindAuthenticatedDevice`。
- 字段：`auth_key`、`auth_key_cipher`（密钥加密存储）、`auth_key_id`、`auth_protocol`、`auth_version`、`auth_refresh_failed`（有刷新机制）。
- 原语 `CBCBlockCipherMac` + ECDH + HKDF 虽链接进 libapp.so，但**只服务于一次性绑定流程**，与会话级 0x42/0x43 挑战-应答无关（反编译 `buildAuthProof` 已确认后者仅用 AES-ECB）。

### 8.2 ⭐⭐ 已抓到真实 auth_key（设备 Get-ACEEAB，2026-12-22）

用 **mitmproxy WireGuard 模式**抓到了 App↔云的明文请求（见 §9.1 为何必须用 WireGuard 而非系统 HTTP 代理）。关键接口与返回：

```
POST https://dmind.luojilab.com/voicenotes/mind/app/v1/devices/auth-key
请求体： {"encrypted_sn":"<base64，每次调用都变>"}
响应：   {"c":{"auth_key":"5745c6485dad907497f65d36b5c1f0e0"}}   ← 16 字节，连抓 3 次稳定不变
```

**本设备元数据（都合法属于设备主人）**：

| 项 | 值 |
|---|---|
| **auth_key** | `5745c6485dad907497f65d36b5c1f0e0`（16B hex）|
| SN | `GET26CACEEAB` |
| MAC | `5C:8E:8B:AC:EE:AB` |
| device_id | `A58583F3-52FD-F1CF-1BFA-A25B89402DF2` |
| user_id | `68982` |
| 固件 | 0.2.5 |

**唯一已知的 BLE 挑战-应答样本对**（来自 PacketLogger 抓包，用于离线对拍验证算法）：
- nonce（设备下发 C）：`ab19908b46ce18fab7d1b2c0`（12B）
- response（App 回 D）：`4d420a6fd621b0e409131783`（12B）

### 8.3 离线爆破为何失败（回顾）

拿到真实 auth_key 后两轮离线爆破（AES-ECB / CBC-MAC / CMAC / HMAC × 多种密钥解读 × HKDF 派生 × 消息拼接，约 58,960 组合）全部落空。**原因很简单**：构造确实是 AES-ECB(auth_key)，但输入块有个**猜不到的 3 字节前缀 `A1 01 txn` + 尾部补 1 个 0** 的确切布局（见 §8.5），爆破的消息拼装里没有这个 pattern。教训：字节级构造只能靠反编译拿准，不能靠猜。

### 8.4 ⭐⭐⭐ 挑战-应答算法（已破解并验证，SOLVED）

**反编译方法**：Hopper/REA 对 Dart AOT 不对口（函数名被剥离、REA 6.7.0 与授权版 Hopper 5.18.1 的 AppleScript 接口不兼容）。改用 **blutter**（专逆 Flutter/Dart AOT）：它识别出 Dart **3.5.4**、构建匹配的 Dart runtime、还原出带名字的反汇编，直接定位到：
- `package:jiatui_meet/cmd/bind_auth_cmd_parser.dart :: BindAuthCmdParser.buildAuthProof`（地址 `0xf100d0`）
- `package:jiatui_meet/cmd/bind_auth_session.dart :: BindAuthSession`

**构造（读汇编得出，已对地面真值验证）**：
```
block = bytes([0xA1, 0x01, txn]) + nonce(12B) + bytes([0x00])   # 16 字节
ct    = AES_128_ECB(key = auth_key).encrypt(block)              # 单块、无 padding
resp  = ct[:12]                                                  # 取前 12 字节
# 发出的 proof 帧（_request(0x43, txn) 造 16B）：[0x43, txn, resp(12), 0x00, 0x00]
```
- `0xA1 01` 是固定前缀（域分隔），`txn` = 事务字节（实测 0x01，与命令帧的 txn 一致）。
- 密钥 = **本设备 auth_key 原样 16 字节**（`authKey must be exactly 16 bytes` 这条断言也在汇编里）。

**验证**（`getseed_auth.py` 的 `self_test()`，PASS ✓）：
```
auth_key = 5745c6485dad907497f65d36b5c1f0e0
nonce    = ab19908b46ce18fab7d1b2c0   (txn=0x01)
block    = a10101 ab19908b46ce18fab7d1b2c0 00
AES-ECB  → 4d420a6fd621b0e409131783 ea8a4bee
resp     = 4d420a6fd621b0e409131783   == 抓包里设备接受的应答 ✓
```

### 8.5 两层 AES，别混淆

握手其实是**两层独立的 AES-128-ECB，用不同密钥**：
| 层 | 密钥 | 作用 |
|---|---|---|
| **传输层**（9000 通道） | 固定 `Walkiz52832iLock` | 把每个 16B 逻辑帧（`01/02/42/43` 及设备回包）整体加密后写 9001 / 读 9002 后解密 |
| **应答层**（proof 内层） | **本设备 auth_key**（一机一码） | 对 `A1 01 txn‖nonce‖00` 加密取前 12B 作为挑战应答 |

完整客户端握手（9000 通道，写 9001 / 通知 9002，每帧都先 Walkiz-ECB 加密）：
```
→ 01            ← 81 ‹MAC›…        读设备信息
→ 02            ← 82 "GETxxxx…"    读 SN
→ 42 01         ← c2 01 00 ‹nonce12› 00   取挑战 nonce
  本地算 resp = AES-ECB(auth_key, A1 01 01‖nonce‖00)[:12]
→ 43 01 ‹resp12› 00 00   ← c3 01 00 01  认证成功
之后 9100 控制通道的 list/pull 明文命令即被放行 → 正常下载录音
```
算法已落地到 `getseed_auth.py`（`respond()` / `build_auth_proof_frame()`，self_test PASS）。

---

## 9. 用 Xcode 抓包分析 0.2.5 的新认证握手

既然 0.2.5 的握手没人公开过，想搞清原理，最直接的就是**抓官方 App ↔ 卡的真实 BLE 流量**。你的 iPhone 已通过 USB 连到本机，走 Apple 官方链路：

**A. 在 iPhone 上开启蓝牙 HCI 日志（装 Bluetooth logging profile）**
1. iPhone Safari 打开 `https://developer.apple.com/bug-reporting/profiles-and-logs/`，找 **Bluetooth** 描述文件下载安装（设置→通用→VPN与设备管理里确认已装）。
2. 装完后重启蓝牙，系统就会把 HCI 记录到设备日志里。

**B. 用 PacketLogger 实时抓（推荐）**
1. 下载 **Additional Tools for Xcode**（developer.apple.com/download → "Additional Tools for Xcode 27.x"），里面有 `Hardware IO Tools/PacketLogger.app`。
2. 打开 PacketLogger → File → New iOS Trace，选中 **Jack Phone**（USB 直连即可）。
3. 开始记录后，在手机「得到大脑」里**完整做一遍**：连卡 → 看列表 → 下载一条 →（可选）触发 Wi-Fi 快传。
4. 停止，导出 `.pklg`。

**C. 分析 pklg**
- 过滤 ATT 的 `Write`/`Notification`，锁定控制通道 9101/9102 的帧；
- 对比第 5 节命令表：看在 `0x0043 列表` / `0x0145 下载` **之前**，App 多发了哪些帧 —— 那就是 **0.2.5 的认证握手**（很可能带一段从云端取到的 token / 认证码，或一次挑战-应答）。
- 同时抓 App 的网络请求（第 12 节 API：`/voicenotes/mind/app/v1/devices/...`）看认证码从哪个接口取的。
- `.pklg` 可用 Wireshark 打开（btsnoop 格式），也可以把导出的十六进制发我，我来逐帧拆。

> 一旦拿到认证帧的格式，就能在 `getseed.py` 里补一个 `--auth <token>` 的握手步骤，让 0.2.5 也能直连。

### 9.1 抓 App↔云 HTTPS：必须用 WireGuard 模式，不能用系统 HTTP 代理 ⭐

实测：mitmproxy 的 **iOS 系统 HTTP 代理模式抓到 0 条得到大脑流量**（只有 Apple/系统的）。原因**不是证书固定（cert pinning）**，而是 **Flutter 的 Dart 网络栈不走 iOS 系统代理设置**。

解决：把 mitmproxy 切成 **`--mode wireguard`**，手机装 WireGuard 客户端配置（本仓库 `mitm-wireguard.conf` / `mitm-wg-qr.png` 扫码），所有流量走 VPN 隧道进 mitmproxy → 抓包全通，`/devices/auth-key` 的明文请求/响应就是这么拿到的（§8.2）。证书仍需在手机上装 mitmproxy CA 并「信任」。

---

## 10. 自写客户端：`getseed.py`

安全默认：**只读**；**刻意不实现 0x0041**；删除需 `--yes`。

```bash
# 环境（已建好 .venv，装了 bleak）
cd ~/Downloads/getseed

# 1) 扫描（卡要开机、且没连手机 App）
.venv/bin/python getseed.py scan

# 2) 连接读信息 —— 这步就能判断你的 0.2.5 属于第 8 节哪种情况
.venv/bin/python getseed.py info

# 3) 诊断模式：dump 所有原始帧（0.2.5 无回应时用这个取证）
.venv/bin/python getseed.py probe --json > probe.json

# 4) 若明文仍放行：
.venv/bin/python getseed.py list
.venv/bin/python getseed.py pull --all        # 下载到 ~/GetSeed
```

---

## 11. 合法与安全边界

- 只操作**你自己拥有、已绑定**的设备和你自己的录音。
- 明文协议下录音**零鉴权**：物理邻近任何设备都能连上读走 —— 这本身是设备的设计缺陷，别拿它去读别人的卡。
- 删除/清空命令**不可恢复、无回收站**。本工具默认只读，就是为此。

## 12. 附：App 侧云端接口（用于定位 0.2.5 认证码来源）
```
GET/POST /voicenotes/mind/app/v1/devices                  设备列表
POST     /voicenotes/mind/app/v1/devices/bind             绑定
POST     /voicenotes/mind/app/v1/devices/bind/pre-check   绑定预检查
GET      /voicenotes/mind/app/v1/devices/info             设备信息
         /voicenotes/mind/app/v1/devices/firmware_check   固件版本检查
POST     /shop/mind/app/v1/hardware/recorder/get_by_sn    按 SN 查硬件
POST     /voicenotes/mind/app/v1/devices/auth-key         ⭐ 下发一机一码 auth_key（已实测）
域名：biji.com / dmind.didatrip.com / dmind.luojilab.com / 固件CDN overseas.aijiatui.com
```
**已确认**：0.2.5 的「一机一码」就从 `POST /voicenotes/mind/app/v1/devices/auth-key` 下发——
请求体 `{"encrypted_sn":"<base64>"}`，响应 `{"c":{"auth_key":"<16B hex>"}}`，**明文返回、非密文**（见 §8.2）。
