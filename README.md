# Zentlink 统一部署

一台服务器上部署 Zentlink 的全部服务，只用这一个目录：一个 `compose.yml`、一个 `.env`、一个 `Caddyfile`。

- **服务器不需要任何源码，也不做重型构建。** 镜像由各仓库的 GitHub Actions 发布到 GHCR，服务器只拉取。插件市场例外，由服务器上的构建容器从 `zentlink-plugins` 生成。
- **按需启用。** `.env` 里的 `COMPOSE_PROFILES` 决定这台机器跑哪些服务：

| profile | 启动的容器 | 用途 |
| --- | --- | --- |
| `relay` | `caddy`、`relay` | 手机和桌面端远程连接 daemon 的中继 |
| `hub` | `caddy`、`hub`、`hub-db` | 从 GitHub、Slack 等触发 agent 的自动化层 |
| `daemon` | `daemon` | 在这台服务器上运行 agent |
| `plugins` | `caddy`、`plugins-builder` | 插件市场：定时构建 `zentlink-plugins` 并发布静态 JSON |
| `home` | `caddy`、`home` | 官网：`zentlink-home` 发布的静态页面镜像 |

`caddy` 是唯一对外的入口（80/443），自动申请证书。`daemon` 不开放公网端口，客户端经 relay 访问它。如果 agent 只在你自己的电脑上跑，服务器只需要 `relay`。

## 1. 发布镜像

除官网外，每个仓库的镜像都在 GitHub 网页上手动触发：仓库 → Actions → 选择工作流 → Run workflow，普通推送不会触发构建。官网推送到 `main` 就会发布镜像。

| 镜像 | 仓库 | 工作流 | 填写 | 得到的 tag |
| --- | --- | --- | --- | --- |
| relay | `zentlink-relay` | Image | `tag` 留默认 `latest` | `latest`、`sha-<提交前 12 位>` |
| hub | `zentlink-hub` | Image | `tag` 留默认 `latest` | `latest`、`sha-<提交前 12 位>` |
| zentlink（daemon 本体） | `zentlink` | Docker | `version` 填 `package.json` 里的版本号 | `<版本号>`、`sha-<提交前 12 位>` |
| daemon（本体 + agent CLI） | `zentlink-deploy` | Daemon image | `base_image` 填上一行发布的镜像，如 `ghcr.io/debin-ge/zentlink:sha-0693b12f26e9` | `<base 的 tag>`、`<base 的 tag>-r<运行编号>` |
| 官网 | `zentlink-home` | Image | 推送到 `main` 时自动运行，不用填 | `latest`、`sha-<提交前 12 位>` |

镜像都是 `linux/amd64` 加 `linux/arm64`。预发布版本（版本号带 `-beta` 之类）不会发布 `latest`，所以 `.env` 里要写明 tag。

daemon 分两步发布：先在 `zentlink` 仓库发布 daemon 本体，再用 Daemon image 工作流在它上面装 agent CLI（Claude Code、Codex、OpenCode）。服务器跑的是第二个镜像 `ghcr.io/debin-ge/zentlink-daemon`。agent CLI 的版本在工作流运行时确定，要更新它们，用同一个 `base_image` 再跑一次 Daemon image。运行页面的 Summary 列出了装上的版本。

- `<base 的 tag>` 指向这个 base 最新的一次构建，再跑一次就会移动。
- `<base 的 tag>-r<运行编号>` 永远不变。`.env` 里写它，回滚时改回上一个编号。

**首次发布后**，GHCR 上的包默认是私有的，二选一：

- 在 GitHub 个人主页 → Packages → 对应的包 → Package settings 里改成 Public。这几个仓库本身是公开的，这样服务器不用保存任何凭据。`zentlink-daemon`（Daemon image 第一次运行时新建）和 `zentlink-home` 同样要改。
- 或者在服务器上用一个带 `read:packages` 权限的 token 登录：

```bash
docker login ghcr.io -u <你的 GitHub 用户名>
```

## 2. 部署

前提：服务器装有 Docker 和 Compose 插件；启用 `relay`、`hub`、`plugins` 或 `home` 时，对应域名的 DNS 记录指向这台服务器，且 80 和 443 对公网开放。

