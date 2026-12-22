# U30Air Linux 域名 HTTPS 远程访问配置指南

> 本文档面向需要「手机不安装 Tailscale、直接通过 HTTPS 域名安全远程管理 U30Air Linux 与发起 VoWiFi 通话」的场景，所有域名与 IP 均以占位符表示。

---

## 1. 面板原生 `:8443` HTTPS 引擎机制

自 `v1.1.0` 起，设备端 `/opt/mu300/bin/u30air-panel` 内置原生 TLS 1.2+ 监听器（默认 `0.0.0.0:8443`，可通过环境变量 `U30_TLS_LISTEN` 覆盖，设为 `off` 关闭）：

- **外部 CA 证书（优先加载并支持热重载）**：
  - 证书路径：`/etc/mu300/tls/cert.pem`（推荐 `chmod 644`）
  - 私钥路径：`/etc/mu300/tls/key.pem`（**必须** `chmod 600`，拒绝组写或他人可读）
  - 面板会在每次 TLS 握手前按文件大小与修改时间检测变更，证书续期后**无需重启 `u30air-webui`** 即自动生效；若新证书暂不合法，面板保留旧缓存证书并节流告警，避免服务中断。
- **自签证书（零配置兜底）**：
  - 若未放置外部证书，首次启动时自动生成 P-256 10 年期自签证书至 `/opt/u30air-webui/.tls-cert.pem` 与 `.tls-key.pem`（`0600`），SAN 自动覆盖 `localhost`、`u30air.local`、`U30_ALLOWED_HOSTS` 及本机全部接口 IP。
  - 查看当前证书来源与 SHA-256 DER 指纹（用于 App 证书钉扎）：
    ```bash
    sudo /opt/mu300/bin/u30air-panel tls-fingerprint --json
    ```

---

## 2. 方案 A（推荐）：公网域名 + 反向代理 / 隧道（手机免装 Tailscale）

由于随身路由器 5G 蜂窝网通常位于运营商 CGNAT 后无公网 IPv4，最稳妥的免 Tailscale 方案是利用你自有域名（如 `u30.example.com`）接入反向代理或加密隧道：

1. **在 U30 Air 放行自定义域名 `Host` 校验**（防 DNS Rebinding）：
   创建 systemd drop-in `/etc/systemd/system/u30air-webui.service.d/hosts.conf`：
   ```ini
   [Service]
   Environment=U30_ALLOWED_HOSTS=u30.example.com
   ```
   重载并重启面板（不影响 `mu300-vowifi` 通信服务）：
   ```bash
   sudo systemctl daemon-reload
   sudo systemctl restart u30air-webui
   ```
2. **在边缘入口终止公信 CA HTTPS（二选一）**：
   - **Cloudflare Tunnel（`cloudflared`）**：若隧道客户端与 U30 Air 运行在**同一台设备**，推荐直接回源 `http://127.0.0.1:8080`（避免自签证书触发 `502`）；若回源 `https://127.0.0.1:8443`，**必须**在 `cloudflared` `originRequest` 中配置 `caPool: /opt/u30air-webui/.tls-cert.pem` 及与证书 SAN 匹配的 `originServerName`（勿长期依赖关闭校验）。外部自动获得公信 HTTPS 证书且手机无需安装 Tailscale，建议叠加访问速率限制或 Zero Trust 策略。
   - **自有公网 VPS（Caddy / Nginx + FRP / WireGuard）**：VPS 用 Caddy/Nginx 自动申请 Let's Encrypt 证书并转发至经隧道可达的 U30 Air；配置务必透传 `Host: u30.example.com`、`Origin` 与 `X-Forwarded-Proto: https`。
   - **隐私边界说明**：任何在第三方边缘（如 Cloudflare）终止 TLS 的方案都会让代理节点接触解密后的 HTTP 请求内容（含登录口令/Bearer Token、eSIM 激活码与通话音频帧）；对隐私极度敏感的场景请优先采用自有 VPS 隧道或方案 B/C。
3. **在 U30Air App 配置中心添加端点**：
   - 地址填写 `https://u30.example.com`（若使用边缘标准 443 端口）
   - 信任模式选择 **「系统信任 CA（HTTPS）」**
   - 该端点会自动通过 App 的**可信携密传输核验**，允许自动登录、Bearer Token 续期、扫码写 eSIM 与实时 VoWiFi 通话。

---

## 3. 方案 B：设备本地托管公信 CA 证书（DNS-01 自动续期）

若你希望路由器 `:8443` 自身直接出示公信 CA 证书（例如经 IPv6 公网直连或内网 Split DNS 指向设备）：

1. 在电脑或路由器上使用 `acme.sh` 通过 DNS-01 验证签发证书（无需开放 80 端口）。
2. 将证书与私钥安装至指定路径并设置严格权限：
   ```bash
   sudo install -d -m 755 /etc/mu300/tls
   sudo install -m 644 fullchain.pem /etc/mu300/tls/cert.pem
   sudo install -m 600 privkey.pem /etc/mu300/tls/key.pem
   ```
3. 核对面板已热加载外部证书（`"source":"external"`）：
   ```bash
   sudo /opt/mu300/bin/u30air-panel tls-fingerprint --json
   ```
4. 续期 hook 仅需覆盖这两个文件（建议先写临时文件再 `mv` 原子替换），面板自动热重载。

---

## 4. 方案 C：立即可用的局域网 / Tailscale 自签钉扎

在尚未接入域名前，可立即启用 `:8443` 自签证书 + SHA-256 指纹钉扎（防局域网中间人窃听密码与语音 PCM）：

1. 在设备端运行 `sudo /opt/mu300/bin/u30air-panel tls-fingerprint --json` 获取 64 位小写十六进制 `sha256`。
2. 在 App 配置中心填写 `https://<设备局域网或Tailscale地址>:8443`。
3. 信任模式选择 **「证书 SHA-256 钉扎」** 并填入上述指纹。

---

## 5. 安全提醒

- 切勿在公开仓库、文档或截图中提交真实域名、设备公网/Tailscale IP、证书私钥或 Bearer Token。
- 面向公网暴露的域名端点务必使用强登录密码（面板已内置 5 次失败触发 `429` 限流保护）并保留 `Host` / `Origin` 严格校验。
- 若后续实测弱网远程 VoWiFi 延迟偏高，可按二期计划在后端新增轻量 WebSocket 二进制 PCM 流端点，无需改变现有 `:8443` 认证体系。
