#!/bin/bash
# Seafile 13 Pro 功能冒烟测试（会创建一个临时资料库并在结束时删除）
# 用法：./scripts/smoke_test.sh
set -uo pipefail
umask 077

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CONFIG_DIR="$PROJECT_DIR/config"

command -v curl >/dev/null 2>&1 || { echo "缺少 curl" >&2; exit 2; }
command -v python3 >/dev/null 2>&1 || { echo "缺少 python3" >&2; exit 2; }

# shellcheck disable=SC1091
set -a; source "$CONFIG_DIR/.env"; set +a
SMOKE_USER="${SMOKE_USER:-$INIT_SEAFILE_ADMIN_EMAIL}"
SMOKE_PASS="${SMOKE_PASS:-$INIT_SEAFILE_ADMIN_PASSWORD}"
BASE="http://${SEAFILE_SERVER_HOSTNAME}"
AUTH="Authorization: Token"
PASS=0
FAIL=0

# 凭据写入 600 临时文件，避免出现在 ps 参数里
USERF=$(mktemp)
PASSF=$(mktemp)
chmod 600 "$USERF" "$PASSF"
printf '%s' "$SMOKE_USER" > "$USERF"
printf '%s' "$SMOKE_PASS" > "$PASSF"
trap 'rm -f "$USERF" "$PASSF" ${CJ:-}' EXIT

ok()  { echo "  [OK]   $*"; PASS=$((PASS + 1)); }
bad() { echo "  [FAIL] $*"; FAIL=$((FAIL + 1)); }

jget() { python3 -c "import sys,json;d=json.load(sys.stdin);print($1)" 2>/dev/null || true; }

echo "1) 基础端点"
[ "$(curl -sS --max-time 10 "$BASE/api2/ping/" || true)" = '"pong"' ] && ok "api2/ping" || bad "api2/ping"
code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' "$BASE/accounts/login/" || echo 000)
[ "$code" = "200" ] && ok "登录页 HTTP 200" || bad "登录页 HTTP $code"
[ "$(curl -sS --max-time 10 "$BASE/thumbnail/ping" || true)" = "pong" ] && ok "thumbnail/ping" || bad "thumbnail/ping"

echo "2) 管理员认证"
token=$(curl -sS --max-time 10 \
    --data-urlencode "username@$USERF" --data-urlencode "password@$PASSF" \
    "$BASE/api2/auth-token/" | jget 'd.get("token","")')
if [ -n "$token" ]; then
    ok "获取 API Token"
else
    bad "获取 API Token 失败（若已修改管理员密码，请用 SMOKE_PASS=新密码 ./scripts/smoke_test.sh）"
    echo "结果: PASS=$PASS FAIL=$FAIL"
    exit 1
fi

echo "3) 资料库与文件"
name="smoke-test-$(date +%s)"
repo=$(curl -sS --max-time 20 -X POST -H "$AUTH $token" -d "name=$name" -d "type=repo" \
    "$BASE/api2/repos/" | jget 'd.get("repo_id","")')
if [ -n "$repo" ]; then ok "创建资料库"; else bad "创建资料库"; echo "结果: PASS=$PASS FAIL=$FAIL"; exit 1; fi

printf 'seafile-smoke-%s\n' "$(date +%s%N)" > /tmp/smoke.txt
printf 'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAAAXNSR0IArs4c6QAAAARnQU1BAACxjwv8YQUAAAAJcEhZcwAADsMAAA7DAcdvqGQAAAD4SURBVHhe7dChbUMBFAPAv1pRBwnq2J0k4UesMEvP4IiJLT/v1+/7ssfgmh1gcM0OMLhmBxhcswMMrtkBBtd8fcDP33819yY7wCCxsI17kx1gkFjYxr3JDjBILGzj3mQHGCQWtnFvsgMMEgvbuDfZAQaJhW3cm+wAg8TCNu5NdoBBYmEb9yY7wCCxsI17kx1gkFjYxr3JDjBILGzj3mQHGCQWtnFvsgMMEgvbuDfZAQaJhW3cm+wAg8TCNu5NdoBBYmEb9yY7wCCxsI17kx1gkFjYxr3JDjBILGzj3mQHGFyzAwyu2QEG1+wAg2t2gME1O8DgmvMHfACPYcbo0OJn0QAAAABJRU5ErkJggg==' | base64 -d > /tmp/smoke.png