```bash
git clone https://github.com/debin-ge/zentlink-deploy.git && cd zentlink-deploy
```

```bash
cp .env.example .env
```

编辑 `.env`：

- `COMPOSE_PROFILES`：要启用的服务，逗号分隔。
- 镜像：`RELAY_IMAGE`、`HUB_IMAGE`、`DAEMON_IMAGE`、`HOME_IMAGE` 写上第 1 步发布的 tag。
- 启用 `relay`：填 `RELAY_DOMAIN`。
- 启用 `hub`：填 `HUB_DOMAIN`、`HUB_DB_PASSWORD`（只用字母和数字）和三个 `HUB_BOOTSTRAP_*`（第一个管理员，密码至少 12 个字符）。
- 启用 `daemon`：填 `DAEMON_PASSWORD`。
- 启用 `plugins`：填 `PLUGINS_DOMAIN`，见「插件市场」。
- 启用 `home`：填 `HOME_DOMAIN`，见「官网」。

然后启动：

```bash
docker compose up -d
```

服务器不做任何构建，所有镜像都从 GHCR 拉取。要在服务器上自己装 agent CLI（比如换一组 agent），在 `.env` 里加 `COMPOSE_FILE=compose.yml:compose.build.yml`，填 `DAEMON_BASE_IMAGE` 和 `DAEMON_AGENT_PACKAGES`，再执行 `docker compose up -d --build`。这时 `DAEMON_IMAGE` 只是构建结果在本机的名字，默认 `zentlink-daemon:local`，不要写成 GHCR 上的镜像名。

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
| plugins | `curl https://<PLUGINS_DOMAIN>/index.json` | `{"schemaVersion":1,...}`，首次构建完成后才有 |
| home | `curl -sI https://<HOME_DOMAIN>/docs` | `HTTP/2 200` |

## 4. 各服务的首次设置

**daemon：登录 agent 并配对。** 镜像里只装了 agent CLI，还没有登录：

```bash
docker compose exec --user zentlink daemon claude
```

其他 agent 把命令换成 `codex` 或 `opencode`。然后生成配对二维码，用手机上的 Zentlink 扫码：

```bash
docker compose exec --user zentlink daemon zentlink daemon pair
```

daemon 走内部网络连接同一套里的 relay，配对链接里给手机的是 `RELAY_DOMAIN`。relay 不在这台机器上时，按 `.env.example` 末尾的说明设置 `DAEMON_RELAY_ENDPOINT`。

**hub：首次登录。** 浏览器打开 `https://<HUB_DOMAIN>`，用引导账号登录并改掉密码，然后把 `.env` 里的 `HUB_BOOTSTRAP_OWNER_PASSWORD` 清空，再执行一次 `docker compose up -d`。GitHub、Slack 等 App 在控制台的 **Apps** 页面配置。

**把 daemon 登记到 hub**（每台 daemon 各做一次）：

```bash
docker compose exec --user zentlink daemon zentlink hub login https://<HUB_DOMAIN>
```

你自己电脑上的 daemon 执行 `zentlink hub login https://<HUB_DOMAIN>`，需要先安装 `zentlink` 命令行。

**无人值守登记**（脚本开通、不能交互时用）：先在 hub 控制台为组织生成一个带 `daemons:enroll` 权限的 API Key，再执行：

```bash
read -rs ZENTLINK_HUB_API_KEY && export ZENTLINK_HUB_API_KEY
```

粘贴 Key 后回车，输入不会回显，也不会进 shell 历史。

```bash
docker compose exec -e ZENTLINK_HUB_API_KEY --user zentlink daemon zentlink hub connect https://<HUB_DOMAIN>
```

`-e ZENTLINK_HUB_API_KEY` 只写变量名，值从当前 shell 传进容器。不要用 `--api-key` 参数传 Key，它会留在 shell 历史和进程列表里。登记时要同时授予 daemon 权限，加 `--permission <权限...>`。

## 插件市场

Zentlink 默认从 `https://plugins.zentic.sh` 读取插件目录（`/index.json`）和每个插件的安装文档（`/plugins/<owner>/<slug>.json`）。`plugins` profile 在这台服务器上提供它：

