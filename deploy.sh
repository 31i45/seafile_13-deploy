#!/bin/bash
# Seafile 13 Pro 全新部署入口
# 适用：Linux + Docker Compose；首次运行自动生成随机密码，可重复执行（幂等）
set -euo pipefail
umask 077

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"
ENV_FILE="$CONFIG_DIR/.env"
ENV_EXAMPLE="$CONFIG_DIR/.env.example"

log()  { echo -e "\033[32m[DEPLOY]\033[0m $*"; }
warn() { echo -e "\033[33m[WARN]\033[0m $*" >&2; }
die()  { echo -e "\033[31m[ERROR]\033[0m $*" >&2; exit 1; }

# 多网卡主机上优先选用户实际访问的地址：SSH 服务端地址 > 私有网段 > 默认路由
detect_lan_ip() {
    local ip=""
    if [ -n "${SSH_CONNECTION:-}" ]; then
        ip="$(printf '%s\n' "$SSH_CONNECTION" | awk '{print $3}')"
        if [ -n "$ip" ] && ip -4 addr show 2>/dev/null | grep -qw "$ip"; then
            printf '%s\n' "$ip"
            return 0
        fi
    fi
    local pat
    for pat in '^192\.168\.' '^10\.' '^172\.(1[6-9]|2[0-9]|3[01])\.'; do
        # grep 无匹配时返回 1；pipefail + set -e 会让部署静默退出，必须兜底
        ip="$(ip -4 -o addr show scope global 2>/dev/null \
            | awk '$2 !~ /^(docker|br-|veth|virbr|tun|tap)/ {print $4}' \
            | cut -d/ -f1 | grep -E "$pat" | head -1 || true)"
        if [ -n "$ip" ]; then
            printf '%s\n' "$ip"
            return 0
        fi
    done
    ip="$(ip -4 route get 1.1.1.1 2>/dev/null \
        | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)"
    [ -n "$ip" ] || ip="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
    printf '%s\n' "$ip"
}

# ---------- 前置检查 ----------
command -v docker >/dev/null 2>&1 || die "docker 未安装"
docker info >/dev/null 2>&1 || die "Docker daemon 未运行，或当前用户无权访问 docker"
docker compose version >/dev/null 2>&1 || die "docker compose 未安装"
COMPOSE_VERSION="$(docker compose version --short 2>/dev/null | sed 's/^v//')"
compose_major="${COMPOSE_VERSION%%.*}"
compose_rest="${COMPOSE_VERSION#*.}"
compose_minor="${compose_rest%%.*}"
case "$compose_major" in
    ''|*[!0-9]*) die "无法识别 Docker Compose 版本: ${COMPOSE_VERSION:-空}，请升级到 2.17+" ;;
esac
case "$compose_minor" in
    ''|*[!0-9]*) compose_minor=0 ;;
esac
if [ "$compose_major" -lt 2 ] || { [ "$compose_major" -eq 2 ] && [ "$compose_minor" -lt 17 ]; }; then
    die "Docker Compose ${COMPOSE_VERSION} 过旧，请升级到 2.17+（--wait 依赖）"
fi
command -v openssl >/dev/null 2>&1 || die "openssl 未安装（用于生成随机密码）"
command -v ss >/dev/null 2>&1 || die "ss 未安装（iproute），无法检查端口占用"
command -v ip >/dev/null 2>&1 || die "ip 未安装（iproute），无法自动探测地址"
command -v flock >/dev/null 2>&1 || die "flock 未安装（util-linux），无法防止并发部署"
[ -f "$ENV_EXAMPLE" ] || die "缺少环境变量模板 $ENV_EXAMPLE"

# 同一时间只允许一个部署进程，并与备份/恢复互斥
exec 9>"$PROJECT_DIR/.deploy.lock"
flock -n 9 || die "已有部署进程在运行"
chmod 666 "$PROJECT_DIR/.deploy.lock" 2>/dev/null || true
exec 8>"$PROJECT_DIR/.backup.lock"
chmod 666 "$PROJECT_DIR/.backup.lock" 2>/dev/null || true
flock -n 8 || die "备份或恢复正在运行，拒绝部署"
exec 7>"$PROJECT_DIR/.restore.lock"
chmod 666 "$PROJECT_DIR/.restore.lock" 2>/dev/null || true
flock -n 7 || die "恢复正在运行，拒绝部署"

# ---------- 生成/补齐 .env ----------
DATA_INITED=0
if [ -d "$PROJECT_DIR/data/seafile/seafile/seafile-data" ] || [ -d "$PROJECT_DIR/data/mariadb/mysql" ]; then
    DATA_INITED=1
fi

if [ ! -f "$ENV_FILE" ]; then
    if [ "$DATA_INITED" -eq 1 ]; then
        die "检测到已初始化的数据但缺少 config/.env，拒绝生成新密码（会与数据库不一致）。请从 backup/ 恢复 .env"
    fi
    log "首次部署：由模板生成 config/.env"
    cp "$ENV_EXAMPLE" "$ENV_FILE"
