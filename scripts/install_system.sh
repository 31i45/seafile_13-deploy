#!/bin/bash
# 安装系统级运维项：日志轮转 + 定时 GC/备份（需 root）
# 用法：sudo ./scripts/install_system.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"
BEGIN_MARK="# BEGIN seafile13-managed"
END_MARK="# END seafile13-managed"

[ "$(id -u)" -eq 0 ] || { echo "错误: 请使用 sudo 执行" >&2; exit 1; }
[ -f "$CONFIG_DIR/logrotate.seafile13" ] || { echo "错误: 缺少 logrotate 配置" >&2; exit 1; }
command -v crontab >/dev/null 2>&1 || { echo "错误: 缺少 crontab" >&2; exit 1; }
command -v logrotate >/dev/null 2>&1 || { echo "错误: 缺少 logrotate" >&2; exit 1; }

mkdir -p "$PROJECT_DIR/logs"
chmod 700 "$PROJECT_DIR/logs"

echo "安装日志轮转..."
sed "s|__PROJECT_DIR__|$PROJECT_DIR|g" "$CONFIG_DIR/logrotate.seafile13" > /etc/logrotate.d/seafile13
chmod 644 /etc/logrotate.d/seafile13
logrotate -d /etc/logrotate.d/seafile13 >/dev/null 2>&1 || { echo "错误: logrotate 配置校验失败" >&2; exit 1; }

echo "安装定时任务（GC + 冷备份）..."
CURRENT="$(crontab -l 2>/dev/null || true)"
FILTERED="$(printf '%s\n' "$CURRENT" \
    | sed "/${BEGIN_MARK}/,/${END_MARK}/d" \
    | grep -vF "$PROJECT_DIR/scripts/gc.sh" \
    | grep -vF "$PROJECT_DIR/scripts/backup.sh" || true)"

{
    [ -n "$FILTERED" ] && printf '%s\n' "$FILTERED"
    echo "$BEGIN_MARK"
    echo "30 3 * * 6 $PROJECT_DIR/scripts/gc.sh"
    echo "0 4 * * 0 $PROJECT_DIR/scripts/backup.sh >> $PROJECT_DIR/logs/backup.log 2>&1"
    echo "$END_MARK"
} | crontab -

echo "完成。当前 root crontab："
crontab -l
