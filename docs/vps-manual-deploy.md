# VPS 手动部署完整流程

> **当前状态：** 镜像还未发布到 GHCR。本文档描述的是**正式发布后**的流程。
>
> 发布前的临时方案见文末「发布前的临时部署方案」。

假设你购买了一台云服务器，操作系统是 Ubuntu 22.04/24.04 或 Debian 12。

## 准备工作（本机）

### 1. 准备部署文件

```bash
cd zentlink-deploy
git pull  # 确保是最新版本
```

### 2. 准备域名 DNS

在域名服务商那里添加两条 A 记录，指向 VPS 的公网 IP：

```
relay.zentic.sh   A   <VPS_IP>
hub.zentic.sh     A   <VPS_IP>
```

等待 DNS 生效（1-10 分钟，可以用 `dig relay.zentic.sh` 检查）。

### 3. 准备 Hub API Key

在 hub 控制台：
1. 进入组织设置
2. API Keys → Create API Key
3. 权限选择 `daemons:enroll`
4. 复制生成的 key（`zentlink_pk_...`）

```bash
# 临时保存（不进 git）
read -rs ZENTLINK_HUB_API_KEY
# 粘贴 key，回车
export ZENTLINK_HUB_API_KEY
```

## VPS 初始化

### 1. SSH 登录

```bash
ssh root@<VPS_IP>
```

如果用密钥：

```bash
ssh -i ~/.ssh/your_key root@<VPS_IP>
```

### 2. 安装 Docker

Ubuntu/Debian：

```bash
# 卸载旧版本
apt-get remove docker docker-engine docker.io containerd runc 2>/dev/null || true

# 安装依赖
apt-get update
apt-get install -y ca-certificates curl gnupg lsb-release

# 添加 Docker 官方 GPG key
mkdir -p /etc/apt/keyrings
curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg

# 添加 Docker 仓库
echo \
  "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu \
  $(lsb_release -cs) stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null

# 安装 Docker
apt-get update
apt-get install -y docker-ce docker-ce-cli containerd.io docker-compose-plugin

# 验证
docker --version
docker compose version
```

国内服务器加速（可选）：

```bash
mkdir -p /etc/docker
cat > /etc/docker/daemon.json <<'EOF'
{
  "registry-mirrors": [
    "https://docker.mirrors.ustc.edu.cn",
    "https://hub-mirror.c.163.com"
  ]
}
EOF
systemctl restart docker
```

### 3. 配置防火墙

```bash
# Ubuntu/Debian with ufw
ufw allow 22/tcp    # SSH
ufw allow 80/tcp    # HTTP (Caddy 自动申请证书需要)
ufw allow 443/tcp   # HTTPS
ufw --force enable

# 或者 CentOS/RHEL with firewalld
firewall-cmd --permanent --add-service=http
firewall-cmd --permanent --add-service=https
firewall-cmd --permanent --add-service=ssh
firewall-cmd --reload
```

云厂商控制台也要开放这三个端口。

## 部署 Relay + Hub（控制平面）

### 1. 上传部署文件

在**本机**执行：

```bash
cd zentlink-deploy

# 上传核心文件
scp compose.yml Caddyfile root@<VPS_IP>:/opt/zentlink/
# 或用密钥
scp -i ~/.ssh/your_key compose.yml Caddyfile root@<VPS_IP>:/opt/zentlink/
```

### 2. 创建 .env

在 **VPS** 上：

```bash
cd /opt/zentlink
cat > .env <<'EOF'
COMPOSE_PROFILES=relay,hub

# 这台机器用作控制平面，从 GHCR 拉取已发布的镜像
RELAY_IMAGE=ghcr.io/debin-ge/zentlink-relay:0.16.0-beta.2
HUB_IMAGE=ghcr.io/debin-ge/zentlink-hub:0.11.0

RELAY_DOMAIN=relay.zentic.sh
HUB_DOMAIN=hub.zentic.sh

# Hub 数据库密码（用 openssl rand -hex 32 生成）
HUB_DB_PASSWORD=<运行 openssl rand -hex 32 的输出>

# Relay 和 Hub 相互访问用内部地址
RELAY_INTERNAL_ENDPOINT=relay:4000
HUB_INTERNAL_ORIGIN=http://hub:3000

# 首次启动：在浏览器完成管理员注册，这里留空
HUB_BOOTSTRAP_ORGANIZATION=
HUB_BOOTSTRAP_OWNER_EMAIL=
HUB_BOOTSTRAP_OWNER_PASSWORD=
EOF

chmod 600 .env
```