fi
chmod 600 "$ENV_FILE"

gen() { openssl rand -hex 24; }

# 仅替换仍为占位符的键，保留用户已填写的真实密码
# 返回 0 表示本次生成了新值，1 表示已有值未改动
fill_if_placeholder() {
    local key="$1" val="$2"
    if grep -qE "^${key}=[\"']?__GENERATE__[\"']?[[:space:]]*$" "$ENV_FILE"; then
        # 通过环境变量把新值传给 awk，避免密码出现在 sed 的进程参数里
        KEY="$key" VAL="$val" awk '
            BEGIN { k=ENVIRON["KEY"]; v=ENVIRON["VAL"] }
            $0 ~ "^" k "=" { print k "=\"" v "\""; next }
            { print }
        ' "$ENV_FILE" > "$ENV_FILE.tmp"
        mv "$ENV_FILE.tmp" "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        log "已生成随机值: ${key}"
        return 0
    fi
    return 1
}

ADMIN_PW_GENERATED=0
if fill_if_placeholder INIT_SEAFILE_ADMIN_PASSWORD "$(gen)"; then
    ADMIN_PW_GENERATED=1
fi
fill_if_placeholder SEAFILE_MYSQL_DB_PASSWORD        "$(gen)" || true
fill_if_placeholder INIT_SEAFILE_MYSQL_ROOT_PASSWORD "$(gen)" || true
fill_if_placeholder REDIS_PASSWORD                   "$(gen)" || true
fill_if_placeholder JWT_PRIVATE_KEY                  "$(openssl rand -hex 32)" || true

if grep -qE '^[A-Za-z_][A-Za-z0-9_]*=.*__GENERATE__' "$ENV_FILE"; then
    die "config/.env 仍含未替换的 __GENERATE__ 占位符，请检查文件"
fi

# shellcheck disable=SC1090
set -a; source "$ENV_FILE"; set +a

# 关键变量必须非空，避免镜像回落到弱默认值
for key in INIT_SEAFILE_ADMIN_EMAIL INIT_SEAFILE_ADMIN_PASSWORD \
           SEAFILE_MYSQL_DB_PASSWORD INIT_SEAFILE_MYSQL_ROOT_PASSWORD \
           REDIS_PASSWORD JWT_PRIVATE_KEY; do
    [ -n "${!key:-}" ] || die "config/.env 中 ${key} 为空，拒绝启动"
done

case "${HTTP_PORT:-}" in
    ''|*[!0-9]*) die "HTTP_PORT 必须是数字" ;;
esac
[ "$HTTP_PORT" -ge 1 ] && [ "$HTTP_PORT" -le 65535 ] || die "HTTP_PORT 必须在 1-65535 之间"

# 首次部署可写 auto：自动探测默认出口 IP，避免换机后仍指向旧地址
if [ "${SERVER_IP:-}" = "auto" ] || [ -z "${SERVER_IP:-}" ]; then
    SERVER_IP="$(detect_lan_ip)"
    [ -n "$SERVER_IP" ] || die "无法自动探测本机 IP，请在 config/.env 中设置 SERVER_IP"
    sed -i "s|^SERVER_IP=.*|SERVER_IP=\"${SERVER_IP}\"|" "$ENV_FILE"
    log "自动探测 SERVER_IP=${SERVER_IP}"
fi
# 显式 IP 不在本机（典型：把旧 .env 复制到新机器）时自动纠正，避免 Docker 绑定失败
case "$SERVER_IP" in
    0.0.0.0|::)
        warn "SERVER_IP=${SERVER_IP} 将监听所有地址；如同网段不可信，请改为具体内网 IP"
        ;;
    *)
        if ! ip -4 addr show 2>/dev/null | grep -qw "$SERVER_IP"; then
            OLD_IP="$SERVER_IP"
            NEW_IP="$(detect_lan_ip)"
            [ -n "$NEW_IP" ] || die "SERVER_IP=${SERVER_IP} 不在本机，且无法自动探测；请修改 config/.env"
            warn "SERVER_IP=${OLD_IP} 不在本机，自动切换为 ${NEW_IP}"
            SERVER_IP="$NEW_IP"
            sed -i "s|^SERVER_IP=.*|SERVER_IP=\"${SERVER_IP}\"|" "$ENV_FILE"
            if [ "${SEAFILE_SERVER_HOSTNAME:-}" = "${OLD_IP}:${HTTP_PORT}" ]; then
                SEAFILE_SERVER_HOSTNAME="${SERVER_IP}:${HTTP_PORT}"
                sed -i "s|^SEAFILE_SERVER_HOSTNAME=.*|SEAFILE_SERVER_HOSTNAME=\"${SEAFILE_SERVER_HOSTNAME}\"|" "$ENV_FILE"
            fi
        fi
        ;;
