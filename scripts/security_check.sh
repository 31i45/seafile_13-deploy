#!/bin/bash
# 容器与部署权限安全基线检查（只读）
# 用法：./scripts/security_check.sh
set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"
FAIL=0

if [ -f "$CONFIG_DIR/.env" ]; then
    # shellcheck disable=SC1091
    set -a; source "$CONFIG_DIR/.env"; set +a
fi
WANT_PORT="${HTTP_PORT:-8080}"
WANT_IP="${SERVER_IP:-}"
if [ "$WANT_IP" = "auto" ] || [ -z "$WANT_IP" ]; then
    WANT_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
fi

ok()  { echo "  [OK]   $*"; }
bad() { echo "  [FAIL] $*"; FAIL=1; }

echo "1) 容器运行与提权"
for n in db redis app thumbnail proxy; do
    c="seafile13-$n"
    running=$(docker inspect -f '{{.State.Running}}' "$c" 2>/dev/null || echo false)
    priv=$(docker inspect -f '{{.HostConfig.Privileged}}' "$c" 2>/dev/null || echo true)
    net=$(docker inspect -f '{{.HostConfig.NetworkMode}}' "$c" 2>/dev/null || echo host)
    sec=$(docker inspect -f '{{json .HostConfig.SecurityOpt}}' "$c" 2>/dev/null || echo '[]')
    mem=$(docker inspect -f '{{.HostConfig.Memory}}' "$c" 2>/dev/null || echo 0)
    pids=$(docker inspect -f '{{.HostConfig.PidsLimit}}' "$c" 2>/dev/null || echo 0)
    [ "$running" = "true" ] && ok "$c 运行中" || bad "$c 未运行"
    [ "$priv" = "false" ] && ok "$c 非 privileged" || bad "$c 使用 privileged"
    [ "$net" != "host" ] && ok "$c 非 host 网络" || bad "$c 使用 host 网络"
    echo "$sec" | grep -q "no-new-privileges" && ok "$c no-new-privileges" || bad "$c 缺少 no-new-privileges"
    [ "$mem" -gt 0 ] && ok "$c 内存上限 $((mem/1024/1024))MB" || bad "$c 未设置内存上限"
    [ "$pids" -gt 0 ] && ok "$c PID 上限 $pids" || bad "$c 未设置 PID 上限"
    capadd=$(docker inspect -f '{{json .HostConfig.CapAdd}}' "$c" 2>/dev/null || echo '[]')
    case "$capadd" in
        ""|"null"|"[]") ok "$c 未额外添加 capability" ;;
        *)              bad "$c 额外添加 capability: $capadd" ;;
    esac
    if [ "$n" = "proxy" ] || [ "$n" = "redis" ]; then
        ro=$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}}' "$c" 2>/dev/null || echo false)
        [ "$ro" = "true" ] && ok "$c 根文件系统只读" || bad "$c 根文件系统非只读"
    fi
    docker inspect -f '{{range .Mounts}}{{.Source}} {{end}}' "$c" 2>/dev/null | grep -q "docker.sock" \
        && bad "$c 挂载了 docker.sock" || ok "$c 未挂载 docker.sock"
done

echo "2) 能力与端口"
for n in db redis app thumbnail proxy; do
    c="seafile13-$n"
    caps=$(docker inspect -f '{{json .HostConfig.CapDrop}}' "$c" 2>/dev/null || echo '[]')
    for cap in NET_RAW MKNOD SYS_CHROOT AUDIT_WRITE; do
        echo "$caps" | grep -q "CAP_$cap" && ok "$c 丢弃 CAP_$cap" || bad "$c 未丢弃 CAP_$cap"
    done
done
for n in db redis app thumbnail; do
    binds=$(docker inspect -f '{{json .HostConfig.PortBindings}}' "seafile13-$n" 2>/dev/null || echo 'null')
    case "$binds" in
        ""|"null"|"{}") ok "seafile13-$n 未发布宿主端口" ;;
        *)              bad "seafile13-$n 发布了端口: $binds" ;;
    esac
done
proxy_binds=$(docker inspect -f '{{json .HostConfig.PortBindings}}' seafile13-proxy 2>/dev/null || echo '')
echo "$proxy_binds" | grep -q "\"HostPort\":\"${WANT_PORT}\"" \
    && ok "proxy 发布端口 ${WANT_PORT}" || bad "proxy 端口绑定异常: $proxy_binds"
if [ -n "$WANT_IP" ] && [ "$WANT_IP" != "0.0.0.0" ] \
    && echo "$proxy_binds" | grep -q "\"HostIp\":\"${WANT_IP}\""; then
    ok "proxy 仅绑定 ${WANT_IP}"
else
    bad "proxy HostIp 不是指定内网 IP: $proxy_binds"
fi

echo "3) 镜像版本固定"
for c in seafile13-db seafile13-redis seafile13-app seafile13-thumbnail seafile13-proxy; do
    img=$(docker inspect -f '{{.Config.Image}}' "$c" 2>/dev/null || echo '')
    echo "$img" | grep -q "@sha256:" && ok "$c 使用 digest" || bad "$c 未使用 digest: $img"
