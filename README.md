# Seafile 13 Pro 全新部署（个人网盘）

在 Linux + Docker Compose 上从零部署一套纯净的 Seafile 13 Pro。适用于单人存储/备份场景，不依赖旧版本数据。

本仓库是完整的 Seafile 13 Pro 全新部署套件，从第一次提交开始即包含全部必要代码、配置和文档。

要求：Linux x86_64、Docker Engine、**Docker Compose v2.17+**（`--wait` 依赖）、建议 8GB+ 内存、100GB+ 磁盘；当前目录属主在 docker 组，部署脚本用普通用户执行，备份/恢复用 sudo。

## 组件

| 组件 | 镜像 | 用途 |
|---|---|---|
| MariaDB | `mariadb@sha256:e623…`（11.4） | 数据库（ccnet/seafile/seahub） |
| Redis | `redis@sha256:ee64…`（7.4.7） | 缓存（替代 Memcached），上限 2GB |
| Seafile Pro | `seafileltd/seafile-pro-mc@sha256:0211…`（13.0.27） | 文件服务 + 网页 + Go fileserver |
| Thumbnail | `seafileltd/thumbnail-server@sha256:0923…` | 图片/视频/PDF 缩略图 |
| Caddy | `caddy@sha256:ae44…`（2.10.0） | 反向代理 |

**不包含**（个人场景无必要）：notification-server、SeaSearch/Elasticsearch、SeaDoc、OnlyOffice、metadata-server、AI/人脸识别。
Pro 版无授权时用户上限为 3。

> 五个镜像全部使用 digest 固定版本，避免浮动 tag 导致意外升级。
> 因此 `docker compose ps` 里镜像名很长：`@sha256:...` 是内容哈希，代表精确版本，不是错误。
> 当前 digest 对应 amd64；在 arm64 等其它架构部署时需替换为该架构的 digest。

### 为什么默认不部署 metadata-server

- **核心文件元数据**（名称、大小、修改时间、版本、权限、共享）始终保存在 `seafile_db/seahub_db`，不依赖 metadata-server，上传、下载、同步、分享、历史、缩略图都正常。
- **metadata-server** 是 13 的可选扩展，用于把提交历史异步解析成扩展元数据（EXIF、画廊/照片时间线、自定义字段、AI 标签等），数据保存在 `md-data`，属于**派生数据，可重建**。
- 不部署它不会影响核心网盘功能；只有需要 EXIF/相册视图、自定义元数据、AI 能力时才需要。
- 若未来需要，再按 `metadata-server → SeaSearch（全文检索）→ AI` 的顺序单独加，先隔离端口/项目演练，不要直接改生产。
- 官方说明：<https://manual.seafile.com/13.0/extension/metadata-server/>

## 快速开始

```bash
./deploy.sh                        # 自动生成随机密码、启动 5 个容器并等待健康
./scripts/verify.sh                # 部署后基础校验
./scripts/security_check.sh        # 容器与目录权限安全基线检查
./scripts/smoke_test.sh            # 可选：验证上传/下载/历史/共享/缩略图（结束自动删除）
# 已改过管理员密码后：SMOKE_PASS='新密码' ./scripts/smoke_test.sh
sudo ./scripts/install_system.sh   # 安装日志轮转 + 每周 GC/冷备份
sudo ./scripts/backup.sh           # 立即做一次冷备份
```

`deploy.sh` 的行为：
1. 由 `config/.env.example` 生成 `config/.env`，为所有 `__GENERATE__` 占位符写入随机密码（权限 600）
2. 若 `config/.env` 已存在，只补齐占位符，不改动已有值（可重复执行）
3. 创建 `data/{seafile,mariadb,caddy}`、`logs/`
4. 启动容器并等待健康（首次初始化给足 10 分钟）
5. 写入视频缩略图、启用 Go fileserver、关闭未部署的全文索引，并重启应用
6. 首次部署时在终端显示一次管理员初始密码
7. 自动把 `data/` 设为 700、`config/` 设为 750、`.env` 设为 600、`logs/`/`backup/` 设为 700

