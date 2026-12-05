#!/bin/bash
# 首次启动后的幂等配置：视频缩略图、Go fileserver、关闭未部署的全文索引
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"

# shellcheck disable=SC1091
set -a; source "$CONFIG_DIR/.env"; set +a
export COMPOSE_PROJECT_NAME=seafile13
dc() { docker compose -f "$CONFIG_DIR/docker-compose.yml" "$@"; }

# 等待容器内配置文件就绪（最多 180s），超时必须失败，避免写出残缺配置
READY=0
for _ in $(seq 1 90); do
    if dc exec -T seafile test -f /shared/seafile/conf/seahub_settings.py 2>/dev/null; then
        READY=1
        break
    fi
    sleep 2
done
[ "$READY" -eq 1 ] || { echo "错误: 等待 /shared/seafile/conf/seahub_settings.py 超时" >&2; exit 1; }

dc exec -T seafile sh -c '
set -e
conf=/shared/seafile/conf/seahub_settings.py
if grep -q "^ENABLE_VIDEO_THUMBNAIL[[:space:]]*=" "$conf"; then
  sed -i "s/^ENABLE_VIDEO_THUMBNAIL[[:space:]]*=.*/ENABLE_VIDEO_THUMBNAIL = True/" "$conf"
else
  echo "ENABLE_VIDEO_THUMBNAIL = True" >> "$conf"
fi

# 未部署 Elasticsearch/SeaSearch 时关闭全文索引，避免后台持续报连接错误
ev=/shared/seafile/conf/seafevents.conf
if [ -f "$ev" ]; then
  awk "
    /^\[/ { sec=\$0 }
    sec==\"[INDEX FILES]\" && /^enabled[[:space:]]*=/ { print \"enabled = false\"; next }
    sec==\"[INDEX FILES]\" && /^external_es_server[[:space:]]*=/ { print \"external_es_server = false\"; next }
    { print }
  " "$ev" > "$ev.tmp" && mv "$ev.tmp" "$ev"
fi
'

# 首次初始化时 Seafile 需要 root 经 TCP 建库；初始化完成后立即收敛 root 来源
if ! dc exec -T db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb -uroot' <<'SQL'
DELETE FROM mysql.user WHERE User='root' AND Host NOT IN ('localhost','127.0.0.1','::1');
FLUSH PRIVILEGES;
SQL
then
    echo "错误: 未能收敛 MariaDB root 主机（root@% 仍存在），拒绝继续" >&2
    exit 1
fi

echo "重启 seafile 使配置生效..."
dc restart seafile

for _ in $(seq 1 150); do
    status=$(docker inspect -f '{{.State.Health.Status}}' seafile13-app 2>/dev/null || echo starting)
    if [ "$status" = "healthy" ]; then
        echo "seafile 已恢复健康"
        exit 0
    fi
    sleep 2
done

echo "错误: seafile 重启后未在 300s 内恢复健康，请检查 docker logs seafile13-app" >&2
exit 1
