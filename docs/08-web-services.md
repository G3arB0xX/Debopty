# Web 服务部署（自编译 Caddy、DERPer 与 Ferron）

本文档介绍如何手动部署 Go 编译环境、自编译带有高级插件的 Caddy Web 服务器、Tailscale DERPer 隐身中继节点，以及部署官方标准版 Ferron Web 服务器。

**前提条件**：root 权限，Debian 10+

---

## 1. Go 语言编译环境部署

编译 Caddy 及其扩展插件需要 Go 语言开发环境。

### 1.1 下载并安装 Go

```bash
# 获取最新版本号
GO_DOMAIN="go.dev"
# 中国大陆可使用：GO_DOMAIN="golang.google.cn"
LATEST_GO=$(curl -s "https://${GO_DOMAIN}/VERSION?m=text" | head -n 1)
if [ -z "$LATEST_GO" ]; then
    LATEST_GO="go1.22.1"
fi
echo "Go 目标版本: $LATEST_GO"

# 下载 Go 归档包
DOWNLOAD_URL="https://${GO_DOMAIN}/dl/${LATEST_GO}.linux-amd64.tar.gz"
curl -fsSL "$DOWNLOAD_URL" -o /tmp/go.tar.gz

# 清理并安装至 /usr/local/go
rm -rf /usr/local/go
tar -C /usr/local -xzf /tmp/go.tar.gz
rm -f /tmp/go.tar.gz
```

写入 `/etc/profile.d/golang.sh`：

```bash
# Go 编译环境 PATH
export PATH=$PATH:/usr/local/go/bin
```

```bash
chmod +x /etc/profile.d/golang.sh
source /etc/profile.d/golang.sh

# 验证安装
go version
```

---

## 2. 自编译 Caddy (集成 layer4 / naiveproxy / cloudflare 插件)

通过 `xcaddy` 在本地编译 Caddy，集成以下生产用核心插件：
- `caddy-l4`：支持第四层 (TCP/UDP) 转发与协议分流。
- `cloudflare`：支持 Cloudflare DNS API 验证（用于 ACME 自动申请通配符证书）。
- `forwardproxy (naive)`：支持 NaiveProxy 代理协议。

### 2.1 编译 Caddy

推荐使用非 root 用户身份进行编译，以避免权限滥用风险。

```bash
# 1. 安装 xcaddy 编译工具
go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest

# 2. 将编译工具复制到全局可执行目录
cp ~/go/bin/xcaddy /usr/local/bin/

# 3. 创建临时编译目录并执行 xcaddy 构建
BUILD_DIR="/tmp/caddy_build"
mkdir -p "$BUILD_DIR" && cd "$BUILD_DIR"

# 国内环境可注入 Go 代理以加速编译依赖拉取：
# export GOPROXY=https://goproxy.cn,direct

xcaddy build \
    --with github.com/mholt/caddy-l4 \
    --with github.com/caddy-dns/cloudflare \
    --with github.com/caddyserver/forwardproxy@caddy2=github.com/klzgrad/forwardproxy@naive

# 4. 将编译好的二进制移动至系统目录
mv ./caddy /usr/bin/caddy
chmod +x /usr/bin/caddy
cd /tmp && rm -rf "$BUILD_DIR"
```

### 2.2 配置特权权限（Cap_Net_Bind_Service）

为了安全起见，我们不应以 root 用户运行 Web 服务。使用 Linux Capabilities 机制，使得 Caddy 在非特权用户下依然能够绑定 `80` 和 `443` 端口。

```bash
setcap cap_net_bind_service=+ep /usr/bin/caddy
```

### 2.3 创建运行用户与目录结构

```bash
# 创建无登录权限的系统用户与同名组
if ! id -u caddy >/dev/null 2>&1; then
    groupadd --system caddy
    useradd -r -g caddy -s /usr/sbin/nologin caddy
fi

# 创建配置与数据存储目录
mkdir -p /etc/caddy /etc/ssl/caddy /usr/share/caddy /var/lib/caddy
chown -R caddy:caddy /etc/caddy /etc/ssl/caddy /usr/share/caddy /var/lib/caddy

# 写入默认演示配置
echo "<h1>Caddy Standard Landing Page</h1>" > /usr/share/caddy/index.html
```

写入 `/etc/caddy/Caddyfile`：

```
# 默认 HTTP 演示站点
:80 {
    root * /usr/share/caddy
    file_server
}
```

### 2.4 配置 Systemd 服务与安全沙盒

写入 `/etc/systemd/system/caddy.service`：

