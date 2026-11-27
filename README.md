# Zentic 统一部署

一台服务器上部署 Zentic 的全部服务，只用这一个目录：一个 `compose.yml`、一个 `.env`、一个 `Caddyfile`。

- **服务器不需要任何源码，也不做重型构建。** 镜像由各仓库的 GitHub Actions 发布到 GHCR，服务器只拉取。
- **按需启用。** `.env` 里的 `COMPOSE_PROFILES` 决定这台机器跑哪些服务：

| profile | 启动的容器 | 用途 |
| --- | --- | --- |
| `relay` | `caddy`、`relay` | 手机和桌面端远程连接 daemon 的中继 |
| `hub` | `caddy`、`hub`、`hub-db` | 从 GitHub、Slack 等触发 agent 的自动化层 |
| `daemon` | `daemon` | 在这台服务器上运行 agent |

`caddy` 是唯一对外的入口（80/443），自动申请证书。`daemon` 不开放公网端口，客户端经 relay 访问它。如果 agent 只在你自己的电脑上跑，服务器只需要 `relay`。

## 1. 发布镜像

每个仓库的镜像都在 GitHub 网页上手动触发：仓库 → Actions → 选择工作流 → Run workflow。普通推送不会触发任何构建。

| 镜像 | 仓库 | 工作流 | 填写 | 得到的 tag |
| --- | --- | --- | --- | --- |
| relay | `zentic-relay` | Image | `tag` 留默认 `latest` | `latest`、`sha-<提交前 12 位>` |
| hub | `zentic-hub` | Image | `tag` 留默认 `latest` | `latest`、`sha-<提交前 12 位>` |
| daemon | `zentic` | Docker | `zentic_version` 填 `package.json` 里的版本号，`publish` 选 `true` | `<版本号>`、`sha-<提交前 12 位>` |

三个镜像都是 `linux/amd64` 加 `linux/arm64`。daemon 的预发布版本（版本号带 `-beta` 之类）不会发布 `latest`，所以 `.env` 里要写明版本号。

**首次发布后**，GHCR 上的包默认是私有的，二选一：

- 在 GitHub 个人主页 → Packages → 对应的包 → Package settings 里改成 Public。三个仓库本身是公开的，这样服务器不用保存任何凭据。
- 或者在服务器上用一个带 `read:packages` 权限的 token 登录：

```bash
docker login ghcr.io -u <你的 GitHub 用户名>
```

## 2. 部署

前提：服务器装有 Docker 和 Compose 插件；启用 `relay` 或 `hub` 时，对应域名的 DNS 记录指向这台服务器，且 80 和 443 对公网开放。

```bash
git clone https://github.com/debin-ge/zentic-deploy.git && cd zentic-deploy
```

```bash
cp .env.example .env
```

编辑 `.env`：

- `COMPOSE_PROFILES`：要启用的服务，逗号分隔。
- 镜像：三个 `*_IMAGE` 写上第 1 步发布的 tag。
- 启用 `relay`：填 `RELAY_DOMAIN`。
- 启用 `hub`：填 `HUB_DOMAIN`、`HUB_DB_PASSWORD`（只用字母和数字）和三个 `HUB_BOOTSTRAP_*`（第一个管理员，密码至少 12 个字符）。
- 启用 `daemon`：填 `DAEMON_PASSWORD`。

然后启动：

```bash
docker compose up -d
```

启用 `daemon` 时，这一步会在拉下来的 daemon 镜像上安装 agent CLI（一次 `npm install`，约一两分钟）。这是服务器上唯一的构建。

`HUB_DB_PASSWORD` 或 `DAEMON_PASSWORD` 留空时，对应容器会拒绝启动并在日志里说明原因。

## 3. 验证

```bash
docker compose ps
```

除 `caddy` 外的容器都应显示 `healthy`。然后按启用的服务检查：

| 服务 | 命令 | 期望 |
| --- | --- | --- |
| relay | `curl https://<RELAY_DOMAIN>/health` | `{"status":"ok"}` |
| hub | `curl https://<HUB_DOMAIN>/health` | `{"ok":true}` |
| daemon | 在服务器上 `curl http://127.0.0.1:6767/api/health` | `{"status":"ok",...}` |

## 4. 各服务的首次设置

**daemon：登录 agent 并配对。** 镜像里只装了 agent CLI，还没有登录：

```bash
docker compose exec --user zentic daemon claude
```

其他 agent 把命令换成 `codex` 或 `opencode`。然后生成配对二维码，用手机上的 Zentic 扫码：

```bash
docker compose exec --user zentic daemon zentic daemon pair
```