done

echo "3b) 后端暴露面与凭据参数"
if ! root_hosts=$(docker exec seafile13-db sh -c 'MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mariadb -uroot -N -e "SELECT host FROM mysql.user WHERE user=\"root\";"' 2>/dev/null); then
    bad "无法查询 DB root 来源（不能当作通过）"
elif echo "$root_hosts" | grep -vE '^(localhost|127\.0\.0\.1|::1)$' | grep -q .; then
    bad "DB root 存在非本机来源: $(echo "$root_hosts" | tr '\n' ' ')"
else
    ok "DB root 仅本机来源"
fi

for c in seafile13-db seafile13-redis; do
    nets=$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$c" 2>/dev/null || true)
    if echo "$nets" | grep -q 'seafile13-net' || ! echo "$nets" | grep -q 'seafile13-internal'; then
        bad "$c 网络不在仅内部网络: $nets"
    else
        ok "$c 仅在内部网络"
    fi
done
caddy_nets=$(docker inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' seafile13-proxy 2>/dev/null || true)
if echo "$caddy_nets" | grep -q 'seafile13-internal'; then
    bad "Caddy 同时接入内部网络: $caddy_nets"
else
    ok "Caddy 不接入内部网络"
fi
redis_cmd=$(docker inspect -f '{{json .Config.Cmd}}' seafile13-redis 2>/dev/null || echo '')
if [ -n "${REDIS_PASSWORD:-}" ] && echo "$redis_cmd" | grep -Fq -- "$REDIS_PASSWORD"; then
    bad "Redis 密码出现在容器 Cmd/argv"
else
    ok "Redis 密码未出现在容器 Cmd/argv"
fi
redis_env=$(docker inspect -f '{{json .Config.Env}}' seafile13-redis 2>/dev/null || echo '')
if [ -n "${REDIS_PASSWORD:-}" ] && echo "$redis_env" | grep -Fq -- "$REDIS_PASSWORD"; then
    echo "  [INFO] Redis 密码在容器 Env 中（官方镜像要求；请保护 docker socket/宿主 root）"
fi
redis_pm=$(docker exec seafile13-redis sh -c 'REDISCLI_AUTH="$REDIS_PASSWORD" redis-cli --no-auth-warning CONFIG GET protected-mode' 2>/dev/null | tail -1 || true)
[ "$redis_pm" = "yes" ] && ok "Redis protected-mode=yes" || bad "Redis protected-mode=$redis_pm"

echo "3c) 访问日志凭据"
if ! docker exec seafile13-proxy test -f /data/log/access.log 2>/dev/null; then
    bad "Caddy 访问日志不存在，无法验证脱敏"
elif docker exec seafile13-proxy sh -c '
    for f in /data/log/access*.log; do
        [ -f "$f" ] || continue
        grep -q "\"Authorization\"" "$f" && exit 1
        grep -q "\"Cookie\"" "$f" && exit 1
        grep -q "\"Set-Cookie\"" "$f" && exit 1
        grep -q "\"uri\"" "$f" && exit 1
        grep -q "\"Location\"" "$f" && exit 1
    done
    exit 0
'; then
    ok "Caddy 访问日志未含凭据字段"
else
    bad "Caddy 访问日志仍含 Authorization/Cookie/Set-Cookie/uri/Location 字段"
fi

echo "4) 目录权限"
check_perm() {
    local path="$1" want="$2"
    [ -e "$path" ] || { ok "$path 不存在（跳过）"; return; }
    local got
    got=$(stat -c %a "$path" 2>/dev/null || echo "?")
    [ "$got" = "$want" ] && ok "$path $got" || bad "$path 权限 $got，应为 $want"
}
check_perm "$CONFIG_DIR/.env" 600
check_perm "$PROJECT_DIR/config" 750
check_perm "$PROJECT_DIR/data" 700
check_perm "$PROJECT_DIR/logs" 700
check_perm "$PROJECT_DIR/backup" 700
for f in "$PROJECT_DIR/deploy.sh" "$PROJECT_DIR"/scripts/*.sh; do
    [ -x "$f" ] || bad "$f 不可执行"
done
ok "脚本可执行检查完成"

echo "5) 仓库敏感文件"
if [ -d "$PROJECT_DIR/.git" ]; then
    if git -C "$PROJECT_DIR" ls-tree -r --name-only HEAD 2>/dev/null | grep -qx "config/.env"; then
        bad "config/.env 仍在 Git HEAD"
    else
        ok "config/.env 不在 Git HEAD"
    fi
    if git -C "$PROJECT_DIR" log --all --oneline -- config/.env 2>/dev/null | grep -q .; then
        bad "Git 历史中包含 config/.env（需清理历史或换新仓库）"
    else
        ok "Git 历史不含 config/.env"
    fi
else
    ok "部署目录无 .git（跳过）"
fi

if [ "$FAIL" -eq 0 ]; then
    echo "结果: 安全基线全部通过"
else
    echo "结果: 存在失败项" >&2
fi
exit "$FAIL"