- `plugins-builder` 克隆 `PLUGINS_REPO`（默认 `debin-ge/zentlink-plugins`），每 `PLUGINS_BUILD_INTERVAL` 秒（默认 6 小时）拉取 `PLUGINS_REF` 并运行 `node scripts/build.ts`。构建只用 git 和 tar 读取插件的固定版本，不执行插件代码。
- 每次构建写到 `releases/` 下单独的目录，成功后才把 Caddy 读取的 `current` 切过去。构建失败时继续提供上一版，日志里有 `build failed`。保留最近 3 个版本。
- Caddy 直接返回文件，不做跳转：daemon 请求注册表时禁止重定向。

**DNS：** 加一条 A 记录 `plugins.zentic.sh → <VPS_IP>`。域名托管在 Cloudflare 时设成「仅 DNS」（灰色云朵），否则 Caddy 申请证书时会被拦住。

**`.env`：** 把 `plugins` 加进 `COMPOSE_PROFILES`，填 `PLUGINS_DOMAIN=plugins.zentic.sh`。然后：

```bash
docker compose up -d
```

首次构建要拉取所有插件，需要几分钟。查看进度：

```bash
docker compose logs -f plugins-builder
```

出现 `published releases/...` 后，用第 3 步的命令检查。重启 `plugins-builder` 会立刻重新构建，例如在 `zentlink-plugins` 合并了新插件之后：

```bash
docker compose restart plugins-builder
```

**回滚到上一版：**

```bash
docker compose exec plugins-builder ls /srv/plugins/releases
```

```bash
docker compose exec plugins-builder ln -sfn releases/<目录名> /srv/plugins/current
```

下一次定时构建成功后会切回最新版。

`zentlink-plugins` 仓库的 Publish 工作流发布到 GitHub Pages，与这里相互独立。用这台服务器时，不需要开启它的 Pages。

## 官网

`home` profile 在这台服务器上提供官网（`zentlink-home`：首页、插件、文档和 Hub 页面）：

- `home` 容器运行 `zentlink-home` 发布的镜像（`HOME_IMAGE`，默认 `ghcr.io/debin-ge/zentlink-home:latest`）。镜像里是构建好的静态页面和一个只在内部网络监听 80 端口的 Caddy，服务器不克隆仓库、不装依赖、不构建。
- `zentlink-home` 每次推送到 `main`，它的 Image 工作流都会发布 `latest` 和 `sha-<提交前 12 位>`。发布后不会自动上线，要在服务器上拉取。
- 文档和插件数据是 `zentlink-home` 里已提交的内容（在那个仓库运行 `npm run sync` 后提交），构建镜像时不访问其他仓库。
- 官网是单页应用，`/plugins`、`/docs/...` 这类地址都回落到 `index.html`。`/assets/` 下带哈希的文件缓存一年，其他文件浏览器每次都会向服务器确认是否有更新。这些规则在镜像自带的 `Caddyfile` 里，这里的 `caddy` 只负责证书和转发。

**DNS：** 给 `HOME_DOMAIN` 加一条 A 记录指向这台服务器，例如 `zentic.sh → <VPS_IP>`。域名托管在 Cloudflare 时同样设成「仅 DNS」。

**`.env`：** 把 `home` 加进 `COMPOSE_PROFILES`，填 `HOME_DOMAIN`。然后：

```bash
docker compose up -d
```

用第 3 步的命令检查。

**上线新版本：** 推送到 `zentlink-home` 的 `main`，等它的 Image 工作流跑完，然后在服务器上执行：

```bash
docker compose pull home && docker compose up -d home
```

只有 `home` 容器会被重建，`caddy` 和 relay 的连接不受影响。`.env` 里写的是 `sha-...` tag 时，先改成新的 tag。

**回滚到上一版：** 把 `.env` 里的 `HOME_IMAGE` 改成之前的 `ghcr.io/debin-ge/zentlink-home:sha-<提交前 12 位>`，再执行上面的命令。每次发布的 tag 在工作流运行页面的 Summary 里，也可以在 GitHub 的 Packages 页面查。

**`www` 跳转到主域名：** 给 `www` 也加一条 DNS 记录，再在 `Caddyfile` 末尾加上下面几行（域名换成你的），然后执行 `docker compose up -d --force-recreate caddy`：

