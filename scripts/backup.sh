#!/bin/bash
# 冷备份：停止服务 -> 打包 config/data/部署脚本 -> 校验 -> 重启服务
# 数据目录属主为 root，必须使用 sudo 执行：sudo ./scripts/backup.sh
set -euo pipefail
umask 077

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"
BACKUP_DIR="$PROJECT_DIR/backup"
KEEP=7

die() { echo "错误: $*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请使用 sudo 执行（数据目录属主为 root）"
[ -f "$CONFIG_DIR/.env" ] || die "尚未部署（缺少 $CONFIG_DIR/.env）"
command -v flock >/dev/null 2>&1 || die "缺少 flock（util-linux）"

# shellcheck disable=SC1091
set -a; source "$CONFIG_DIR/.env"; set +a
export COMPOSE_PROJECT_NAME=seafile13
dc() { docker compose -f "$CONFIG_DIR/docker-compose.yml" "$@"; }

mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"

# 同一时间只允许一个备份；同时与 GC 互斥
exec 9>"$PROJECT_DIR/.backup.lock"
chmod 666 "$PROJECT_DIR/.backup.lock" 2>/dev/null || true
flock -n 9 || die "已有备份进程在运行"
exec 8>"$PROJECT_DIR/.gc.lock"
chmod 666 "$PROJECT_DIR/.gc.lock" 2>/dev/null || true
flock -n 8 || die "GC 正在运行，请稍后再备份"
exec 7>"$PROJECT_DIR/.restore.lock"
chmod 666 "$PROJECT_DIR/.restore.lock" 2>/dev/null || true
flock -n 7 || die "恢复正在运行，请稍后再备份"

# 空间检查：至少预留 data 的 1.5 倍 + 256MB
NEED=$(du -sb "$PROJECT_DIR/data" 2>/dev/null | cut -f1 || echo 0)
AVAIL=$(df -B1 "$PROJECT_DIR" | awk 'NR==2 {print $4}')
REQUIRE=$(( NEED * 3 / 2 + 268435456 ))
if [ "${AVAIL:-0}" -lt "$REQUIRE" ]; then
    die "磁盘空间不足（需要约 $((REQUIRE/1024/1024))MB，可用 $((AVAIL/1024/1024))MB）"
fi

TS="$(date +%Y%m%d-%H%M%S)"
OUT="$BACKUP_DIR/seafile13-$TS-$RANDOM.tar.gz"
PARTIAL="$OUT.partial"
COPY_PARTIAL=""
STOPPED=0

cleanup() {
    rm -f "$PARTIAL"
    [ -z "$COPY_PARTIAL" ] || rm -f "$COPY_PARTIAL"
    if [ "$STOPPED" -eq 1 ]; then
        echo "检测到异常，尝试恢复服务..." >&2
        dc up -d --wait || echo "警告: 自动恢复失败，请手动执行 docker compose up -d" >&2
    fi
}
trap cleanup EXIT

# 清理上次异常中断留下的临时包（当前已持锁，不会误删正在写的包）
find "$BACKUP_DIR" -maxdepth 1 -name 'seafile13-*.tar.gz.partial' -delete 2>/dev/null || true

STOPPED=1
echo "停止服务以保证数据库一致性..."
dc stop
if docker ps -q --filter "label=com.docker.compose.project=seafile13" | grep -q .; then
    die "仍有容器在运行，拒绝打包（避免不一致备份）"
fi

echo "打包 config、data 与部署脚本（排除运行日志，避免分享 token/隐私进入备份）..."
tar czf "$PARTIAL" -C "$PROJECT_DIR" \
    --exclude='data/caddy/log' \
    --exclude='data/seafile/seafile/logs' \
    config data deploy.sh scripts README.md

echo "重新启动服务..."
dc up -d --wait
STOPPED=0

echo "校验备份完整性..."
tar -tzf "$PARTIAL" >/dev/null || { rm -f "$PARTIAL"; die "备份包校验失败"; }
mv "$PARTIAL" "$OUT"
base="$(basename "$OUT")"
# 校验和写相对文件名，换机/移动目录后仍可校验
( cd "$BACKUP_DIR" && sha256sum "$base" > "$base.sha256" )
chmod 600 "$OUT" "$OUT.sha256"

# 可选：复制到另一块磁盘/NFS 挂载点（3-2-1 原则）
if [ -n "${BACKUP_COPY_DIR:-}" ]; then
    mkdir -p "$BACKUP_COPY_DIR"
    src_dev=$(df -P "$PROJECT_DIR" | awk 'NR==2 {print $1}')
    dst_dev=$(df -P "$BACKUP_COPY_DIR" 2>/dev/null | awk 'NR==2 {print $1}')
    if [ "$src_dev" = "$dst_dev" ]; then
        echo "警告: BACKUP_COPY_DIR 与数据在同一文件系统，无法抵御磁盘故障" >&2
    fi
    COPY_PARTIAL="$BACKUP_COPY_DIR/$base.partial"
    cp -f "$OUT" "$COPY_PARTIAL"
    src_sum=$(sha256sum "$OUT" | awk '{print $1}')
    dst_sum=$(sha256sum "$COPY_PARTIAL" | awk '{print $1}')
    if [ "$src_sum" != "$dst_sum" ]; then
        rm -f "$COPY_PARTIAL"
        die "备份副本校验失败"
    fi
    mv -f "$COPY_PARTIAL" "$BACKUP_COPY_DIR/$base"
    (
        cd "$BACKUP_COPY_DIR"
        sha256sum "$base" > "$base.sha256"
        sha256sum -c "$base.sha256" >/dev/null
    ) || die "备份副本校验失败"
    chmod 600 "$BACKUP_COPY_DIR/$base" "$BACKUP_COPY_DIR/$base.sha256"
    echo "已复制到: $BACKUP_COPY_DIR"
    ls -1t "$BACKUP_COPY_DIR"/seafile13-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do
        rm -f "$old" "$old.sha256"
    done
fi

# 保留最近 KEEP 份
ls -1t "$BACKUP_DIR"/seafile13-*.tar.gz 2>/dev/null | tail -n +$((KEEP + 1)) | while read -r old; do
    rm -f "$old" "$old.sha256"
    echo "清理超出保留数的备份: $(basename "$old")"
done

echo "备份完成: $OUT ($(du -h "$OUT" | cut -f1))"