```ini
[Unit]
Description=Caddy Web Server
After=network.target network-online.target
Requires=network-online.target

[Service]
# Type=notify: Caddy 支持 sd_notify，可准确判断服务就绪
Type=notify
User=caddy
Group=caddy
ExecStart=/usr/bin/caddy run --environ --config /etc/caddy/Caddyfile
ExecReload=/usr/bin/caddy reload --config /etc/caddy/Caddyfile --force
Restart=on-failure
LimitNOFILE=1048576
# 非 root 绑定 80/443 端口
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
# 安全沙盒
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
ReadWritePaths=/var/lib/caddy /etc/ssl/caddy

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload
systemctl enable --now caddy
```

### 2.5 放行防火墙规则

参考 [02-security-hardening.md](02-security-hardening.md) 的 nftables 配置，放行 80 与 443 端口：

写入 `/etc/nftables.d/debopti/Caddy_Web.nft`（规则结构参见 [templates/security/rule_template.nft](../templates/security/rule_template.nft)）：

```nft
table inet filter {
    chain input {
        # 放行 Caddy HTTP/HTTPS（含 QUIC/HTTP3 的 UDP 443）
        tcp dport { 80, 443 } accept comment "Caddy_Web"
        udp dport { 80, 443 } accept comment "Caddy_Web"
    }
}
```

```bash
systemctl reload nftables
```

---

## 3. Ferron 3 Web 服务器部署

Ferron 3（3.0+）是一款使用 Rust 编写的高性能 Web 服务器，已从 KDL 切换为原生 `.conf` 配置语法，支持 `ferron run` / `validate` / `doctor` CLI、SIGHUP 无损热重载以及内置 Cloudflare DNS-01 ACME 自动证书（无需再额外安装外部 `/usr/local/bin/lego` 与 `debopti-lego-renew.timer`）。

### 3.1 添加官方 APT 仓库并安装 `ferron3`

```bash
apt-get install -y curl gnupg2 ca-certificates lsb-release debian-archive-keyring

# 下载 Ferron 官方 PGP 签名密钥并转换为 gpg 格式
KEYRING="/usr/share/keyrings/ferron-keyring.gpg"
curl -fsSL "https://deb.ferron.sh/signing.pgp" | gpg --dearmor -o "$KEYRING" --yes

# 注入官方软件源
codename=$(lsb_release -cs)
echo "deb [signed-by=$KEYRING] https://deb.ferron.sh $codename main" | \
    tee /etc/apt/sources.list.d/ferron.list > /dev/null

# 更新源并安装 Ferron 3 包
apt-get update -y
apt-get install -y ferron3
```

> 若此前部署过外部 Lego，可通过 `debopty app uninstall lego` 退役旧版二进制与续期定时器。

### 3.2 标准化 `.conf` 配置、路由兼容规则与 UDS 上游

Ferron 3 主配置统一存放于 `/etc/ferron/ferron.conf`（完整模板参见 [templates/apps/ferron/ferron.conf](../templates/apps/ferron/ferron.conf)），ACME 凭据（如 `CF_API_TOKEN`）独立存放于 `/etc/ferron/acme.env`（权限 `0600`）。

```bash
mkdir -p /etc/ferron /var/www/ferron /var/log/ferron
```

写入 `/etc/ferron/ferron.conf` 基础骨架：

```conf
* {
    # 硬化 VPS 默认不启用 io_uring；仅在确认内核允许时取消注释
    # io_uring
    log "/var/log/ferron/access.log"
    error_log "/var/log/ferron/error.log"
    # 启用 TLS 后可取消注释；切勿再叠加旧版 *:80 { ... } 块
    # https_redirect true
}

:80 {
    root "/var/www/ferron"
}
```

```bash
echo "<h1>Ferron Default Web Page</h1>" > /var/www/ferron/index.html
chown -R ferron:ferron /var/www/ferron /etc/ferron /var/log/ferron
```

#### Ferron 3 原生 ACME 与路由兼容陷阱

启用原生 Cloudflare DNS-01 ACME 与子路径反代时，必须遵守以下 4 条规则：

1. **自动 HTTPS 跳转与端口绑定**：全局设置 `https_redirect true` 后，不带端口的域名块会自动监听 `:80`（明文 308 跳转）和 `:443`（TLS）；**切勿**再叠加旧版 `*:80 { ... }` 块，否则 80 端口会误走 TLS 握手导致失败。
2. **根路径跳转作用域**：顶层或 `location "/"` 内的 `status 3xx` 规则会被所有子路径继承且先于 `proxy` 执行。仅需根路径跳转时，必须显式限定 `url "/"`：
   ```conf
   status 302 url "/" location "/ui/v2"
   ```
