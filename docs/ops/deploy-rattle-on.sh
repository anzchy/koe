#!/usr/bin/env bash
# deploy-rattle-on.sh -- 在 VPS 上（不是在 Mac 上）幂等部署 rattle-on Worker 容器。
# 说明文档: 同目录 rattle-on-vps-deploy.md
#
# 用途: 固定版本拉取官方镜像，以无网络、无端口、限内存、持久化卷、自动重启的方式
#       运行名为 rattleon 的常驻 Worker，并跑上游自带的冒烟验证。可重复执行。
# 前置: 原生 Linux x86-64 + AVX2；Docker 已安装且当前用户能执行 `docker info`
#       （加入 docker 组）；首次部署要求 Docker 数据盘空闲 >= 30 GB。
# 本脚本不安装软件、不改防火墙、不读取也不写入任何密钥。
#
# 可用环境变量（均有默认值）:
#   RATTLE_IMAGE        镜像引用，必须带固定标签或 @sha256 摘要，禁止 latest
#   RATTLE_MEMORY       容器内存上限，如 8g / 4g          (默认 8g)
#   RATTLE_CPUS         容器 CPU 上限，如 4；留空不限制
#   RATTLE_CONTAINER    容器名                            (默认 rattleon)
#   RATTLE_VOLUME       任务与结果数据卷                  (默认 rattleon-state)
#   RATTLE_REGISTRY_DIR 私有 target 注册目录(只读挂载)    (默认 ~/rattleon/registry)
#   RATTLE_BACKUP_DIR   换镜像前的数据卷备份目录          (默认 ~/rattleon/backups)
#   SMOKE               1=部署后跑证明与回放验证, 0=跳过  (默认 1)
#   ALLOW_LOW_MEM       1=宿主内存低于上限+512MB 时仍继续 (默认 0)
#   FORCE_RECREATE      1=强制重建容器（数据卷保留）      (默认 0)
#
# 示例: RATTLE_MEMORY=4g bash deploy-rattle-on.sh

set -euo pipefail

IMAGE=${RATTLE_IMAGE:-xiaolai/rattle-on:51dc076@sha256:6f3173dad542a636c596e6ad173bcf36429b263caa54277205186d8271f9d64c}
MEMORY=${RATTLE_MEMORY:-8g}
CPUS=${RATTLE_CPUS:-}
NAME=${RATTLE_CONTAINER:-rattleon}
VOLUME=${RATTLE_VOLUME:-rattleon-state}
REGISTRY_DIR=${RATTLE_REGISTRY_DIR:-$HOME/rattleon/registry}
BACKUP_DIR=${RATTLE_BACKUP_DIR:-$HOME/rattleon/backups}
SMOKE=${SMOKE:-1}
ALLOW_LOW_MEM=${ALLOW_LOW_MEM:-0}
FORCE_RECREATE=${FORCE_RECREATE:-0}
MIN_DISK_GB=30
LABEL=local.rattleon.config
STATE_PATH=/home/worker/.local/state/rattle-server
REGISTRY_PATH=/home/worker/.local/share/rattle-server/private

log() { printf '[rattleon] %s\n' "$*"; }
die() { printf '[rattleon] ERROR: %s\n' "$*" >&2; exit 1; }

# --- 参数检查 ---------------------------------------------------------------
case "$IMAGE" in
  *@sha256:*) ;;
  *:latest) die "禁止浮动标签 latest: $IMAGE" ;;
  *)
    case "${IMAGE##*/}" in
      *:*) log "注意: $IMAGE 未带 @sha256 摘要，请自行核对镜像 ID" ;;
      *) die "镜像必须带固定标签或摘要: $IMAGE" ;;
    esac
    ;;
esac
case "$MEMORY" in
  *g) mem_num=${MEMORY%g}; mem_unit=1024 ;;
  *m) mem_num=${MEMORY%m}; mem_unit=1 ;;
  *) die "RATTLE_MEMORY 只接受 <整数>g 或 <整数>m: $MEMORY" ;;