esac
if [ "${SEAFILE_SERVER_HOSTNAME:-}" = "auto" ] || [ -z "${SEAFILE_SERVER_HOSTNAME:-}" ]; then
    SEAFILE_SERVER_HOSTNAME="${SERVER_IP}:${HTTP_PORT}"
    sed -i "s|^SEAFILE_SERVER_HOSTNAME=.*|SEAFILE_SERVER_HOSTNAME=\"${SEAFILE_SERVER_HOSTNAME}\"|" "$ENV_FILE"
    log "自动生成 SEAFILE_SERVER_HOSTNAME=${SEAFILE_SERVER_HOSTNAME}"
fi

if ! ip -4 addr show 2>/dev/null | grep -qw "$SERVER_IP"; then
    warn "SERVER_IP=${SERVER_IP} 不在本机网卡上；如果是从其他机器复制来的 .env，请修改后再部署"
fi

if [ "${SEAFILE_SERVER_HOSTNAME}" != "${SERVER_IP}:${HTTP_PORT}" ]; then
    warn "SEAFILE_SERVER_HOSTNAME(${SEAFILE_SERVER_HOSTNAME}) 与 SERVER_IP:HTTP_PORT(${SERVER_IP}:${HTTP_PORT}) 不一致"
    warn "上传/下载/共享链接将以 SEAFILE_SERVER_HOSTNAME 为准"
fi

export COMPOSE_PROJECT_NAME=seafile13
export COMPOSE_FILE="$CONFIG_DIR/docker-compose.yml"
dc() { docker compose -f "$COMPOSE_FILE" "$@"; }

# ---------- 端口检查（忽略本项目的 caddy） ----------
if ss -lntH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${HTTP_PORT}$"; then
    if [ -z "$(docker ps -q --filter name=seafile13-proxy 2>/dev/null)" ]; then
        die "端口 ${HTTP_PORT} 已被其他进程占用"
    else
        warn "端口 ${HTTP_PORT} 由本项目 caddy 占用（重复执行部署）"
    fi
fi

# ---------- 数据与日志目录（跨机器统一权限） ----------
mkdir -p "$PROJECT_DIR/data/seafile" "$PROJECT_DIR/data/mariadb" "$PROJECT_DIR/data/caddy"
mkdir -p "$PROJECT_DIR/logs" "$PROJECT_DIR/backup"
chmod 700 "$PROJECT_DIR/data" "$PROJECT_DIR/logs" || die "无法修改 data/logs 权限，请检查属主"
chmod 700 "$PROJECT_DIR/backup" 2>/dev/null || true
chmod 750 "$CONFIG_DIR" || die "无法修改 config 权限，请检查属主"
chmod 600 "$ENV_FILE"
chmod 755 "$PROJECT_DIR/deploy.sh" "$PROJECT_DIR"/scripts/*.sh

# ---------- 启动 ----------
log "启动容器（首次启动会初始化数据库，约 1-5 分钟）..."
dc up -d --wait --quiet-pull

# compose 不会因 bind 挂载的 Caddyfile 内容变化自动重建容器，这里显式校验并重载
log "校验并重载 Caddy 配置..."
docker exec seafile13-proxy caddy validate --config /etc/caddy/Caddyfile >/dev/null \
    || die "Caddyfile 校验失败，请检查 config/Caddyfile"
docker exec seafile13-proxy caddy reload --config /etc/caddy/Caddyfile >/dev/null \
    || die "Caddy 配置重载失败"

# ---------- 后置配置 ----------
log "应用后置配置（视频缩略图）..."
bash "$PROJECT_DIR/scripts/post_configure.sh"

log "部署完成"
echo "  访问地址: ${SEAFILE_SERVER_PROTOCOL}://${SEAFILE_SERVER_HOSTNAME}"
echo "  管理员:   ${INIT_SEAFILE_ADMIN_EMAIL}"
if [ "$ADMIN_PW_GENERATED" -eq 1 ]; then
    echo "  初始密码: ${INIT_SEAFILE_ADMIN_PASSWORD}"
    echo "            （仅本次显示；请登录后立即在“设置 -> 修改密码”中修改）"
else
    echo "  初始密码: 见 ${ENV_FILE} 的 INIT_SEAFILE_ADMIN_PASSWORD（若已改密则此值失效）"
fi
echo "  组件密码: 已随机生成并保存在 ${ENV_FILE}（权限 600），无需记忆"
echo "  数据目录: ${PROJECT_DIR}/data"
echo "  备份目录: ${PROJECT_DIR}/backup"
echo "  下一步:   sudo ./scripts/install_system.sh   # 安装日志轮转与每周 GC/备份"
echo "            sudo ./scripts/backup.sh           # 立即做一次冷备份"