注意替换：
- 域名改成你自己的
- 镜像版本号改成最新的（见仓库 release 或 GHCR）
- 生成一个随机的数据库密码

### 3. 启动

```bash
docker compose up -d
```

### 4. 检查状态

```bash
docker compose ps
docker compose logs relay
docker compose logs hub
```

等待 Caddy 自动申请证书（首次约 1-2 分钟）：

```bash
docker compose logs caddy | grep -i certificate
```

看到类似 `certificate obtained successfully` 说明成功。

### 5. 验证

在本机浏览器访问：

- `https://relay.zentic.sh/health` 应返回 `{"status":"ok"}`
- `https://hub.zentic.sh` 应显示 Hub 首页

如果证书申请失败：
- 检查 DNS 是否生效
- 检查 80 端口是否开放
- 查看 `docker compose logs caddy`

### 6. Hub 首次设置

浏览器打开 `https://hub.zentic.sh`，按提示创建管理员账户、组织，然后：

1. 进入组织设置
2. API Keys → Create API Key
3. 权限选择 `daemons:enroll`
4. 复制生成的 key

## 部署 Daemon（客户独立主机）

### 方式一：用 provision-tenant.sh（推荐）

**前提：** 先实现一个云厂商的 provider（如 `scripts/lib/cloud-aliyun.sh`），或者手动建好主机后用 SSH transport。

在**本机**执行：

```bash
cd zentlink-deploy

# 设置 API Key
read -rs ZENTLINK_HUB_API_KEY
# 粘贴 key
export ZENTLINK_HUB_API_KEY

# 设置厂商和 SSH（如果用 SSH transport）
export ZENTLINK_CLOUD=aliyun    # 或 ssh
export ZENTLINK_SSH_KEY=~/.ssh/your_key

# 开通
./scripts/provision-tenant.sh create \
  --org customer1 \
  --provider aliyun \
  --image ghcr.io/debin-ge/zentlink:0.16.0-beta.2

# 脚本输出包括配对链接，直接发给客户
```

脚本会自动：
1. 创建主机
2. 等待 SSH 可连
3. 上传 compose.yml、compose.build.yml、Dockerfile.agents、.env
4. `docker compose up -d --build`（在主机上装 agent CLI，见 README「客户开通」）
5. 等待 daemon 健康
6. `zentlink hub connect https://hub.zentic.sh --permission hub.execute`
7. 生成配对链接

### 方式二：手动部署（开发/测试）

如果没有 provider 或想手动部署：

#### 1. 购买并初始化第二台 VPS

和控制平面一样：安装 Docker，配置防火墙（只需要 22）。

#### 2. 上传部署文件

在**本机**：

```bash
cd zentlink-deploy
scp compose.yml root@<DAEMON_VPS_IP>:/opt/zentlink/
```

#### 3. 创建 .env

在 **daemon VPS** 上：

```bash
cd /opt/zentlink
cat > .env <<'EOF'
COMPOSE_PROFILES=daemon

# Daemon image 工作流发布的镜像，写不会移动的 -r<运行编号> tag
DAEMON_IMAGE=ghcr.io/debin-ge/zentlink-daemon:0.16.0-beta.2-r1
DAEMON_HOSTNAME=zentlink-customer1
DAEMON_PASSWORD=<openssl rand -hex 24 的输出>

# daemon 主动连接控制平面的 relay
DAEMON_RELAY_ENDPOINT=relay.zentic.sh:443
DAEMON_RELAY_USE_TLS=true

# 配对链接里的 relay 地址（客户手机用）
RELAY_DOMAIN=relay.zentic.sh
EOF

chmod 600 .env
```

#### 4. 启动

```bash
docker compose up -d
```

第一次启动要拉取 daemon 镜像，服务器上不做构建。

#### 5. 检查

```bash
docker compose ps
docker compose logs daemon | tail -50
```

看到 `relay_control_connected` 说明已连上 relay。

#### 6. 登记到 Hub

