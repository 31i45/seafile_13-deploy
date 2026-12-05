#!/bin/bash
# 从冷备份恢复（会停止服务、替换 config 与 data，原数据保留为 *.bak.<时间戳>）
# 用法：sudo ./scripts/restore.sh backup/seafile13-YYYYmmdd-HHMMSS-xxxxx.tar.gz
set -euo pipefail
umask 077

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"
ARCHIVE="${1:-}"

command -v flock >/dev/null 2>&1 || { echo "缺少 flock（util-linux）" >&2; exit 1; }
# 恢复是最高优先级的维护操作：与备份/GC 互斥
exec 9>"$PROJECT_DIR/.restore.lock"
chmod 666 "$PROJECT_DIR/.restore.lock" 2>/dev/null || true
flock -n 9 || { echo "已有恢复进程在运行" >&2; exit 1; }
exec 8>"$PROJECT_DIR/.backup.lock"
chmod 666 "$PROJECT_DIR/.backup.lock" 2>/dev/null || true
flock -n 8 || { echo "备份正在运行，拒绝恢复" >&2; exit 1; }
exec 7>"$PROJECT_DIR/.gc.lock"
chmod 666 "$PROJECT_DIR/.gc.lock" 2>/dev/null || true
flock -n 7 || { echo "GC 正在运行，拒绝恢复" >&2; exit 1; }

die() { echo "错误: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请使用 sudo 执行"
[ -n "$ARCHIVE" ] || die "用法: sudo $0 <备份包.tar.gz>"
[ -f "$ARCHIVE" ] || die "备份包不存在: $ARCHIVE"
ARCHIVE="$(cd "$(dirname "$ARCHIVE")" && pwd)/$(basename "$ARCHIVE")"

export COMPOSE_PROJECT_NAME=seafile13
dc() { docker compose --env-file "$CONFIG_DIR/.env" -f "$CONFIG_DIR/docker-compose.yml" "$@"; }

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
        # grep 无匹配时返回 1；pipefail + set -e 会让恢复静默退出，必须兜底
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

echo "校验备份包..."
[ -f "$ARCHIVE.sha256" ] || die "缺少 $ARCHIVE.sha256，拒绝恢复"
LIST="$(mktemp)"
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_CONFIG="$PROJECT_DIR/config.bak.$TS"
BACKUP_DATA="$PROJECT_DIR/data.bak.$TS"
RESTORE_OK=0
MOVED_CONFIG=0
MOVED_DATA=0
SERVICES_STOPPED=0
SERVICES_STARTED=0
FRESH_RESTORE=0
[ -e "$CONFIG_DIR" ] || [ -e "$PROJECT_DIR/data" ] || FRESH_RESTORE=1

cleanup() {
    rc=$?
    rm -f "$LIST"
    if [ "$RESTORE_OK" -ne 1 ]; then
        echo "恢复失败，正在回滚..." >&2
        # 无论是否已经移动目录，只要停过/起过服务，都要先停干净再回滚
        if [ "$SERVICES_STOPPED" -eq 1 ] || [ "$SERVICES_STARTED" -eq 1 ] \
            || [ "$MOVED_CONFIG" -eq 1 ] || [ "$MOVED_DATA" -eq 1 ]; then
            dc down || true
        fi
        if [ "$MOVED_CONFIG" -eq 1 ] && [ -d "$BACKUP_CONFIG" ]; then
            rm -rf "$PROJECT_DIR/config"
            mv "$BACKUP_CONFIG" "$PROJECT_DIR/config"
        fi
        if [ "$MOVED_DATA" -eq 1 ] && [ -d "$BACKUP_DATA" ]; then
            rm -rf "$PROJECT_DIR/data"
            mv "$BACKUP_DATA" "$PROJECT_DIR/data"
        fi
        if [ "$FRESH_RESTORE" -eq 1 ] && [ "$MOVED_CONFIG" -eq 0 ] && [ "$MOVED_DATA" -eq 0 ]; then
            rm -rf "$PROJECT_DIR/config" "$PROJECT_DIR/data"
        fi
        if [ "$SERVICES_STOPPED" -eq 1 ] || [ "$MOVED_CONFIG" -eq 1 ] || [ "$MOVED_DATA" -eq 1 ]; then
            dc up -d --wait || echo "警告: 回滚后启动失败，请手动检查" >&2
        fi
    fi
    trap - EXIT
    exit "$rc"
}
trap cleanup EXIT

tar -tzf "$ARCHIVE" > "$LIST" || die "备份包已损坏，无法解压"
grep -qx "config/.env" "$LIST" || die "备份包缺少 config/.env"
grep -q "^data/seafile/seafile/seafile-data/" "$LIST" || die "备份包缺少 data/seafile/seafile/seafile-data/"
grep -q "^data/seafile/seafile/seahub-data/" "$LIST" || die "备份包缺少 data/seafile/seafile/seahub-data/"
grep -q "^data/mariadb/mysql/" "$LIST" || die "备份包缺少 data/mariadb/mysql/"
expected=$(awk 'NR==1 {print $1}' "$ARCHIVE.sha256")
actual=$(sha256sum "$ARCHIVE" | awk '{print $1}')
[ "${#expected}" -eq 64 ] || die "sha256 文件格式异常"
[ "$expected" = "$actual" ] || die "sha256 校验失败"

# MariaDB 11.4 实际写的是 mariadb_upgrade_info，兼容旧包的 mysql_upgrade_info
DB_VERSION_FILE=""
for f in data/mariadb/mariadb_upgrade_info data/mariadb/mysql_upgrade_info; do
    if grep -qx "$f" "$LIST"; then
        DB_VERSION_FILE="$f"
        break
    fi
done
if [ -n "$DB_VERSION_FILE" ]; then
    DB_VER=$(tar -xOf "$ARCHIVE" "$DB_VERSION_FILE" | head -1 | cut -d- -f1 | tr -d '\r')
    case "$DB_VER" in
        11.4*) ;;
        *) die "备份内 MariaDB 版本为 ${DB_VER}，与当前 11.4 不匹配；请先按 README 做数据库升级/迁移" ;;
    esac