```caddyfile
www.zentic.sh {
	redir https://zentic.sh{uri} permanent
}
```

## 日常运维

**升级：** 先按第 1 步发布新镜像。用 `latest` 时直接执行下面的命令；用固定 tag 时先改 `.env`。

```bash
docker compose pull && docker compose up -d
```

只有镜像变了的容器会被重建。

**回滚：** 把 `.env` 里对应的 `*_IMAGE` 改回之前的 tag（每次发布都有一个不会被覆盖的 `sha-...` tag），再执行同一条命令。hub 的数据库迁移只能向前，回滚 hub 还要恢复升级前的数据库备份。

**备份 hub 数据库**（升级 hub 之前先做）：

```bash
docker compose exec -T hub-db pg_dump -U zentlink zentlink_hub > hub-backup-$(date +%F).sql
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
| `zentlink_caddy_data` | 证书 | 自动重新申请 |
| `zentlink_hub_db` | hub 的全部数据 | 账号、App 凭据、配置历史全部丢失 |
| `zentlink_daemon_home` | daemon 身份和 agent 登录 | 所有设备要重新配对，agent 要重新登录 |
| `zentlink_plugins_site` | 发布的插件目录 | 下一次构建重新生成 |
| `zentlink_plugins_src` | `zentlink-plugins` 的克隆 | 下一次构建重新克隆 |

`docker compose down` 是安全的，**不要加 `-v`**。

**从本机构建切换到发布的 daemon 镜像**（这个仓库在 daemon 改为 CI 构建之前部署的服务器）：拉取新的 `compose.yml` 后，旧的 `.env` 里只有 `DAEMON_BASE_IMAGE`，daemon 会去拉不存在的 `zentlink-daemon:latest`。先按第 1 步跑一次 Daemon image，然后在 `.env` 里加上 `DAEMON_IMAGE=ghcr.io/debin-ge/zentlink-daemon:<tag>-r<运行编号>`，删掉 `DAEMON_BASE_IMAGE` 和 `DAEMON_AGENT_PACKAGES`，再执行升级命令。daemon 重启时，它上面正在跑的 agent 会被中断。

**从 `home-builder` 切换到官网镜像**（官网改为 CI 构建之前部署的服务器）：先确认 `zentlink-home` 的 Image 工作流成功跑过一次，并且包已改成 Public（见第 1 步）。拉取新的 `compose.yml` 后，`.env` 里的 `HOME_REPO`、`HOME_REF`、`HOME_BUILD_INTERVAL` 已经用不到，可以删掉。然后执行：

```bash
docker compose up -d
```

`caddy` 的挂载变了，会被重建，在线的 relay 连接会断开一次。旧的 `home-builder` 容器不在 `compose.yml` 里了，Compose 不会再管它，手动删掉：

```bash
docker rm -f zentlink-home-builder-1
```

用第 3 步的命令确认官网正常后，删掉它留下的卷：

```bash
docker volume rm zentlink_home_site zentlink_home_src zentlink_home_npm_cache
```

**会断开连接的操作：** 重启或升级 `relay`、重建 `caddy`，都会让在线的 relay 连接断开一次，客户端会自动重连。修改 `.env` 里的域名后执行 `docker compose up -d`，用到该域名的容器（包括 `caddy`）会自动重建。

## 客户开通

付费客户一台独立的主机，上面只跑 `daemon`，连控制平面上的 relay 和 hub。`scripts/provision-tenant.sh` 负责建主机、启动 daemon、登记到 hub、生成配对链接，以及之后的查看、重新配对、升级和销户。

```bash
scripts/provision-tenant.sh create --org <slug> --provider <厂商> --image ghcr.io/debin-ge/zentlink:<版本>
```

```bash
scripts/provision-tenant.sh status --org <slug>
```

```bash
scripts/provision-tenant.sh pair --org <slug>
```

```bash
scripts/provision-tenant.sh upgrade --org <slug> --image <新版本>
```

```bash
scripts/provision-tenant.sh destroy --org <slug>
```

- **组织 API Key 只从环境变量读：** `create` 之前先 `read -rs ZENTLINK_HUB_API_KEY && export ZENTLINK_HUB_API_KEY`。Key 要带 `daemons:enroll` 权限。脚本不会把它写进任何文件，传到主机上走 SSH 标准输入。
- **`--image` 写固定版本。** beta 版本不会移动 `latest`。
- **租户主机在主机上构建 daemon 镜像。** `--image` 是 `zentlink` 仓库发布的 daemon 本体，脚本叠加 `compose.build.yml`，在主机上装 agent CLI，`upgrade` 时重新构建，所以每次升级也会装上最新的 agent CLI。
- **登记时授予 `hub.execute`。** hub 只把任务派给有这个权限的 daemon，脚本已经带上。daemon 在 hub 上的名称是 `zentlink-<slug>`。
- **台账在 `tenants/`：** 每个组织一个 `<slug>.env`，记录主机 ID、地址、镜像版本、daemon 密码、hub 上的 daemon ID。这是唯一记录"谁有云实例"的地方，不进 git，要加密备份。销户后移到 `tenants/archived/`。
- **同一个组织第二次 `create` 会被拒绝。** 开通中途失败时主机会保留（建主机和等 SSH 这两步失败除外），台账状态是 `creating`，排查后用 `destroy` 清理。
- **`upgrade` 失败不会停掉旧版本：** 镜像拉取或构建失败时，旧容器还在跑，脚本把 `.env` 改回原来的版本。
- **`destroy` 的顺序：** 先断开 hub（hub 把这台 daemon 标为 revoked，释放配额），再停 daemon、打快照、删主机。快照保留 7 天，到期日期打印在最后、也写进台账，到期后手动删除。daemon 已经起不来时，加 `--force` 跳过断开，然后到 hub 控制台手动吊销。

### 云厂商

`--provider <名称>` 加载 `scripts/lib/cloud-<名称>.sh`。每个厂商一个文件，实现同一组函数（建主机、等可连接、快照、删除等，接口写在 `scripts/lib/cloud-local.sh` 开头）。真实主机通过 SSH 操作：`ZENTLINK_SSH_USER`（默认 `root`）、`ZENTLINK_SSH_KEY`，部署目录 `/opt/zentlink`，主机公钥记在 `tenants/known_hosts`。

目前只有 `local`：把"主机"做成本机上的一个 compose 项目（`zentlink-tenant-<slug>`），连本机那套 relay 和 hub。用它在选定厂商之前把整个流程跑通。先按「本机运行」启动 relay 和 hub、构建 `zentlink:local`，然后：

```bash
scripts/provision-tenant.sh create --org acme --provider local --image zentlink:local
```

本机 provider 生成的配对链接指向 `localhost:<LOCAL_RELAY_PORT>`，只有本机的桌面应用能用。每个租户的 daemon 端口从 6801 开始分配。

## 本机运行

在自己的电脑上跑一套 relay 和 hub，用来联调，不经公网、不需要域名和证书。叠加 `compose.local.yml` 即可：Caddy 不启动，relay 和 hub 只在本机回环地址上开端口。

镜像还没发布到 GHCR 时，先用旁边的两个仓库在本机构建（假设它们和本目录同级）：

```bash
docker build -t zentlink-relay:local ../zentlink-relay
```

```bash
docker build -t zentlink-hub:local ../zentlink-hub
```

`.env` 这样写：

```dotenv
COMPOSE_FILE=compose.yml:compose.local.yml
COMPOSE_PROFILES=relay,hub
RELAY_IMAGE=zentlink-relay:local
HUB_IMAGE=zentlink-hub:local
HUB_DB_PASSWORD=<openssl rand -hex 24 的输出>
# 端口被占用时改这两项，默认 4000 和 3000
# LOCAL_RELAY_PORT=4000
# LOCAL_HUB_PORT=3000
```

然后 `docker compose up -d`。

- relay：`127.0.0.1:4000`，不带 TLS。
- hub：`http://localhost:3000`。三个 `HUB_BOOTSTRAP_*` 留空时，第一次打开页面会引导你创建管理员账号。
- **hub 必须用 `localhost` 打开，不能用 `127.0.0.1`。** Hub 只接受来自自己公开地址（本机模式下是 `http://localhost:<端口>`）的浏览器请求，用 `127.0.0.1` 打开时页面能加载，但创建账号会失败，提示 “Hub couldn't finish the first account setup”。

