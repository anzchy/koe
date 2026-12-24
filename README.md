# GetSeed 录音卡直连工具

通过 Mac 蓝牙连接本人已绑定的 GetSeed（GSC10），查看录音清单并下载到本机。当前仓库包含 Python 命令行工具、P0 验证程序和 [koe macOS 交互原型](docs/design/prototypes/user-journey.html)。

| 目的 | 入口 | 适用范围 |
| --- | --- | --- |
| 不连卡检查接收逻辑 | [离线测试](#offline) | 合成样本，无需设备或密钥 |
| 扫描、查看信息、列出或下载录音 | [普通 CLI](getseed-cli/getseed.py) | 连接前需备好密钥。清单只请求第 1–5 条，需独立知道总数 |
| 总数未知、超过 5 条，或需避免对时 | [P0 只读清单程序](getseed-cli/p0_readonly.py) | 固件 0.2.5 的专用验证入口，独立读取计数，分段核对清单，禁止下载和对时 |

> **连接前先确认影响。** 普通 CLI 的 `info`、`list`、`pull` 和 `probe` 会向卡写入本机时间。删除和清空命令已在发送层阻断。旧帮助中仍可看到 `delete`，传入 `--yes` 也不能删除录音。请勿用它测试设备。
>
> 据使用者观察，录音同步到「得到大脑」App 后卡内就会清空，App 随后再上传云端。测试前先核实重要录音已有独立备份，并断开手机与录音卡的连接，防止自动同步。

## 1. 环境准备

```bash
# 在本仓库内执行，先切换到仓库根目录
cd "$(git rev-parse --show-toplevel)"

# 已有 .venv 时直接复用
if [ ! -d .venv ]; then
  python3 -m venv .venv
fi

if .venv/bin/python -m pip --version >/dev/null 2>&1; then
  .venv/bin/python -m pip install bleak pycryptodome
else
  # uv 创建的环境可能未安装 pip
  uv pip install --python .venv/bin/python bleak pycryptodome
fi
```

在 Mac 上运行。保持录音卡已停止录音、白灯闪烁，打开 Mac 蓝牙。首次使用时允许相应应用访问蓝牙。若终端宿主因缺少蓝牙用途声明而退出，请先看 [Mac 蓝牙权限与只读验证记录](docs/validation/2026-12-24-koe-p0-list.md)。

## 2. 扫描与凭证

从仓库根目录执行。扫描无需密钥，输出可能包含设备标识，勿公开粘贴。

```bash
cd "$(git rev-parse --show-toplevel)"
.venv/bin/python getseed-cli/getseed.py scan
```

除独立扫描命令外，CLI 和 P0 应用均须在扫描前通过本机显式环境变量 `GETSEED_AUTH_KEY` 提供这张卡对应的 32 个十六进制字符；缺失或无效立即失败。当前入口不从旧客户端源码读取凭证，不自动加载 `.env`，也不把凭证写入应用包。CLI 已移除内置设备密钥及 `--auth-key` 参数。不要把真实密钥写入源码、命令历史、日志或工单；原生应用的运行进程也必须显式获得该环境变量，不能假定 Finder 已继承终端配置。认证响应的长度、事务、状态及保留字节校验失败时会断开，普通 CLI 不会继续对时、查询或下载。认证算法未改变，模块见 [getseed_auth.py](getseed-cli/getseed_auth.py)，协议背景见 [原理说明](docs/research/getseed-2.5.1原理说明.md)。本轮实卡证据仅覆盖历史执行版本的 0.2.5 行为。

## 3. 普通 CLI 用法

**仅在独立确认卡上录音总数不超过 5 条时使用以下示例。** `info`、`list`、`pull` 都需要 `--expected-count`，即使只下载一个指定文件也会先核对整份清单。这个参数不能用来指定页大小。若已知有 8 条，填写 8 会因首批只有 5 条而失败。填写 5 会把不完整的清单误当成完整结果。

以下示例假设卡上恰有 3 条。将 `count` 改为独立核对的实际总数，将 `addr` 改为本机扫描结果中本人录音卡的地址。批量下载会逐条重连，应显式传入同一个地址。

```bash
cd "$(git rev-parse --show-toplevel)"
count=3
addr='替换为扫描得到的本机设备地址'
.venv/bin/python getseed-cli/getseed.py info --addr "$addr" --expected-count "$count"
.venv/bin/python getseed-cli/getseed.py list --addr "$addr" --expected-count "$count"
.venv/bin/python getseed-cli/getseed.py list --addr "$addr" --expected-count "$count" --json
```

按需选择单条或全部下载。单条下载时，把 `name` 换成已核实清单中的原文件名。

```bash
name='替换为清单中的录音文件名.ogg'
.venv/bin/python getseed-cli/getseed.py pull "$name" --addr "$addr" --expected-count "$count" --json

# 下载全部，指定本机目录
.venv/bin/python getseed-cli/getseed.py pull --all --addr "$addr" --expected-count "$count" --out "$HOME/录音备份" --json
```

- 默认目录为 `~/GetSeed/`。校验通过后以 UUID 命名，写入临时文件后原子改名为 `.ogg`。正常完成时，`--json` 输出原名、本机路径、字节数和时长。
- 批量任务中途失败时，已有副本可能已保存，但不会输出完整的 JSON 汇总。先检查输出目录和本机日志，避免重复下载。
- `--timeout` 设置扫描超时秒数，默认 15 秒。列表超时或计数不符不能判定空卡。
- `probe` 会连接设备、对时并输出诊断信息。原始帧和设备信息可能含敏感数据，请勿提交到仓库。

## 4. P0 验证范围

[P0 分段读取](getseed-cli/p0_pages.py) 在本次 8 条录音实测中，用两个独立连接分别请求第 1–5 条、第 6–8 条，合并后与设备计数一致。普通 CLI 尚未接入这套分页流程。三个专用构建器校验源码工作树与目标配置，不限定分支名，支持改名分支、detached HEAD 和 master；依赖当前 Python 虚拟环境或仓库根目录的 `.venv`。构建与运行分开，读取清单不代表已授权下载。

每次构建均生成新的私有临时目录，可用 `--build-parent` 指定父目录；应用和结果路径以本次构建回执中的 `app`、`result` 为准，不覆盖旧应用或实测结果。单条与批量构建器都必须显式传入 `--baseline`，取本次只读运行输出的 `result` 路径并确认其清单已核实，不能默认复用旧固定目录。目标和真人停录确认、一次性发送标记及其他下载门槛保持独立校验。

原生入口在任何结果写入或初始化失败前先保存旧结果的独立副本，并透传 Python 业务退出码；`BLOCKED` 为非零。下载后清单前后及断开时出现迟到传输帧或下载错误，本次验证失败并停止后续下载，已验收落盘的本地副本保留，可按已有流程只读核对留存，不能重发。上述修复仅有离线回归，未重跑实卡。

- [清单窗口验证](docs/validation/2026-12-24-koe-p0-range-list.md)
- [单条下载与留存](docs/validation/2026-12-24-koe-p0-single-recording.md)
- [三条批量下载与留存](docs/validation/2026-12-24-koe-p0-three-recordings.md)

本次 Mac 直连下载后及重连后，卡上原件仍在清单中。最长实测样本为 7 分 15.78 秒，尚未覆盖 30 分钟以上录音、真机中断恢复、长期留存或其他固件。

<a id="offline"></a>
## 5. 离线测试

在仓库根目录运行。下列检查使用[合成样本](contracts/p0/v1/README.md)，不启动蓝牙或打开个人录音。

```bash
.venv/bin/python -B -m unittest discover -s tests
.venv/bin/python -B tools/p0/build_vectors.py --check
```