fi

# 解压前检查磁盘余量：按归档解压后大小计算，旧 data 改名后仍占空间，需约 2×归档 + 64MB。
# 不能再用 du data：全新机器 data 不存在，会算出 0 而放行。
ARCHIVE_BYTES=$(tar -tzvf "$ARCHIVE" 2>/dev/null | awk '{s+=$3} END {print s+0}')
[ "${ARCHIVE_BYTES:-0}" -gt 0 ] || die "无法读取备份包大小，拒绝恢复"
OLD_BAK_BYTES=0
for d in "$PROJECT_DIR"/config.bak.* "$PROJECT_DIR"/data.bak.*; do
    [ -e "$d" ] || continue
    size=$(du -sb "$d" 2>/dev/null | awk 'NR==1 {print $1}')
    [ -n "$size" ] || size=0
    OLD_BAK_BYTES=$(( OLD_BAK_BYTES + size ))
done
AVAIL=$(df -B1 "$PROJECT_DIR" | awk 'NR==2 {print $4}')
NEED=$(( ARCHIVE_BYTES * 2 + OLD_BAK_BYTES + 67108864 ))
if [ "${AVAIL:-0}" -lt "$NEED" ]; then
    die "磁盘空间不足：需要约 $((NEED/1024/1024))MB，可用 $((AVAIL/1024/1024))MB（含旧回滚目录）"
fi

echo "停止并移除当前容器（保留数据卷内容）..."
if [ -f "$CONFIG_DIR/.env" ]; then
    SERVICES_STOPPED=1
    dc down || die "停止容器失败，未开始恢复"
else
    echo "未发现现有 config/.env，按全新目录恢复，跳过停止"
fi

for d in config data; do
    if [ -e "$PROJECT_DIR/$d" ]; then
        mv "$PROJECT_DIR/$d" "$PROJECT_DIR/$d.bak.$TS"
        echo "已保留原目录: $d.bak.$TS"
        if [ "$d" = "config" ]; then MOVED_CONFIG=1; else MOVED_DATA=1; fi
    fi
