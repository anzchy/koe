# GetSeed 录音卡直连工具

自写的 Python 客户端，直连「得到大脑 / GetSeed（GSC10）」AI 录音卡，经 **BLE** 扫描、连接、
（固件 0.2.5 的）认证、列出并下载你自己的录音 —— 不依赖官方 App、不碰云端。

- 机制/协议/0.2.5 认证原理：见 **`原理说明.md`**
- 认证算法实现与自检：见 **`getseed_auth.py`**（`python getseed_auth.py` 跑 self-test）
- 适用固件：**0.1.8（免认证）** 与 **0.2.5**；0.2.7+ 未验证。

> ⚠️ 只操作**你自己拥有、已绑定**的设备和你自己的录音。删除/清空命令不可恢复，本工具默认只读。

---

## 1. 环境准备

```bash
cd ~/Downloads/getseed
python3 -m venv .venv
.venv/bin/pip install bleak pycryptodome
```

- macOS 首次运行会弹蓝牙权限，允许即可。
- 依赖：`bleak`（BLE）、`pycryptodome`（AES 认证）。

## 2. 让卡进入可连状态

卡**连着手机 App 时不广播**，电脑扫不到。先在得到大脑里断开/关掉，或让卡进入待连状态
（**白灯闪烁**），再跑下面的命令。

## 3. 命令一览

| 命令       | 作用                                                |
| -------- | ------------------------------------------------- |
| `scan`   | 扫描附近的 GetSeed 卡（按名字前缀 `Get-` / 厂商 ID `0x544A` 过滤） |
| `info`   | 连接并读设备信息：MTU、设备时间、可用空间、**录音数**                    |
| `list`   | 列出卡上录音（文件名 / 录音时间 / 字节数）                          |
| `pull`   | 下载录音到本地（默认 `~/GetSeed/`）                          |
| `probe`  | 诊断模式：dump 所有原始帧（排障取证用）                            |
| `delete` | 删除单个录音（**需 `--yes`**，不可恢复，谨慎）                     |

### 常用示例

```bash
cd ~/Downloads/getseed

# 扫描
.venv/bin/python getseed.py scan

# 读设备信息（会先自动完成 0.2.5 认证）
.venv/bin/python getseed.py info

# 列出录音
.venv/bin/python getseed.py list
.venv/bin/python getseed.py list --json      # 机器可读

# 下载
.venv/bin/python getseed.py pull --all                 # 全部 → ~/GetSeed/
.venv/bin/python getseed.py pull 2026-12-23-17-30-59.ogg  # 指定文件
.venv/bin/python getseed.py pull --all --out ~/录音备份    # 自定义输出目录

# 诊断（设备无回应时取证）
.venv/bin/python getseed.py probe --json > probe.json

# 删除（危险，需确认）
.venv/bin/python getseed.py delete <文件名> --yes
```

### 通用参数

| 参数                            | 说明                           |
| ----------------------------- | ---------------------------- |
| `--addr <UUID/名字/Get-XXXXXX>` | 指定设备（多卡时）                    |
| `--out <目录>`                  | `pull` 的输出目录（默认 `~/GetSeed`） |
| `--all`                       | `pull` 全部录音                  |
| `--yes`                       | `delete` 的确认标志               |
| `--timeout <秒>`               | 扫描/连接超时（默认 15）               |
| `--json`                      | 结构化输出                        |
| `--auth-key <32hex>`          | 0.2.5 认证密钥（见下）               |

## 4. 固件 0.2.5：认证密钥 auth\_key

0.2.5 的卡在读录音前要过一道 **AES-ECB 挑战-应答认证**（原理见 `原理说明.md` §8）。每台设备一个
**auth\_key（一机一码，云端下发、绑定账号）**。本仓库已内置本机设备 `Get-ACEEAB` 的 key，默认直接可用。

**换别的卡**时，用自己设备的 key（三选一，优先级从高到低）：

```bash
.venv/bin/python getseed.py info --auth-key <你的32位hex>
# 或
export GETSEED_AUTH_KEY=<你的32位hex>
```

怎么拿自己设备的 auth\_key：抓一次 App↔云的请求
`POST /voicenotes/mind/app/v1/devices/auth-key` 的响应 `{"c":{"auth_key":"…"}}`
（抓包方法见 `原理说明.md` §9.1，Flutter 要用 WireGuard 模式）。

## 5. 输出与格式

- 录音保存为 **Ogg/Opus（48kHz 单声道）**，任意播放器可直接播放。
- 默认下到 `~/GetSeed/`，文件名就是卡上的原名（如 `2026-12-23-17-30-59.ogg`）。

## 6. 排障

- **扫不到卡**：卡还连着手机 App（会停止广播）→ 断开 App，让卡白灯闪烁。
- **`abort` / 进程崩溃**：macOS 蓝牙栈（CoreBluetooth/bleak）偶发 SIGABRT，**直接重跑一次**通常就好。
- **`[认证] 失败 ✗`（c3 01 07）**：auth\_key 不是这张卡的 → 用 `--auth-key` 指定正确的。
- **`list` 为空但卡没满**：官方 App 一连上会发 `0x0041` 把**已同步的录音从卡上清掉**，这是
  "同步完卡变空"的正常现象，不是故障；可用空间单位是 **GiB**（空卡 ≈58 GiB 属正常）。
- **找不到 9102 特征**：固件可能改了 GATT 结构（0.2.7+ 未验证）。

## 7. 安全边界

- 本工具**刻意不实现** `0x0041`（清空已传输文件）这个破坏性命令。
- `delete` 必须显式 `--yes`，且不可恢复、无回收站。
- 明文协议下录音零鉴权：物理邻近任何设备都能连上读走 —— 别拿它读别人的卡。