访问：`http://<SERVER_IP>:<HTTP_PORT>`（地址和端口由 `config/.env` 决定）

> 换机部署：`.env.example` 默认 `SERVER_IP=auto`、`SEAFILE_SERVER_HOSTNAME=auto`，`deploy.sh` 会自动探测默认出口 IPv4；多网卡/NAT 请在 `config/.env` 手工填写实际访问地址。

> 修改访问地址/端口：编辑 `config/.env` 的 `SERVER_IP`、`HTTP_PORT`、`SEAFILE_SERVER_HOSTNAME`（三者必须一致），再执行 `./deploy.sh`。

## 密码与凭据

- **组件密码**（MariaDB root、Seafile 数据库用户、Redis、JWT）全部由 `deploy.sh` 用 `openssl rand -hex 24/32` 随机生成，每次全新部署都不同；只保存在 `config/.env`（600），不需要用户记忆。
- **管理员初始密码**同样随机生成。首次部署时终端显示一次；登录后请立即在“设置 → 修改密码”中改成你自己的密码。
- `.env.example` 只含 `__GENERATE__` 占位符，不含任何可用密码；脚本与模板中没有默认口令。
- `INIT_SEAFILE_ADMIN_PASSWORD` 只在首次建号时生效。修改密码后 `.env` 里的旧值自动失效。
- **不要删除或丢失 `config/.env`**：组件密码与数据库绑定；备份包已包含它。若数据目录存在但 `.env` 缺失，`deploy.sh` 会拒绝生成新密码。
- Seafile 13 没有“首次登录强制改密”开关，需要通过界面手动修改。

## 目录

```
v13/
├── deploy.sh
├── config/
│   ├── .env.example      # 提交仓库的模板（仅占位符）
│   ├── .env              # 部署时生成，含真实密码（勿提交）
│   ├── docker-compose.yml
│   ├── Caddyfile
│   └── logrotate.seafile13
├── scripts/
│   ├── post_configure.sh
│   ├── verify.sh
│   ├── security_check.sh
│   ├── smoke_test.sh
│   ├── install_system.sh
│   ├── backup.sh
│   ├── restore.sh
│   └── gc.sh
├── logs/                 # GC/备份日志（运行时生成）
├── backup/               # 冷备份（运行时生成）
└── data/                 # 持久化数据（勿提交）
```

## 日常运维

```bash
cd <项目目录>
export COMPOSE_PROJECT_NAME=seafile13
DC="docker compose --env-file config/.env -f config/docker-compose.yml"

$DC ps                      # 状态
$DC logs --tail=100 caddy   # 反代日志（应用日志见下）
$DC restart seafile         # 重启应用
$DC down                    # 停止（保留数据）
$DC up -d --wait            # 启动

sudo ./scripts/backup.sh             # 冷备份（自动校验 + 保留最近 7 份）
sudo ./scripts/restore.sh <备份包>   # 恢复（原数据保留为 *.bak.<时间戳>）
sudo ./scripts/gc.sh --dry-run       # 垃圾回收预演
sudo ./scripts/gc.sh                 # 在线垃圾回收
```

应用日志位于 `data/seafile/seafile/logs/`。安装日志轮转与定时任务：

```bash
sudo ./scripts/install_system.sh
```

> `config/logrotate.seafile13` 是模板，`install_system.sh` 会按当前项目路径渲染后安装。

### 定时任务

执行一次即可（幂等，会保留你已有的其他 cron 条目）：

```bash
sudo ./scripts/install_system.sh
```

它会安装日志轮转，并在 root crontab 中加入：