本机一般不需要 `daemon` 这个 profile：Zentlink 桌面应用自带 daemon（要在容器里跑一个，见下面的「本机跑 daemon」）。让桌面应用的 daemon 使用本机 relay，在 `~/.zentlink/config.json` 的 `daemon.relay` 里设置 `"endpoint": "localhost:4000"` 和 `"useTls": false`，重启应用后生效。登记到本机 hub 用 `zentlink hub login http://localhost:3000`。

本机模式下 relay 只有这台电脑自己能连上，手机扫配对码连不到它。要让手机连，需要一个手机能访问到的 relay 地址，也就是服务器上的那套。

本机模式不启动 Caddy，`plugins` 和 `home` 在这里没有入口。本地看官网，在 `zentlink-home` 里运行 `npm run dev`。

### 本机跑 daemon（联调 hub 登记和开通脚本）

需要一个和服务器上一样、跑在容器里的 daemon 时，再加上 `daemon` profile。先在本机构建 daemon 基础镜像（第一次约 15 分钟）：

```bash
docker build -t zentlink:local -f ../zentlink/docker/base/Dockerfile ../zentlink
```

`.env` 在上面的基础上改两行、加两行：

```dotenv
COMPOSE_FILE=compose.yml:compose.build.yml:compose.local.yml
COMPOSE_PROFILES=relay,hub,daemon
DAEMON_BASE_IMAGE=zentlink:local
DAEMON_PASSWORD=<openssl rand -hex 24 的输出>
```