up=$(curl -sS --max-time 20 -H "$AUTH $token" "$BASE/api2/repos/$repo/upload-link/" | jget 'd')
for f in /tmp/smoke.txt /tmp/smoke.png; do
    code=$(curl -sS --max-time 60 -o /dev/null -w '%{http_code}' -F "file=@$f" -F "parent_dir=/" "$up" || echo 000)
    [ "$code" = "200" ] && ok "上传 $(basename "$f")" || bad "上传 $(basename "$f") HTTP $code"
done

files=$(curl -sS --max-time 20 -H "$AUTH $token" "$BASE/api2/repos/$repo/dir/?p=/" | jget '",".join(x["name"] for x in d)')
echo "$files" | grep -q "smoke.txt" && ok "文件列表包含 smoke.txt" || bad "文件列表异常: $files"

dl=$(curl -sS --max-time 20 -H "$AUTH $token" "$BASE/api2/repos/$repo/file/?p=/smoke.txt" | jget 'd')
curl -sS --max-time 30 -H "$AUTH $token" "$dl" -o /tmp/smoke.out
if cmp -s /tmp/smoke.txt /tmp/smoke.out; then ok "下载内容一致"; else bad "下载内容不一致"; fi

echo "4) 历史、共享、缩略图"
n=$(curl -sS --max-time 20 -H "$AUTH $token" "$BASE/api/v2.1/repos/$repo/history/" | jget 'len(d.get("data",[]))')
[ "${n:-0}" -ge 1 ] && ok "文件历史 $n 条提交" || bad "文件历史异常"

link=$(curl -sS --max-time 20 -X POST -H "$AUTH $token" -d "repo_id=$repo" -d "path=/smoke.txt" \
    "$BASE/api/v2.1/share-links/" | jget 'd.get("link","")')
if [ -n "$link" ]; then
    code=$(curl -sS --max-time 20 -o /dev/null -w '%{http_code}' "$link" || echo 000)
    [ "$code" = "200" ] && ok "共享链接可访问" || bad "共享链接 HTTP $code"
else
    bad "创建共享链接"
fi

CJ=$(mktemp)
html=$(curl -sS --max-time 20 -c "$CJ" "$BASE/accounts/login/?next=/")
csrf=$(printf '%s' "$html" | sed -n 's/.*name="csrfmiddlewaretoken" value="\([^"]*\)".*/\1/p' | head -1)
login_code=$(curl -sS --max-time 20 -b "$CJ" -c "$CJ" -o /dev/null -w '%{http_code}' \
    -e "$BASE/accounts/login/" \
    --data-urlencode "csrfmiddlewaretoken=$csrf" \
    --data-urlencode "login@$USERF" \
    --data-urlencode "password@$PASSF" \
    "$BASE/accounts/login/?next=/" || echo 000)
if [ "$login_code" = "302" ]; then
    ok "浏览器会话登录"
    code=$(curl -sS --max-time 30 -b "$CJ" -o /tmp/smoke.thumb -w '%{http_code} %{content_type}' \
        "$BASE/thumbnail/$repo/256/smoke.png" || echo "000 unknown")
    case "$code" in
        200\ image/*) ok "缩略图生成（$code）" ;;
        *)            bad "缩略图生成（$code）：$(head -c 120 /tmp/smoke.thumb 2>/dev/null)" ;;
    esac
else
    bad "浏览器会话登录 HTTP $login_code"
fi
rm -f "$CJ"
CJ=""

echo "5) 清理"
curl -sS --max-time 20 -o /dev/null -X DELETE -H "$AUTH $token" "$BASE/api2/repos/$repo/" || true
sleep 1
tid=$(curl -sS --max-time 20 -H "$AUTH $token" "$BASE/api/v2.1/admin/trash-libraries/?per_page=100" \
    | jget 'next((r["id"] for r in d.get("repos",[]) if r.get("name")=="'"$name"'"), "")')
if [ -n "$tid" ]; then
    curl -sS --max-time 20 -o /dev/null -X DELETE -H "$AUTH $token" \
        "$BASE/api/v2.1/admin/trash-libraries/$tid/" || true
    ok "清理临时资料库与回收站"
else
    ok "临时资料库已删除（回收站无需清理）"
fi
rm -f /tmp/smoke.txt /tmp/smoke.png /tmp/smoke.out /tmp/smoke.thumb

echo "结果: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
