#!/bin/bash
# Seafile 在线垃圾回收（建议低峰期执行）
# 用法：sudo ./scripts/gc.sh [--dry-run]
# 定时任务示例（每周六 03:30）：30 3 * * 6 /path/to/seafile13/scripts/gc.sh
set -uo pipefail
umask 077

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOG_DIR="$PROJECT_DIR/logs"
LOG="$LOG_DIR/gc.log"

mkdir -p "$LOG_DIR"
chmod 700 "$LOG_DIR"
touch "$LOG" 2>/dev/null || true
chmod 600 "$LOG" 2>/dev/null || true

command -v flock >/dev/null 2>&1 || { echo "缺少 flock（util-linux）" >&2; exit 1; }

# 防止与定时任务/手动执行重叠，并与备份互斥
exec 9>"$PROJECT_DIR/.gc.lock"
chmod 666 "$PROJECT_DIR/.gc.lock" 2>/dev/null || true
if ! flock -n 9; then
    echo "$(date '+%F %T') 已有 GC 进程在运行，跳过" >> "$LOG"
    exit 0
fi
exec 8>"$PROJECT_DIR/.backup.lock"
chmod 666 "$PROJECT_DIR/.backup.lock" 2>/dev/null || true
if ! flock -n 8; then
    echo "$(date '+%F %T') 备份正在运行，跳过 GC" >> "$LOG"
    exit 0
fi
exec 7>"$PROJECT_DIR/.restore.lock"
chmod 666 "$PROJECT_DIR/.restore.lock" 2>/dev/null || true
if ! flock -n 7; then
    echo "$(date '+%F %T') 恢复正在运行，跳过 GC" >> "$LOG"
    exit 0
fi

if ! docker inspect -f '{{.State.Running}}' seafile13-app 2>/dev/null | grep -q true; then
    echo "$(date '+%F %T') seafile13-app 未运行，跳过 GC" >> "$LOG"
    exit 1
fi

{
    echo "===== $(date '+%F %T') GC 开始 ====="
    # 超时避免 GC 卡死永久持锁；若容器内也有 timeout，则内外都限时，
    # 避免外层只杀 docker exec 客户端、容器内 GC 仍继续读写。
    if command -v timeout >/dev/null 2>&1; then
        if docker exec seafile13-app sh -c 'command -v timeout >/dev/null 2>&1'; then
            timeout -k 30s 6h docker exec seafile13-app timeout -k 30s 6h /scripts/gc.sh "$@"
        else
            timeout -k 30s 6h docker exec seafile13-app /scripts/gc.sh "$@"
        fi
    else
        docker exec seafile13-app /scripts/gc.sh "$@"
    fi
    rc=$?
    if [ "$rc" -eq 124 ]; then
        echo "GC 超时，等待容器内 GC 退出（保持锁，阻止并发备份）..."
        while docker exec seafile13-app sh -c "ps -eo args 2>/dev/null | grep -Eq '[s]eaf-gc|[s]cripts/gc.sh'"; do
            sleep 30
        done
    fi
    echo "===== $(date '+%F %T') GC 结束，退出码 $rc ====="
} >> "$LOG" 2>&1

exit "${rc:-1}"