daemon 走内部网络连接同一套里的 relay，配对链接里给手机的是 `RELAY_DOMAIN`。relay 不在这台机器上时，按 `.env.example` 末尾的说明设置 `DAEMON_RELAY_ENDPOINT`。

**hub：首次登录。** 浏览器打开 `https://<HUB_DOMAIN>`，用引导账号登录并改掉密码，然后把 `.env` 里的 `HUB_BOOTSTRAP_OWNER_PASSWORD` 清空，再执行一次 `docker compose up -d`。GitHub、Slack 等 App 在控制台的 **Apps** 页面配置。

**把 daemon 登记到 hub**（每台 daemon 各做一次）：

```bash
docker compose exec --user zentic daemon zentic hub login https://<HUB_DOMAIN>
```

你自己电脑上的 daemon 执行 `zentic hub login https://<HUB_DOMAIN>`，需要先安装 `zentic` 命令行。

**无人值守登记**（脚本开通、不能交互时用）：先在 hub 控制台为组织生成一个带 `daemons:enroll` 权限的 API Key，再执行：

```bash
read -rs ZENTIC_HUB_API_KEY && export ZENTIC_HUB_API_KEY
```

粘贴 Key 后回车，输入不会回显，也不会进 shell 历史。

```bash
docker compose exec -e ZENTIC_HUB_API_KEY --user zentic daemon zentic hub connect https://<HUB_DOMAIN>
```

`-e ZENTIC_HUB_API_KEY` 只写变量名，值从当前 shell 传进容器。不要用 `--api-key` 参数传 Key，它会留在 shell 历史和进程列表里。登记时要同时授予 daemon 权限，加 `--permission <权限...>`。

## 日常运维

**升级：** 先按第 1 步发布新镜像。用 `latest` 时直接执行下面的命令；用固定 tag 时先改 `.env`。

```bash
docker compose pull && docker compose up -d
```

只有镜像变了的容器会被重建。

**回滚：** 把 `.env` 里对应的 `*_IMAGE` 改回之前的 tag（每次发布都有一个不会被覆盖的 `sha-...` tag），再执行同一条命令。hub 的数据库迁移只能向前，回滚 hub 还要恢复升级前的数据库备份。

**备份 hub 数据库**（升级 hub 之前先做）：

```bash
docker compose exec -T hub-db pg_dump -U zentic zentic_hub > hub-backup-$(date +%F).sql
```

**查看日志：**

```bash
docker compose logs -f relay
```

**停用一个服务：** 先删掉它的容器，再把它从 `COMPOSE_PROFILES` 里去掉。只改 `COMPOSE_PROFILES` 不会停掉已经在跑的容器。以停用 hub 为例：

```bash
docker compose rm -sf hub hub-db
```

数据卷会保留，重新加回 `COMPOSE_PROFILES` 后数据还在。

**数据卷：**

| 卷 | 内容 | 丢了会怎样 |
| --- | --- | --- |
| `zentic_caddy_data` | 证书 | 自动重新申请 |
| `zentic_hub_db` | hub 的全部数据 | 账号、App 凭据、配置历史全部丢失 |
| `zentic_daemon_home` | daemon 身份和 agent 登录 | 所有设备要重新配对，agent 要重新登录 |

`docker compose down` 是安全的，**不要加 `-v`**。

**会断开连接的操作：** 重启或升级 `relay`、重建 `caddy`，都会让在线的 relay 连接断开一次，客户端会自动重连。修改 `.env` 里的域名后执行 `docker compose up -d`，用到该域名的容器（包括 `caddy`）会自动重建。

## 本机运行

在自己的电脑上跑一套 relay 和 hub，用来联调，不经公网、不需要域名和证书。叠加 `compose.local.yml` 即可：Caddy 不启动，relay 和 hub 只在本机回环地址上开端口。

镜像还没发布到 GHCR 时，先用旁边的两个仓库在本机构建（假设它们和本目录同级）：

```bash
docker build -t zentic-relay:local ../zentic-relay
```

```bash
docker build -t zentic-hub:local ../zentic-hub
```

`.env` 这样写：

```dotenv
COMPOSE_FILE=compose.yml:compose.local.yml
COMPOSE_PROFILES=relay,hub
RELAY_IMAGE=zentic-relay:local
HUB_IMAGE=zentic-hub:local
HUB_DB_PASSWORD=<openssl rand -hex 24 的输出>
# 端口被占用时改这两项，默认 4000 和 3000
# LOCAL_RELAY_PORT=4000
# LOCAL_HUB_PORT=3000
```

然后 `docker compose up -d`。