```cron
# 每周六 03:30 垃圾回收
30 3 * * 6 /path/to/seafile13/scripts/gc.sh
# 每周日 04:00 冷备份（会短暂停止服务）
0 4 * * 0 /path/to/seafile13/scripts/backup.sh >> /path/to/seafile13/logs/backup.log 2>&1
```

## 备份与恢复

- `backup.sh` 先停止全部容器，保证数据库一致，再打包 `config`、`data`、部署脚本；生成 `.sha256`（记录相对文件名，目录整体迁移后仍可校验），校验失败不会留下正式备份文件；中断残留的 `.partial` 会自动清理。
- 备份与 GC 共用维护锁，不会并发；`BACKUP_COPY_DIR` 先复制到 `.partial`，校验一致后才改名为正式副本。
- 备份与数据默认在同一磁盘。可在 `config/.env` 设置 `BACKUP_COPY_DIR="/mnt/usb/seafile-backup"`，备份完成后自动复制并校验到另一块磁盘/NFS（3-2-1 原则）。
- `restore.sh` 只比对 `.sha256` 的哈希字段，强制检查关键子目录，并按“归档解压大小 ×2 + 回滚目录 + 64MB”预留磁盘（全新机器也准确）；与备份/GC 共用维护锁。
- 恢复会先 `docker compose down`，失败时先停容器再回滚 `config/data`，避免容器仍绑定已删除目录；启动后由 `verify.sh` 判定成功，失败自动回滚；全新目录失败会清理半成品。
- 若备份内 MariaDB 版本文件 `mariadb_upgrade_info` 与 11.4 不匹配，会拒绝恢复并提示先做数据库升级/迁移。
- 恢复成功后自动清理更早的 `config.bak.*`/`data.bak.*`，只保留本次回滚目录，避免反复演练占满磁盘。
- 换机时若旧 `SERVER_IP` 不在本机，会优先按 SSH 实际地址/私有网段自动切换（使用域名则保留域名，需自行确认解析）。
- 备份排除 Caddy 访问日志与 Seafile 运行日志，避免分享 token/隐私进入备份；备份包含数据库与管理员密码，务必保持 600；异地副本建议放在加密磁盘。套件默认不做备份文件加密，若备份介质不可信，请用 LUKS/age/gpg 额外加密。
- 默认每周备份，RPO 最长 7 天；对数据敏感可改为每日执行 `backup.sh`。
- 恢复到新机器时，建议先 `docker compose down` 清理同名容器；`restore.sh` 会自动处理 IP 变化。

## 旧版本数据导入（重要）

Seafile **没有**“把旧版本用户数据单独导入一个全新 13 实例”的官方功能，需要区分目标：

| 你想要的 | 可行方式 | 结果 |
|---|---|---|
| 只要文件内容 | 在新 13 中新建资料库，用 WebDAV/API/客户端上传旧文件 | 文件可用；账号、密码、权限、共享链接、历史版本、评论等**不保留** |
| 完整用户数据（账号/密码/权限/共享/历史/元数据） | 把旧实例的**数据库 + seafile-data 作为整体**迁移，并由 13 镜像执行官方 DB schema 升级 | 密码哈希、权限、共享、历史可原样保留；但必须做数据库迁移，不能跳过 |
| 把旧 DB dump 直接导入全新 13 的空库 | **不支持** | schema 不匹配，会失败或损坏 |

关键结论：
- 密码不需要重置：Seafile 存的是哈希，完整迁移数据库即可继续登录；只导入文件则必须重建账号。
- 元数据/权限/共享都在数据库里，必须随数据库一起迁移，不能只拷 `seafile-data`。
- 跨大版本必须逐版本迁移（例如 11 → 12 → 13）；不允许把 11/12 的数据目录直接挂给 13。
- 建议先在隔离目录/端口做完整演练，验证登录、共享、历史、回收站后再切换。

## 升级与回滚