3. **子路径前缀默认剥离**：Ferron 3 的 `location "/prefix"` 默认会**剥离**匹配到的前缀（与 Ferron 2 相反），反代子路径时必须在 `upstream` URL 末尾补回同名前缀：
   ```conf
   location "/ui/v2" {
       proxy {
           upstream "http://127.0.0.1:3000/ui/v2"
       }
   }
   ```
4. **无尾斜杠叶子端点**：对 `/.well-known/matrix/client`、`/ui/v2/login`、`/sfu/get` 等无尾斜杠叶子端点，应在父级目录前缀切分（如 `location "/.well-known/matrix"`、`location "/sfu"`），避免剥离余量被归一化为 `/` 后向后端多拼一个末尾斜杠，引发 404 或 Next.js 308 重定向死循环。

原生 Cloudflare DNS-01 域名块示例（凭据通过 `/etc/ferron/acme.env` 注入 `CF_API_TOKEN`）：

```conf
example.com {
    tls {
        provider acme
        challenge dns-01
        contact "admin@example.com"
        dns {
            provider cloudflare
            api_key "{{env.CF_API_TOKEN}}"
        }
    }
    status 302 url "/" location "/ui/v2"
    location "/ui/v2" {
        proxy {
            upstream "http://127.0.0.1:3000/ui/v2"
        }
    }
}
```

#### Unix Domain Socket (UDS) 标准反代上游

为避免容器应用在本机暴露多余 TCP 回环端口，`debopty` 统一通过 `/etc/tmpfiles.d/ferron-upstreams.conf`（模板参见 [templates/apps/ferron/ferron-upstreams.tmpfiles.conf](../templates/apps/ferron/ferron-upstreams.tmpfiles.conf)）创建共享套接字目录：

```conf
d /run/ferron-upstreams 0750 apps ferron -
```

```bash
systemd-tmpfiles --create /etc/tmpfiles.d/ferron-upstreams.conf
```

在 `/etc/ferron/ferron.conf` 中使用 `unix` 指向对应容器套接字（支持 Gitea、Tuwunel、Readeck、OpenList）：

```conf
git.example.com {
    proxy {
        upstream "http://localhost" {
            unix "/run/ferron-upstreams/gitea.sock"
        }
    }
}
```

### 3.3 部署 Systemd Override（SIGHUP 热重载与沙盒加固）

由于主配置位于 `/etc/ferron/ferron.conf` 且需要挂载 `/etc/ferron/acme.env` 与 `/run/ferron-upstreams`，需部署 `/etc/systemd/system/ferron.service.d/override.conf`（完整模板参见 [templates/apps/ferron/ferron.service.override.conf](../templates/apps/ferron/ferron.service.override.conf)）：

> Systemd Override 机制：`ExecStart=` 和 `ExecReload=` 首行留空用于清除父单元默认值，再写入 Ferron 3 启动与 `SIGHUP` 热重载指令。

```ini
[Service]
ExecStart=
ExecStart=/usr/bin/ferron run -c /etc/ferron/ferron.conf
ExecReload=
ExecReload=/bin/kill -HUP $MAINPID
EnvironmentFile=-/etc/ferron/acme.env
ReadWritePaths=/run/ferron-upstreams
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
```

校验并加载配置：

```bash
ferron validate -c /etc/ferron/ferron.conf
ferron doctor -c /etc/ferron/ferron.conf
systemctl daemon-reload
systemctl enable --now ferron
# 后续变更配置后执行无损热重载：
systemctl reload ferron
```

### 3.4 运维免密 sudoers（`debopti-ferron`）

为便于维护用户以非 root 身份校验配置、查看日志与热重载服务，可将主用户名填入并部署 `/etc/sudoers.d/debopti-ferron`（权限 `0440`，模板参见 [templates/apps/ferron/sudoers.d/debopti-ferron](../templates/apps/ferron/sudoers.d/debopti-ferron)）：

```sudoers
myuser ALL=(root) NOPASSWD: /usr/bin/systemctl reload ferron
myuser ALL=(root) NOPASSWD: /usr/bin/systemctl restart ferron
myuser ALL=(root) NOPASSWD: /usr/bin/systemctl status ferron
myuser ALL=(root) NOPASSWD: /usr/bin/systemctl is-active ferron
myuser ALL=(root) NOPASSWD: /usr/bin/ferron validate *
myuser ALL=(root) NOPASSWD: /usr/bin/ferron doctor *
myuser ALL=(root) NOPASSWD: /usr/bin/journalctl -u ferron
myuser ALL=(root) NOPASSWD: /usr/bin/journalctl -u ferron *
```

```bash
chmod 440 /etc/sudoers.d/debopti-ferron
visudo -cf /etc/sudoers.d/debopti-ferron
```

---

## 4. Tailscale DERPer 隐身中继节点

DERPer 以非 root 系统用户 `derper` 运行。上游要求显式传入 `-c` 指定节点密钥配置文件路径，否则进程会立即退出。