```bash
# 用你在 Hub 生成的 API Key
read -rs ZENTLINK_HUB_API_KEY
# 粘贴
export ZENTLINK_HUB_API_KEY

docker compose exec -e ZENTLINK_HUB_API_KEY --user zentlink daemon \
  zentlink hub connect https://hub.zentic.sh --permission hub.execute
```

输出应该显示 `connected`，状态栏也会显示 `hub.execute`。

#### 7. 生成配对链接

```bash
docker compose exec --user zentlink daemon zentlink daemon pair --relay --json
```

把输出里的 `url` 字段发给客户。客户在手机上打开这个链接就能配对。

## 验证整个流程

### 1. Hub 控制台

访问 `https://hub.zentic.sh`，进入 Daemons 页面，应该能看到刚才登记的 daemon：

- 名称：`zentlink-customer1`
- 状态：`active`
- 权限：`hub.execute`

### 2. 配对测试

在手机或桌面客户端扫配对链接/二维码，应该能成功配对。

### 3. 派单测试（需要配置 trigger，任务 3）

在 Hub 控制台配置一个触发器（如 GitHub webhook），推送代码后 Hub 应该把任务派给这台 daemon。

## 日常运维

### 查看状态

```bash
# 控制平面
ssh root@<CONTROL_VPS_IP>
cd /opt/zentlink
docker compose ps
docker compose logs --tail 50 relay
docker compose logs --tail 50 hub

# Daemon
ssh root@<DAEMON_VPS_IP>
cd /opt/zentlink
docker compose ps
docker compose logs --tail 50 daemon
```

### 升级镜像

```bash
# 编辑 .env，改 *_IMAGE 的版本号
nano .env

# 重新拉取并重启
docker compose pull
docker compose up -d

# 检查
docker compose ps
```

用脚本升级客户 daemon：

```bash
./scripts/provision-tenant.sh upgrade \
  --org customer1 \
  --image ghcr.io/debin-ge/zentlink:0.17.0
```

### 重启服务

```bash
docker compose restart relay
docker compose restart hub
docker compose restart daemon
```

### 查看资源占用

```bash
docker stats
df -h
free -h
```

### 备份 Hub 数据库

```bash
docker compose exec hub-db pg_dump -U zentlink zentlink_hub | gzip > hub-backup-$(date +%F).sql.gz
```

### 清理旧镜像

```bash
docker image prune -a
```

## 故障排查

### Caddy 证书申请失败

```bash
docker compose logs caddy | grep -i error
# 常见原因：
# - DNS 未生效
# - 80 端口未开放
# - 域名已经在其他地方申请过证书（Let's Encrypt 限额）
```

### Daemon 连不上 Relay

```bash
docker compose logs daemon | grep -i relay
# 常见原因：
# - relay.zentic.sh:443 解析不到或无法访问
# - VPS 出口被限制
# - Relay 证书问题
```

### Hub 连接失败

```bash
docker compose exec --user zentlink daemon zentlink hub status
# 常见原因：
# - API Key 无效或权限不足
# - Hub 地址错误
# - Hub 服务未启动
```

### Daemon 不健康

```bash
docker compose logs daemon --tail 100
# 常见原因：
# - 构建失败（agent 包下载失败）
# - 内存不足（daemon 至少需要 2GB）
# - 文件系统只读
```

## 安全建议

1. **SSH 密钥认证**：禁用密码登录
   ```bash
   # /etc/ssh/sshd_config
   PasswordAuthentication no
   systemctl restart sshd
   ```

2. **限制 SSH 来源**（如果有固定 IP）
   ```bash
   ufw allow from <YOUR_IP> to any port 22
   ```

3. **自动更新安全补丁**
   ```bash
   apt-get install unattended-upgrades
   dpkg-reconfigure -plow unattended-upgrades
   ```

4. **定期备份**：Hub 数据库和 tenants/ 台账都要加密备份

5. **监控**：设置 Uptime 监控（如 UptimeRobot），异常时发邮件/短信

---

## 发布前的临时部署方案

**当前情况：** zentlink、zentlink-relay、zentlink-hub 的镜像还在各自仓库的 GitHub Actions 里构建，还没有发布到 GHCR。

### 在 VPS 上从源码构建

需要三个仓库：zentlink、zentlink-relay、zentlink-hub，和本仓库 zentlink-deploy 在同一级目录。

#### 1. VPS 要求