- 官方 Docker 升级方式：换镜像 digest → `docker compose up -d --wait`，入口会自动执行数据库 schema 迁移。
- 本套件已移除 `MARIADB_AUTO_UPGRADE`，数据库镜像也固定 digest；升级必须是显式操作，不能靠重启自动前滚。
- **不存在“完全无感知”的大版本升级**：需要维护窗口、冷备份、阅读 release notes，并保留旧镜像与备份用于回滚。
- 推荐步骤：
  1. `sudo ./scripts/backup.sh`，并把备份复制到另一台机器/磁盘（`docker save` 旧镜像）。
  2. 拉取目标版本镜像，把 digest 写入 `config/docker-compose.yml`。
  3. `docker compose up -d --wait`，执行 `./scripts/verify.sh` 与 `./scripts/smoke_test.sh`。
  4. 失败时：停止服务，恢复备份与旧 digest，重新启动。
- 不要依赖“降级镜像”回滚：DB schema 前滚后旧版本可能无法识别，唯一可靠回滚是恢复备份。

## 安全说明与限制

**容器安全基线（本项目负责的部分，可用 `./scripts/security_check.sh` 复核）**
- 全部服务 `no-new-privileges:true`，去掉 `NET_RAW/MKNOD/SYS_CHROOT/AUDIT_WRITE` 能力，`nofile=65536`
- 未使用 `privileged`、未挂载 `docker.sock`、未使用 host 网络/PID
- DB/Redis 只在内部网络；Caddy 只在边缘网络，无法直接访问 DB/Redis；只有 Caddy 绑定 `.env` 指定的内网 IP 与端口
- 镜像 digest 固定；healthcheck、restart、日志大小、内存/PID 上限齐全
- Caddy 与 Redis 只读根文件系统 + tmpfs；Caddy 本地 `/healthz` 不穿透后端
- Redis 密码写入容器内 600 配置文件，`protected-mode=yes`，不再出现在 `docker inspect` 的 Cmd/argv
- 首次初始化允许 Seafile 用 root 经 TCP 建库；`post_configure.sh` 随后删除所有非本机 root 账号（root 仅 localhost/127.0.0.1/::1）
- Caddy 访问日志过滤 Authorization/Cookie/Set-Cookie/Referer/uri/Location，避免 Token、会话、分享链接落盘
- 项目卷使用 `:z`：宿主 Docker 启用 SELinux 时会自动重打标签；如启用 Docker SELinux，需确保安装 container-selinux。
- 数据 700、配置 750、`.env` 600、日志/备份 700

**边界与剩余风险**
- 当前为内网 HTTP（用户选定），登录 Cookie 无 `Secure`；如同网段不可信，应加 TLS 或限制访问来源。
- `config/.env` 权限 600，但 Docker 组等价 root；能执行 `docker` 的账号可读取容器环境变量。
- Seafile/Thumbnail 官方镜像仍以 root 运行；`NON_ROOT`/只读根文件系统需要额外的卷属主调整与回归测试，默认不启用。
- 宿主机层面的加固（SSH 口令登录、Cockpit、sudo 弱口令、Docker 端口绕过 firewalld）不在本套件范围内，按 UNIX 哲学由宿主操作系统负责。
- 未包含：TLS、邮件通知、2FA、全文搜索、在线 Office、监控告警、UPS。需要时再单独启用。

## 说明

- `SEAFILE_SERVER_HOSTNAME` 必须与实际访问地址一致（含端口），否则上传/下载/共享链接会指向错误地址。
- 首次初始化如果中断，重跑 `./deploy.sh` 会继续（已生成的数据与 `.env` 会保留）；**不要删除 `config/.env`**。
- 上传大小：镜像内 nginx 默认 `client_max_body_size 0`（不限制），Caddy 传输超时已对齐为 36000s。
- 端口冲突时 `deploy.sh` 会直接中止；`SS` 不在 PATH 时同样中止。
- 数据量增长后注意 `data/` 所在分区余量。