### 4.1 编译与目录准备

```bash
# 需已安装 Go（参见 §1）
TS_VER="v1.94.2"
BUILD_DIR="/tmp/derper_build"
mkdir -p "$BUILD_DIR"
git clone --depth 1 -b "$TS_VER" https://github.com/tailscale/tailscale.git "$BUILD_DIR/tailscale"
cd "$BUILD_DIR/tailscale/cmd/derper"
go build -o /usr/bin/derper
chmod +x /usr/bin/derper

# 运行目录（节点密钥与 TLS 证书均存放于此）
mkdir -p /opt/derper/certs
```

获取公网 IPv4（将用于 `-hostname` 与证书 SAN）：

```bash
YOUR_IP=$(curl -s4 --connect-timeout 3 ifconfig.me || echo "127.0.0.1")
```

> **不要**用 openssl 手动预生成 IP 证书。Go 要求 IP 证书必须包含 SAN 扩展，仅靠 CN 会导致 derper 启动失败。上游 derper 在 `--certmode manual` 且 `-hostname` 为 IP 时，会在证书文件不存在时自动生成含正确 SAN 的自签证书。

若曾用旧方法生成过无效证书，安装前需清理：

```bash
rm -f "/opt/derper/certs/${YOUR_IP}.crt" "/opt/derper/certs/${YOUR_IP}.key"
```

### 4.2 创建运行用户

```bash
if ! id -u derper >/dev/null 2>&1; then
    useradd -r -s /usr/sbin/nologin derper
fi
chown -R derper:derper /opt/derper
```

### 4.3 配置 Systemd 服务

写入 `/etc/systemd/system/derper.service`（完整模板参见 [templates/apps/derper/derper.service](../templates/apps/derper/derper.service)，将 `{{DERPER_HOSTNAME}}` 与 `{{DERPER_CERT_DIR}}` 替换为实际值）：

```ini
[Unit]
Description=Tailscale DERP Relay Server Stealth
After=network.target

[Service]
Type=simple
User=derper
Group=derper
WorkingDirectory=/opt/derper
ExecStart=/usr/bin/derper -c /opt/derper/derper.key -a :34781 -hostname YOUR_IP -certmode manual -certdir /opt/derper/certs -stun -http-port -1 -verify-clients=false
Restart=on-failure
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
ProtectSystem=full
ProtectHome=true
PrivateTmp=true
NoNewPrivileges=true
ReadWritePaths=/opt/derper

[Install]
WantedBy=multi-user.target
```

> 首次启动时，derper 会在 `/opt/derper/derper.key` 自动生成节点私钥 JSON 文件，并在 `/opt/derper/certs/${YOUR_IP}.crt` 自动生成含 IP SAN 的 TLS 证书。`ReadWritePaths` 确保在 `ProtectSystem=full` 沙盒下仍可写入上述路径。启动日志会输出 DERPMap 所需的 `CertName` 字段。

```bash
systemctl daemon-reload
systemctl enable --now derper
systemctl status derper
journalctl -u derper -n 30 --no-pager
```

### 4.4 放行防火墙

```bash
# TCP 34781（DERP 中继）与 UDP 3478（STUN）
# 规则结构参见 templates/security/rule_template.nft
systemctl reload nftables
```

### 4.5 卸载 DERPer

```bash
systemctl stop derper
systemctl disable derper
rm -f /etc/systemd/system/derper.service /usr/bin/derper
rm -rf /opt/derper
id -u derper >/dev/null 2>&1 && userdel derper
```

---

## 5. 卸载服务

### 5.1 卸载 Caddy

```bash
systemctl stop caddy
systemctl disable caddy
rm -f /etc/systemd/system/caddy.service /usr/bin/caddy
rm -rf /etc/caddy /usr/share/caddy /etc/ssl/caddy /var/lib/caddy
rm -f /etc/nftables.d/debopti/Caddy_Web.nft
systemctl reload nftables
id -u caddy >/dev/null 2>&1 && userdel caddy
```

### 5.2 卸载 Ferron 3

```bash
systemctl stop ferron
systemctl disable ferron
apt-get purge -y ferron3
rm -f /etc/apt/sources.list.d/ferron.list /usr/share/keyrings/ferron-keyring.gpg
rm -f /etc/sudoers.d/debopti-ferron /etc/tmpfiles.d/ferron-upstreams.conf
rm -rf /etc/ferron/ferron.conf /etc/ferron/acme.env /var/www/ferron /etc/systemd/system/ferron.service.d
# 若确认无 Podman/容器共享证书需求，可按需清理 /etc/ferron/certs 及 /etc/ferron
systemctl daemon-reload
```