- **至少 4GB 内存**（构建 zentlink 基础镜像需要）
- **10GB+ 磁盘**
- Node.js 20+、Docker

#### 2. 克隆仓库

在 VPS 上：

```bash
mkdir -p /opt/workspace
cd /opt/workspace

# 克隆所有仓库
git clone https://github.com/debin-ge/zentlink.git
git clone https://github.com/debin-ge/zentlink-relay.git
git clone https://github.com/debin-ge/zentlink-hub.git
git clone https://github.com/debin-ge/zentlink-deploy.git
```

#### 3. 构建镜像

```bash
# 1. zentlink 基础镜像（约 15 分钟）
cd /opt/workspace/zentlink
docker build -t zentlink:local -f docker/base/Dockerfile .

# 2. relay（约 2 分钟）
cd /opt/workspace/zentlink-relay
docker build -t zentlink-relay:local .

# 3. hub（约 3 分钟）
cd /opt/workspace/zentlink-hub
docker build -t zentlink-hub:local .
```

#### 4. 修改 .env

在 `/opt/workspace/zentlink-deploy` 创建 `.env`：

```bash
cd /opt/workspace/zentlink-deploy

cat > .env <<'EOF'
COMPOSE_PROFILES=relay,hub

# 使用本地构建的镜像
RELAY_IMAGE=zentlink-relay:local
HUB_IMAGE=zentlink-hub:local

RELAY_DOMAIN=relay.zentic.sh
HUB_DOMAIN=hub.zentic.sh

HUB_DB_PASSWORD=<openssl rand -hex 32>

RELAY_INTERNAL_ENDPOINT=relay:4000
HUB_INTERNAL_ORIGIN=http://hub:3000

HUB_BOOTSTRAP_ORGANIZATION=
HUB_BOOTSTRAP_OWNER_EMAIL=
HUB_BOOTSTRAP_OWNER_PASSWORD=
EOF

chmod 600 .env
```

#### 5. 启动控制平面

```bash
docker compose up -d
```

然后按照上面「验证」部分的步骤检查。

#### 6. Daemon 构建（客户主机或本机测试）

在第二台 VPS 或本机：

```bash
cd /opt/workspace/zentlink
docker build -t zentlink:local -f docker/base/Dockerfile .

cd /opt/workspace/zentlink-deploy

cat > .env <<'EOF'
COMPOSE_FILE=compose.yml:compose.build.yml
COMPOSE_PROFILES=daemon

DAEMON_BASE_IMAGE=zentlink:local
DAEMON_IMAGE=zentlink-daemon:test
DAEMON_HOSTNAME=zentlink-test
DAEMON_PASSWORD=<openssl rand -hex 24>

DAEMON_RELAY_ENDPOINT=relay.zentic.sh:443
DAEMON_RELAY_USE_TLS=true
RELAY_DOMAIN=relay.zentic.sh
EOF

docker compose up -d --build
```

然后按上面的步骤登记到 Hub、生成配对链接。

### 用 provision-tenant.sh（本地 provider）

在本机测试整个流程，前提是本机已经按 README.md「本机运行」启动了 relay 和 hub：

```bash
cd zentlink-deploy

# 本机构建基础镜像
cd ../zentlink
docker build -t zentlink:local -f docker/base/Dockerfile .
cd ../zentlink-deploy

# 设置 API Key
read -rs ZENTLINK_HUB_API_KEY
export ZENTLINK_HUB_API_KEY

# 开通（约 15 秒）
./scripts/provision-tenant.sh create \
  --org test1 \
  --provider local \
  --image zentlink:local
```

脚本输出包含配对链接。这个链接指向 `localhost:4000`，只有本机的桌面应用能用。

**限制：** 本地 provider 生成的配对链接手机用不了，因为手机访问不到 `localhost`。要测试手机配对，必须用真实的公网 relay。

### 何时可以用 GHCR 镜像

等待以下 PR 合并并发布：
1. zentlink 仓库：发布 `ghcr.io/debin-ge/zentlink:<version>`
2. zentlink-relay 仓库：发布 `ghcr.io/debin-ge/zentlink-relay:<version>`
3. zentlink-hub 仓库：发布 `ghcr.io/debin-ge/zentlink-hub:<version>`

发布后，VPS 上只需 `docker compose pull`，不再需要源码和构建。