done

echo "解压备份（保留数字属主）..."
tar xzf "$ARCHIVE" -C "$PROJECT_DIR" --numeric-owner config data

# 换机恢复时 uid 可能不同：把可编辑文件交还给调用 sudo 的用户，数据目录仍保留 root/mysql 属主
OWNER="${SUDO_USER:-$(stat -c %U "$PROJECT_DIR" 2>/dev/null || echo root)}"
if [ "$OWNER" != "root" ]; then
    chown -R "$OWNER:$OWNER" "$CONFIG_DIR" "$PROJECT_DIR/scripts" "$PROJECT_DIR/deploy.sh" 2>/dev/null || true
    chown "$OWNER:$OWNER" "$PROJECT_DIR/data" 2>/dev/null || true
fi
chmod 750 "$CONFIG_DIR"
chmod 600 "$CONFIG_DIR/.env"
chmod 700 "$PROJECT_DIR/data"
chmod 755 "$PROJECT_DIR/deploy.sh" "$PROJECT_DIR"/scripts/*.sh 2>/dev/null || true
[ -f "$CONFIG_DIR/Caddyfile" ] && chmod 644 "$CONFIG_DIR/Caddyfile"

# 换机恢复：旧 IP 不在本机时自动切换为默认出口 IP，避免 compose 绑定失败
# shellcheck disable=SC1091
set -a; source "$CONFIG_DIR/.env"; set +a
OLD_IP="${SERVER_IP:-}"
if [ "${SERVER_IP:-}" = "auto" ] || [ -z "${SERVER_IP:-}" ] \
    || ! ip -4 addr show 2>/dev/null | grep -qw "$SERVER_IP"; then
    NEW_IP="$(detect_lan_ip)"
    if [ -n "$NEW_IP" ] && [ "$NEW_IP" != "${SERVER_IP:-}" ]; then
        echo "SERVER_IP=${SERVER_IP:-空} 不在本机，自动切换为 $NEW_IP" >&2
        SERVER_IP="$NEW_IP"
        sed -i "s|^SERVER_IP=.*|SERVER_IP=\"${SERVER_IP}\"|" "$CONFIG_DIR/.env"
        if [ "${SEAFILE_SERVER_HOSTNAME:-}" = "auto" ] \
            || [ "${SEAFILE_SERVER_HOSTNAME:-}" = "${OLD_IP}:${HTTP_PORT}" ]; then
            SEAFILE_SERVER_HOSTNAME="${SERVER_IP}:${HTTP_PORT}"
            sed -i "s|^SEAFILE_SERVER_HOSTNAME=.*|SEAFILE_SERVER_HOSTNAME=\"${SEAFILE_SERVER_HOSTNAME}\"|" "$CONFIG_DIR/.env"
        fi
    fi
fi

if grep -qE '^[A-Za-z_][A-Za-z0-9_]*=.*__GENERATE__' "$CONFIG_DIR/.env"; then
    die "恢复出的 config/.env 仍含未替换的 __GENERATE__ 密码占位符，请先修复"
fi

echo "启动服务..."
SERVICES_STARTED=1
dc up -d --wait

echo "执行校验..."
bash "$PROJECT_DIR/scripts/verify.sh"
RESTORE_OK=1

# 成功恢复后只保留本次回滚目录，清理更早演练目录，避免长期占满磁盘。
# 必须按本次 TS 保留，不能按 mtime：mv 后目录 mtime 可能比旧 .bak 还旧。
for kind in config data; do
    for d in "$PROJECT_DIR/$kind.bak."*; do
        [ -e "$d" ] || continue
        [ "$d" = "$PROJECT_DIR/$kind.bak.$TS" ] && continue
        rm -rf -- "$d"
    done
done

echo "恢复完成。"
echo "若需回滚到恢复前的数据："
echo "  cd $PROJECT_DIR"
echo "  docker compose --env-file config/.env -f config/docker-compose.yml down"
echo "  rm -rf config data && mv config.bak.$TS config && mv data.bak.$TS data"
echo "  docker compose --env-file config/.env -f config/docker-compose.yml up -d"