- relay：`127.0.0.1:4000`，不带 TLS。
- hub：`http://localhost:3000`。三个 `HUB_BOOTSTRAP_*` 留空时，第一次打开页面会引导你创建管理员账号。
- **hub 必须用 `localhost` 打开，不能用 `127.0.0.1`。** Hub 只接受来自自己公开地址（本机模式下是 `http://localhost:<端口>`）的浏览器请求，用 `127.0.0.1` 打开时页面能加载，但创建账号会失败，提示 “Hub couldn't finish the first account setup”。

本机一般不需要 `daemon` 这个 profile：Zentic 桌面应用自带 daemon（要在容器里跑一个，见下面的「本机跑 daemon」）。让桌面应用的 daemon 使用本机 relay，在 `~/.zentic/config.json` 的 `daemon.relay` 里设置 `"endpoint": "localhost:4000"` 和 `"useTls": false`，重启应用后生效。登记到本机 hub 用 `zentic hub login http://localhost:3000`。

本机模式下 relay 只有这台电脑自己能连上，手机扫配对码连不到它。要让手机连，需要一个手机能访问到的 relay 地址，也就是服务器上的那套。

### 本机跑 daemon（联调 hub 登记和开通脚本）

需要一个和服务器上一样、跑在容器里的 daemon 时，再加上 `daemon` profile。先在本机构建 daemon 基础镜像（第一次约 15 分钟）：

```bash
docker build -t zentic:local -f ../zentic/docker/base/Dockerfile ../zentic
```

`.env` 在上面的基础上改两行、加两行：

```dotenv
COMPOSE_PROFILES=relay,hub,daemon
DAEMON_BASE_IMAGE=zentic:local
DAEMON_PASSWORD=<openssl rand -hex 24 的输出>
```

然后 `docker compose up -d --build`。`compose.local.yml` 对 daemon 做了三件事：

- 构建时不去远端拉基础镜像（`zentic:local` 只在本机）。
- 配对链接指向 `localhost:<LOCAL_RELAY_PORT>`，不带 TLS，本机的桌面应用能用它配对。
- 加一个 `daemon-hub-forward` 容器，在 daemon 的网络里把 `http://localhost:<LOCAL_HUB_PORT>` 转到 hub。CLI 只允许 `localhost` 用 HTTP 连 hub，daemon 之后也一直用登记时的地址，所以 daemon 必须用和浏览器相同的 `http://localhost:<端口>` 登记。daemon 容器单独重启后，转发容器约 30 秒内会自己恢复。

登记到本机 hub。先在 hub 控制台生成组织 API Key，然后：

```bash
read -rs ZENTIC_HUB_API_KEY && export ZENTIC_HUB_API_KEY
```

```bash
docker compose exec -e ZENTIC_HUB_API_KEY --user zentic daemon zentic hub connect http://localhost:3000 --permission hub.execute
```

端口改过的话，把 `3000` 换成 `LOCAL_HUB_PORT`。hub 只把任务派给有 `hub.execute` 权限的 daemon，登记时不加这个权限，daemon 在线但不会接单；事后补授权用 `zentic hub permissions grant hub.execute`。

**`docker compose build` 报 `Cannot load builder default` 或去 Docker Hub 拉 `zentic:local`：** Docker Desktop 上 compose 有时会用名为 `default` 的上下文，它指向不存在的 `/var/run/docker.sock`。在命令前加 `DOCKER_CONTEXT=desktop-linux`，或者 `export` 它。

## 从旧的分仓库部署迁移

之前每个仓库各有一套部署（`zentic-relay/relay-deploy`、`zentic/docker/deploy`），都是在服务器上从源码构建。迁移步骤：

1. 按上面第 1、2 步准备好 `.env`，**先不要启动**，先确认镜像都能拉到：

```bash
docker compose pull
```

2. 可选：把旧 relay 的证书带过来，省去重新申请。

```bash
docker run --rm -v relay-deploy_caddy_data:/from -v zentic_caddy_data:/to alpine cp -a /from/. /to/
```

3. 如果旧的 daemon 部署过，把它的身份和 agent 登录带过来，否则所有设备要重新配对：

```bash
docker run --rm -v deploy_zentic_home:/from -v zentic_daemon_home:/to alpine cp -a /from/. /to/
```

4. 停掉旧部署，释放 80 和 443。不需要旧目录还在，按项目名停即可，数据卷会保留。项目名来自旧目录的名字，先用 `docker compose ls` 确认，避免停错同名的其他项目：

```bash
docker compose -p relay-deploy down
```

旧的 daemon 部署过的话，再执行：

```bash
docker compose -p deploy down
```

5. 回到本目录启动：

```bash
docker compose up -d
```

第 2、3 步之后启动时，Compose 会提示卷 “already exists but was not created by Docker Compose”，可以忽略。迁移期间 relay 中断几十秒，客户端自动重连。确认一切正常后，旧的卷和服务器上的源码目录就可以删除了。