然后 `docker compose up -d --build`。`compose.local.yml` 对 daemon 做了三件事：

- 构建时不去远端拉基础镜像（`zentlink:local` 只在本机）。
- 配对链接指向 `localhost:<LOCAL_RELAY_PORT>`，不带 TLS，本机的桌面应用能用它配对。
- 加一个 `daemon-hub-forward` 容器，在 daemon 的网络里把 `http://localhost:<LOCAL_HUB_PORT>` 转到 hub。CLI 只允许 `localhost` 用 HTTP 连 hub，daemon 之后也一直用登记时的地址，所以 daemon 必须用和浏览器相同的 `http://localhost:<端口>` 登记。daemon 容器单独重启后，转发容器约 30 秒内会自己恢复。

登记到本机 hub。先在 hub 控制台生成组织 API Key，然后：

```bash
read -rs ZENTLINK_HUB_API_KEY && export ZENTLINK_HUB_API_KEY
```

```bash
docker compose exec -e ZENTLINK_HUB_API_KEY --user zentlink daemon zentlink hub connect http://localhost:3000 --permission hub.execute
```

端口改过的话，把 `3000` 换成 `LOCAL_HUB_PORT`。hub 只把任务派给有 `hub.execute` 权限的 daemon，登记时不加这个权限，daemon 在线但不会接单；事后补授权用 `zentlink hub permissions grant hub.execute`。

**`docker compose build` 报 `Cannot load builder default` 或去 Docker Hub 拉 `zentlink:local`：** Docker Desktop 上 compose 有时会用名为 `default` 的上下文，它指向不存在的 `/var/run/docker.sock`。在命令前加 `DOCKER_CONTEXT=desktop-linux`，或者 `export` 它。

## 从旧的分仓库部署迁移

之前每个仓库各有一套部署（`zentlink-relay/relay-deploy`、`zentlink/docker/deploy`），都是在服务器上从源码构建。迁移步骤：

1. 按上面第 1、2 步准备好 `.env`，**先不要启动**，先确认镜像都能拉到：

```bash
docker compose pull
```

2. 可选：把旧 relay 的证书带过来，省去重新申请。

```bash
docker run --rm -v relay-deploy_caddy_data:/from -v zentlink_caddy_data:/to alpine cp -a /from/. /to/
```

3. 如果旧的 daemon 部署过，把它的身份和 agent 登录带过来，否则所有设备要重新配对：

```bash
docker run --rm -v deploy_zentlink_home:/from -v zentlink_daemon_home:/to alpine cp -a /from/. /to/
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
