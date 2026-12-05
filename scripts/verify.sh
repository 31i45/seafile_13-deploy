#!/bin/bash
# 部署后自动校验
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"

command -v curl >/dev/null 2>&1 || { echo "错误: 缺少 curl" >&2; exit 2; }
[ -f "$CONFIG_DIR/.env" ] || { echo "尚未部署（缺少 config/.env）" >&2; exit 2; }

# shellcheck disable=SC1091
set -a; source "$CONFIG_DIR/.env"; set +a
export COMPOSE_PROJECT_NAME=seafile13
dc() { docker compose -f "$CONFIG_DIR/docker-compose.yml" "$@"; }

FAIL=0
ok()  { echo "  [OK]   $*"; }
bad() { echo "  [FAIL] $*"; FAIL=1; }

echo "1) 容器状态"
for c in seafile13-db seafile13-redis seafile13-app seafile13-thumbnail seafile13-proxy; do
    st=$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null || echo missing)
    hl=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$c" 2>/dev/null || echo none)
    if [ "$st" = "running" ] && { [ "$hl" = "healthy" ] || [ "$hl" = "none" ]; }; then
        ok "$c  running/$hl"
    else
        bad "$c  $st/$hl"
    fi
done

echo "2) HTTP 访问"
code=$(curl -s --max-time 10 -o /dev/null -w '%{http_code}' "http://${SEAFILE_SERVER_HOSTNAME}/" 2>/dev/null || echo 000)
case "$code" in
    200|301|302|303) ok "首页 HTTP $code" ;;
    *)               bad "首页 HTTP $code" ;;
esac

ping=$(curl -s --max-time 10 "http://${SEAFILE_SERVER_HOSTNAME}/thumbnail/ping" 2>/dev/null || true)
if echo "$ping" | grep -q "pong"; then
    ok "缩略图服务 /ping -> $ping"
else
    bad "缩略图服务 /ping 异常: ${ping:-空}"
fi

echo "3) 版本"
ver=$(dc exec -T seafile cat /shared/seafile/seafile-data/current_version 2>/dev/null | tr -d '\r\n' || echo unknown)
case "$ver" in
    13.0.*) ok "current_version=$ver" ;;
    *)      bad "current_version=$ver" ;;
esac

echo "4) 数据库"
if dc exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb -uroot -e "SHOW DATABASES;"' 2>/dev/null | grep -q seahub_db; then
    ok "数据库可连接，seahub_db 存在"
else
    bad "数据库连接失败或 seahub_db 缺失"
fi

echo "5) 磁盘"
du -sh "$PROJECT_DIR/data"/* 2>/dev/null
df -h "$PROJECT_DIR" | tail -1

if [ "$FAIL" -eq 0 ]; then
    echo "校验结果: 全部通过"
else
    echo "校验结果: 存在失败项" >&2
fi
exit "$FAIL"