esac
[[ $mem_num =~ ^[1-9][0-9]*$ ]] || die "RATTLE_MEMORY 只接受 <整数>g 或 <整数>m: $MEMORY"
mem_mb=$((mem_num * mem_unit))
[[ $REGISTRY_DIR == /* && $REGISTRY_DIR != *:* ]] || die "RATTLE_REGISTRY_DIR 必须是不含冒号的绝对路径"

# --- 宿主检查 ---------------------------------------------------------------
[[ $(uname -s) == Linux ]] || die "只能在 Linux VPS 上运行"
[[ $(uname -m) == x86_64 ]] || die "需要 x86-64，当前为 $(uname -m)"
grep -qw avx2 /proc/cpuinfo || die "CPU 未暴露 AVX2，Rattle 无法运行（需更换机型）"
command -v docker >/dev/null || die "未安装 Docker，见 runbook 第 3 节"
docker info >/dev/null 2>&1 || die "无法访问 Docker daemon（服务未启动，或当前用户不在 docker 组）"

total_mb=$(awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo)
if ((total_mb < mem_mb + 512)); then
  [[ $ALLOW_LOW_MEM == 1 ]] ||
    die "宿主内存 ${total_mb}MB 不足以安全给容器 ${MEMORY}；改用 RATTLE_MEMORY=4g 或设 ALLOW_LOW_MEM=1"
  log "警告: 宿主内存 ${total_mb}MB，容器上限 ${MEMORY}"
fi

# --- 镜像 -------------------------------------------------------------------
if docker image inspect "$IMAGE" >/dev/null 2>&1; then
  log "镜像已在本地: $IMAGE"
else
  root=$(docker info --format '{{.DockerRootDir}}')
  for dir in "$root" /var/lib/containerd; do
    [[ -d $dir ]] || continue
    free_gb=$(df -Pk "$dir" | awk 'NR == 2 {print int($4 / 1024 / 1024)}')
    ((free_gb >= MIN_DISK_GB)) || die "$dir 所在磁盘空闲 ${free_gb}GB，要求 >= ${MIN_DISK_GB}GB"
  done
  log "拉取镜像（压缩体积约 3.6GB）: $IMAGE"
  docker pull --platform linux/amd64 "$IMAGE" ||
    die "拉取失败。国内机型见 runbook 3.3 节的镜像加速配置"
fi

mkdir -p "$REGISTRY_DIR"
# 容器内是 uid 10001，需要能读注册目录；不要在其中放任何密钥。
chmod 755 "$REGISTRY_DIR"

# 同一数据卷只允许一个 Worker。
others=$(docker ps -a --filter "volume=$VOLUME" --format '{{.Names}}' | grep -vx "$NAME" || true)
[[ -z $others ]] || die "数据卷 $VOLUME 已被其他容器使用: $others"

# --- 容器 -------------------------------------------------------------------
want=$(printf '%s\n' v1 "$IMAGE" "$MEMORY" "$CPUS" "$VOLUME" "$REGISTRY_DIR" | sha256sum | cut -c1-16)

create=1
if docker container inspect "$NAME" >/dev/null 2>&1; then
  have=$(docker container inspect --format "{{index .Config.Labels \"$LABEL\"}}" "$NAME")
  if [[ $have == "$want" && $FORCE_RECREATE != 1 ]]; then
    create=0
    log "容器配置未变化，保留现有容器"
    docker start "$NAME" >/dev/null
  else
    if [[ -z $have || $have == '<no value>' ]] && [[ $FORCE_RECREATE != 1 ]]; then
      die "已存在非本脚本创建的同名容器 $NAME；确认后用 FORCE_RECREATE=1"
    fi
    old_image=$(docker container inspect --format '{{.Config.Image}}' "$NAME")
    log "配置变化，重建容器（进行中的任务会在重启后重试一次）"
    docker stop "$NAME" >/dev/null
    if [[ $old_image != "$IMAGE" ]]; then
      (
        umask 077
        mkdir -p "$BACKUP_DIR"
        file="$BACKUP_DIR/$VOLUME-$(date -u +%Y%m%dT%H%M%SZ).tar.gz"
        docker run --rm --network none -v "$VOLUME:/s:ro" --entrypoint tar "$old_image" \
          -C /s -czf - . >"$file"
        log "已备份数据卷到 $file"
      )
    fi
    docker rm "$NAME" >/dev/null
  fi
fi

if ((create)); then
  args=(
    run -d --name "$NAME"
    --network none --init
    --restart unless-stopped
    --memory "$MEMORY" --memory-swap "$MEMORY"
    --security-opt no-new-privileges --cap-drop ALL
    --log-opt max-size=10m --log-opt max-file=3
    --label "$LABEL=$want"
    -v "$VOLUME:$STATE_PATH"
    -v "$REGISTRY_DIR:$REGISTRY_PATH:ro"
  )
  [[ -z $CPUS ]] || args+=(--cpus "$CPUS")
  docker "${args[@]}" "$IMAGE" >/dev/null
  log "容器已创建: $NAME"
fi

# --- 健康与隔离检查 ---------------------------------------------------------
status=
for _ in $(seq 1 45); do
  status=$(docker inspect --format '{{.State.Status}} {{.State.Health.Status}}' "$NAME")
  [[ $status == 'running healthy' ]] && break
  sleep 2
done
if [[ $status != 'running healthy' ]]; then
  docker logs --tail 50 "$NAME" >&2 || true
  die "Worker 未就绪: $status"
fi

net=$(docker inspect --format '{{.HostConfig.NetworkMode}}' "$NAME")
ports=$(docker port "$NAME")
[[ $net == none && -z $ports ]] || die "隔离检查失败: network=$net ports=$ports"
log "健康: $status; network=none; 无发布端口"

if [[ $SMOKE == 1 ]]; then
  log "运行冒烟验证（真实证明 + Python/Go 回放，可能需数分钟）"
  docker exec "$NAME" python3 scripts/smoke_worker.py rattlectl
  docker exec "$NAME" python3 scripts/smoke_stdio.py
fi

log "当前 targets:"
printf '{"v":1,"op":"targets"}\n' | docker exec -i "$NAME" rattlectl
log "完成。客户端经 SSH 执行: docker exec -i $NAME rattle-mcp"
