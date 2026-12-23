# 在腾讯云 VPS 上用 Docker 部署 rattle-on（Worker Audit / Verify）

- 日期：2026-12-23
- 状态：按上游文档与源码编写；**尚未在任何 VPS 上实际执行过**
- 上游：[xiaolai/rattle-on](https://github.com/xiaolai/rattle-on)，文档核对于提交 `0f871f9`
- 镜像：`xiaolai/rattle-on:51dc076@sha256:6f3173dad542a636c596e6ad173bcf36429b263caa54277205186d8271f9d64c`（linux/amd64）
- 配套脚本：[deploy-rattle-on.sh](deploy-rattle-on.sh)

下文用 `rattle-vps` 作为 SSH 别名。标注 **[VPS]** 的命令在服务器上执行，**[Mac]** 的在本机执行。

## 0. 安全红线（先读）

rattle-on 依赖的上游 Rattle 是**未经安全审计、不维护的研究预览**。以下规则没有例外：

1. **不公开暴露任何端口。** 本方案容器使用 `--network none`，不发布端口；不要加 `-p`，不要用 socat / nginx 转发它，不要挂载 Docker socket。
2. 唯一入口是 SSH。安全组 / 防火墙的 22 端口只放行你的单一公网 IP（或只走私有组网）。
3. **不向 Worker 提交真实 API Key、用户数据、本项目敏感文件**（抓包日志、VPN 配置、认证密钥或认证算法常量、录音文件等）。
4. 只注册你亲自审阅过的 target 与 adapter；Worker 不是针对恶意代码的沙箱。
5. 仅用于开发验证，不进生产链路；最好用独立 VPS，上面不放其他重要服务。
6. 版本固定到摘要，不用 `latest`。
7. 能连上这个 MCP 的客户端拥有 **Worker 的完整 operator 权限**；`docker` 组成员等同宿主 root。

### 访问方案：默认 SSH stdio

官方 Docker 镜像只提供 stdio MCP，没有监听端口，因此不需要端口转发隧道。Mac 直接经 SSH 运行容器内的 MCP 进程：

```text
Claude Code / Codex (Mac) --ssh(22)--> VPS: docker exec -i rattleon rattle-mcp
```

上游另有 HTTPS MCP（`deploy/HTTP.md`），它需要原生 systemd 安装、TLS 证书和 bearer key，**不在该镜像内，本 runbook 不采用**。“安全组仅放行用户 IP”在这里的用途是收紧 22 端口，不是开放新端口。

## 1. 主机要求

| 项目 | 要求 |
| --- | --- |
| 架构 | 原生 Linux x86-64，**必须有 AVX2** |
| 磁盘 | **>= 30 GB 空闲**（建议总盘 60-100 GB SSD） |
| CPU / 内存 | 建议 4-8 vCPU / 16 GB RAM（建议值，非官方最低配置） |
| 容器内存 | 上游示例在 4 GiB 与 8 GiB 限制下通过；脚本默认 8g |

## 2. 系统前置与核查 [VPS]

### 2.1 安装基础工具

Ubuntu / Debian：

```bash
sudo apt-get update
sudo apt-get install -y ca-certificates curl gzip tar
```

TencentOS / CentOS 系：

```bash
sudo yum install -y ca-certificates curl gzip tar
```

### 2.2 核查（任一不过就先停下）

```bash
cat /etc/os-release
uname -m                                             # 必须是 x86_64
grep -qw avx2 /proc/cpuinfo && echo AVX2 || echo NO-AVX2
nproc
free -h
df -h / /var/lib                                     # Docker 数据盘空闲 >= 30G
sudo ss -ltnp                                        # 记录部署前已有的监听端口
```

磁盘不足时在控制台扩容云盘并扩展文件系统，或把 Docker `data-root` 指到数据盘。

## 3. 安装 Docker [VPS]

先检查：`docker --version && sudo docker info`。已可用则跳到 3.4。

### 3.1 Ubuntu / Debian

```bash
sudo apt-get update
sudo apt-get install -y docker.io
sudo systemctl enable --now docker
```

### 3.2 TencentOS / CentOS 系

用腾讯云的 docker-ce 软件源。`RELEASE` 按系统选：TencentOS Server 3 / CentOS Stream 8 填 `8`，TencentOS Server 4 / CentOS Stream 9 填 `9`（TencentOS 的映射未在真机验证）。CentOS 7/8 已停止维护，建议换系统。

```bash
RELEASE=8
sudo yum install -y yum-utils
sudo yum-config-manager --add-repo https://mirrors.cloud.tencent.com/docker-ce/linux/centos/docker-ce.repo
sudo sed -i "s/\$releasever/$RELEASE/g" /etc/yum.repos.d/docker-ce.repo
sudo yum install -y docker-ce docker-ce-cli containerd.io
sudo systemctl enable --now docker
```

### 3.3 国内机型拉不到 Docker Hub 时

腾讯云内网提供镜像加速。若 `/etc/docker/daemon.json` 已存在，手工合并该键，不要覆盖整个文件。

```bash
test ! -e /etc/docker/daemon.json &&
  echo '{"registry-mirrors":["https://mirror.ccs.tencentyun.com"]}' | sudo tee /etc/docker/daemon.json
sudo systemctl restart docker
```

脚本按摘要拉取，经加速源得到的内容与官方一致，否则拉取失败。加速源不一定缓存了这个镜像；仍拉不到时，在能访问 Docker Hub 的 amd64 Linux 机器上传输过来：

```bash
docker pull xiaolai/rattle-on:51dc076@sha256:6f3173dad542a636c596e6ad173bcf36429b263caa54277205186d8271f9d64c
docker tag  xiaolai/rattle-on@sha256:6f3173dad542a636c596e6ad173bcf36429b263caa54277205186d8271f9d64c xiaolai/rattle-on:51dc076
docker image inspect --format '{{.Id}}' xiaolai/rattle-on:51dc076     # 记下
docker save xiaolai/rattle-on:51dc076 | gzip -1 | ssh rattle-vps 'gunzip | docker load'
ssh rattle-vps "docker image inspect --format '{{.Id}}' xiaolai/rattle-on:51dc076"   # 应一致
```

此路径下运行脚本时加 `RATTLE_IMAGE=xiaolai/rattle-on:51dc076`。两端 Docker 的镜像存储实现不同时 ID 可能不一致，此时不要直接采信，先查明原因。

### 3.4 允许当前用户使用 Docker

```bash
sudo usermod -aG docker "$USER"
```

**退出并重新 SSH 登录**后执行 `docker info` 确认。

## 4. 部署

### 4.1 传脚本并执行

在仓库根目录：

```bash
# [Mac]
ssh -T rattle-vps 'cat > deploy-rattle-on.sh' < docs/ops/deploy-rattle-on.sh
```

```bash
# [VPS]
bash deploy-rattle-on.sh                      # 默认内存上限 8g
RATTLE_MEMORY=4g bash deploy-rattle-on.sh     # 8 GB 主机
```

脚本可重复执行：配置未变时只确保容器在运行；镜像版本或内存上限变化时重建容器，数据卷保留，换镜像前自动备份到 `~/rattleon/backups/`。全部参数见脚本头部注释。

### 4.2 脚本实际做的事

| 项 | 值 |
| --- | --- |
| 运行方式 | `docker run -d --name rattleon --network none --init` |
| 内存限制 | `--memory 8g --memory-swap 8g`（`RATTLE_MEMORY` 可改） |
| 持久化 | 命名卷 `rattleon-state`（任务与结果） |
| target 注册 | 宿主 `~/rattleon/registry` 只读挂载到容器私有注册目录 |
| 重启策略 | `--restart unless-stopped` |
| 加固（本项目附加） | `no-new-privileges`、`cap-drop ALL`、日志轮转 |

加固参数不在上游文档中。若冒烟验证因此失败，记录日志后再决定是否放宽，不要直接改成特权运行。

同一数据卷同一时间只能有一个 Worker。上游没有自动清理，需自行关注磁盘：`docker system df -v`。

## 5. 端口与防火墙

### 5.1 控制台规则

按产品类型在腾讯云控制台配置：

- **CVM**：安全组。
- **轻量应用服务器 (Lighthouse)**：实例的“防火墙”页。

入站只保留 `TCP:22`，来源填你的公网 IP `/32`；删除 22 对 `0.0.0.0/0` 的放行以及其他不需要的规则。**不要为 rattle-on 新增任何端口。**

防锁死：

- 改规则前保持一个已登录的 SSH 会话，先加新规则、验证能新开连接，再删旧规则。
- 确认控制台 VNC 登录可用。控制台网页终端走腾讯云的来源 IP，收紧后可能连不上。
- 家用公网 IP 会变化，变了就到控制台更新；挂代理时以出口 IP 为准。不想频繁改，可用私有组网（如 Tailscale）并完全关闭公网 22。

### 5.2 验证

```bash
# [VPS] 应与 2.2 记录一致，部署没有新增监听端口
sudo ss -ltnp
docker port rattleon                                          # 应无输出
docker inspect --format '{{.HostConfig.NetworkMode}}' rattleon  # none
```

## 6. 健康检查 [VPS]

```bash
docker inspect --format '{{.State.Status}} {{.State.Health.Status}}' rattleon   # running healthy
docker exec rattleon python3 scripts/smoke_worker.py rattlectl   # python 256 / go 256 及检出的变异
docker exec rattleon python3 scripts/smoke_stdio.py              # doctor OK
echo '{"v":1,"op":"doctor"}' | docker exec -i rattleon rattlectl
docker logs --tail 50 rattleon
```

`healthy` 和 `doctor` 只说明 Worker 进程在跑；只有 `smoke_worker.py` 通过才说明证明工具链可用。

## 7. 让 Mac 指向该 VPS [Mac]

### 7.1 SSH 别名

需要密钥登录（MCP 走非交互模式），且主机指纹已确认。首次连接时在控制台核对指纹。

```sshconfig
Host rattle-vps
  HostName <VPS 公网或私网 IP>
  User <用户名>
  IdentityFile ~/.ssh/<私钥文件>
  IdentitiesOnly yes
  ServerAliveInterval 30
```

检查（应返回含 `"name":"Rattle"` 的 JSON）：

```bash
echo '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"smoke","version":"1"}}}' |
  ssh -T -o BatchMode=yes rattle-vps docker exec -i rattleon rattle-mcp
```

### 7.2 注册 MCP（用户级配置，不写进仓库）

```bash
claude mcp add --scope user rattle -- ssh -T -o BatchMode=yes rattle-vps docker exec -i rattleon rattle-mcp
codex mcp add rattle -- ssh -T -o BatchMode=yes rattle-vps docker exec -i rattleon rattle-mcp
```

本机不需要 Docker。不要加 `-t`，终端控制字符会破坏协议。注册后重启会话，让代理调用 `rattle_doctor`、`rattle_targets`。

### 7.3 安装 rattle-on SKILL

固定到审阅过的提交，复制前先读内容（含一个示例脚本 `scripts/try_workflow.py`）：

```bash
git clone https://github.com/xiaolai/rattle-on ~/src/rattle-on
git -C ~/src/rattle-on checkout --detach 0f871f914c4863bc55863227a938426e198e9381
mkdir -p ~/.claude/skills
cp -R ~/src/rattle-on/skills/rattle-on ~/.claude/skills/
```

SKILL 本身不含主机配置，远程作业全部走上面注册的 `rattle` MCP。它与本仓库的 `/jack-dev-workflow` 配合使用。

### 7.4 可选：受限密钥

给 MCP 单独生成一把密钥，在 VPS 的 `~/.ssh/authorized_keys` 中限制为只能启动 MCP：

```text
restrict,command="docker exec -i rattleon rattle-mcp" ssh-ed25519 AAAA... rattle-mcp
```

然后为它单独配一个 SSH 别名。这能阻止该密钥拿到 shell，但 MCP 本身仍是完整 operator 权限。管理操作继续用你原来的密钥。

## 8. 把本项目登记为 Worker 目标

部署完成后只有上游自带的 `admission`、`access`、`audit` 三个 target。**本项目目前没有可直接注册的 target**，Audit / Verify 要对本项目生效，必须先做下面这些工作。

### 8.1 前提与限制

- 挑一条**纯函数式、可有限穷举**的决策规则（状态机转移、准入判定、解析分支等）。不要选认证/密钥相关逻辑。
- 镜像里的 adapter 语言只有 `python`、`go`、`executable`（带 shebang 的单文件）。adapter 是**单个源文件**，Python 以 `-I` 运行，按标准库来写。
- Swift / Kotlin / TypeScript 等客户端代码无法在 Worker 上直接执行。移植成 Python 后验证的是移植版，**不能**当作对 App 真实代码的 `VERIFIED`；这种情况应取回冻结用例，在 Mac 上用项目原生测试回放。
- 设计部分需要手写 Rattle 规格、证明、独立 oracle 和负向对照，参照上游 `verification/design/`。

### 8.2 注册包结构

```text
<包名>/
  targets.json
  design/
    atlas/README.md
    prove.py               # 支持 --rattle-root PATH --out-dir NEW_DIR
    proof_receipt.json     # 审阅后固定下来的期望回执
    ...                    # Rattle 规格、oracle
  adapter/
    adapter.json           # language / source / mutants[{id,old,new,case}]
    policy.py              # 读 JSON 输入数组，按序输出完整行
```

`targets.json`（target 名全局唯一，不能是 `admission`/`access`/`audit`；路径相对包目录，不允许越出或使用符号链接）：

```json
{
  "koe-<规则名>": {
    "design": "design",
    "controls": ["<负向对照 ID>"],
    "adapters": { "python": "adapter" },
    "mutants": { "python": ["<变异 ID>"] }
  }
}
```

### 8.3 安装

注册目录里任何一个损坏的 `targets.json` 会让 Worker 的所有 target 操作失败，所以先传到暂存目录，审阅后整体移入。

```bash
# [Mac] 在包的上级目录
ssh rattle-vps 'mkdir -p ~/rattleon/staging'
COPYFILE_DISABLE=1 tar -czf - <包名> | ssh rattle-vps 'tar -xzf - -C ~/rattleon/staging'
```

```bash
# [VPS] 审阅内容后
chmod -R a+rX,go-w ~/rattleon/staging/<包名>
mv ~/rattleon/staging/<包名> ~/rattleon/registry/
docker restart rattleon
echo '{"v":1,"op":"targets"}' | docker exec -i rattleon rattlectl
```

首次生成期望回执（在固定工具链上跑一次，审阅后放回包的 `design/proof_receipt.json` 并重新安装）：

```bash
# [VPS]
docker exec rattleon python3 -B \
  /home/worker/.local/share/rattle-server/private/<包名>/design/prove.py \
  --rattle-root /opt/upstream/rattle --out-dir /tmp/proof-<包名>
docker exec rattleon cat /tmp/proof-<包名>/proof_receipt.json
```

更新已注册的包时，先把旧目录移出 `registry/`（保留用于回滚），再移入新版本。代码一变就要重新注册、重新验证。

### 8.4 调用与验收

在代理会话中：

```text
rattle_predesign(target)                       -> 记录设计 job ID = D，轮询到 succeeded / FROZEN
rattle_audit(target, design=D, adapter)        -> 诊断，最多得到 AUDITED
rattle_verify(target, design=D, adapter)       -> 只有成功的 VERIFIED 才算 Worker 凭证
rattle_status(id) / rattle_result(id)
```

提交返回 job ID 不等于通过。记录 job ID、design/adapter hash、用例数、检出的变异、本地 Git 提交和覆盖范围之外的部分。目录 hash 不是 Git 提交号，需用上游 `rattle_server.engine.tree` 对本地审阅过的目录计算后比对。

## 9. 运维

```bash
docker stop rattleon && docker start rattleon      # 暂停 / 恢复
docker stats --no-stream rattleon                  # 资源占用
docker system df -v                                # 磁盘
```

- 手工备份：停容器后 `docker run --rm --network none -v rattleon-state:/s:ro --entrypoint tar <镜像> -C /s -czf - . > backup.tar.gz`。
- 升级：审阅新版本的上游文档与 diff，取新摘要，`RATTLE_IMAGE=...@sha256:... bash deploy-rattle-on.sh`。
- 回滚：用旧 `RATTLE_IMAGE` 再跑一次脚本；需要时用备份恢复数据卷。
- 下线：`docker stop rattleon && docker rm rattleon`（数据卷保留）；Mac 上 `claude mcp remove rattle`、`codex mcp remove rattle`。

## 10. 常见问题

| 现象 | 处理 |
| --- | --- |
| `Rattle requires AVX2` | 机型不支持，换实例规格 |
| 容器反复重启 / OOMKilled | `docker inspect` 查 `.State.OOMKilled`；提高 `RATTLE_MEMORY` 或升配 |
| 拉取超时 | 见 3.3 |
| MCP 启动失败 | 先跑 7.1 的检查命令；确认密钥免交互、主机指纹已记录、用户在 docker 组 |
| 任务超时 | Worker 单任务上限 20 分钟；看 `rattle_result` 的错误后再决定是否重试 |
| `version` 返回 `unavailable` | 镜像未带上游追踪器，属预期 |
