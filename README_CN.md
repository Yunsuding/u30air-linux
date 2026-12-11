# U30Air Linux — ZTE U30 Air Ubuntu 24.04 LTS 独立发行版、全离线刷机套件与极轻量 Web 控制台

**[English](./README.md)** | **简体中文**

[![Offline CI](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml/badge.svg)](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-emerald.svg)](./LICENSE)
[![Ubuntu 24.04 LTS](https://img.shields.io/badge/Ubuntu-24.04.5_LTS_ARM64-E95420)](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2)
[![WebUI RAM](https://img.shields.io/badge/WebUI_RAM-~15_MB-06b6d4)](#为什么选择-u30air-linux)

把百元级 **中兴 ZTE U30 Air 5G 随身 Wi-Fi（紫光展锐 `Unisoc T760 / UMS9620`）** 改造成一台 **24×7 插电不鼓包、自带 Mihomo 双栈分流、支持短信验证码转发与可选网页端免读卡器 eSIM 写卡的随身 Ubuntu 24.04 ARM64 小服务器**。

由于早期上游 `mu300-linux` 已转向主攻 OpenWrt 分支，**U30Air Linux** 将经过实机长期验证的 **`Ubuntu 24.04.5 LTS + 展锐原厂 Linux 5.4.254 (v2026.10.27.2)`** 完整运行底座、跨平台离线刷机套件、改版 **Mihomo 透明代理**、**SQC 0mA 硬件旁路限充** 与仅占 `~15 MB` 内存的自研 `:8080` 控制台打包整合为一套 **100% 脱离上游在线依赖** 的独立维护发行版。

> [!IMPORTANT]
> - **SIM 卡硬件与改卡前提（国行必看）**：国行版 ZTE U30 Air 出厂无外置卡槽，主板两个卡位默认焊的是中兴官方内置双贴片云卡（国际版则自带外置 Nano 卡槽）。**本项目基于已拆掉原厂中兴贴片卡的改卡机实测验证**（例如：**SIM 1 换装自购物联网卡 / 改装 Nano 卡槽** + **SIM 2 改装 eSIM 小白卡或 Nano 卡槽插 `9eSIM` / `ESTK` / `5ber`**；仅改单卡/单卡槽的机器也可正常使用单卡全部功能）。纯 Ubuntu 下不含中兴原厂云卡激活/切网后台，**未在保留原厂中兴贴片卡的未改机上实测过蜂窝拨号**。
> - **机型支持边界**：本项目针对 **ZTE U30 Air** 实机深度打磨与长期验证。同芯片/同主板（`ums9620_2h10_feimao` / T760）的 **ZTE F50** 无内置锂电池且卡槽定义不同，暂未针对二阶段全套脚本实测；其它机型（如 V50）请勿直接套用。

---

## 为什么选择 `U30Air Linux`？

| 维度 | 原厂 Android 系统 | 早期 `mu300-linux` (Ubuntu + Cockpit) | **`U30Air Linux` (本项目独立发行版)** |
| :--- | :--- | :--- | :--- |
| **管理面板内存** | 封闭后台 | Cockpit `9090` 常驻 `110 MB+` | **纯 Python 标准库 `:8080` 面板仅占 `~15 MB`**（1.4 GB 小内存友好） |
| **长期离线维护** | 依赖原厂停更固件 | 上游转向 OpenWrt | **自带 Ubuntu 24.04 + k5.4 完整底座与 9 个 Release 黄金离线包** |
| **插电 24×7 防鼓包** | 默认长期满电充放 | 仅基础限充 | **`SQC 0mA` 零循环旁路 + `BQ2560x EN_HIZ` 免拔线自动放电回落** |
| **代理与双栈分流** | 无原生系统级分流 | 需手写 YAML 且缺双栈绑定 | **网页单/多订阅自适应融合 + IPv4/IPv6 按终端绑定 + 大核绑定 + 一键热升内核** |
| **双卡与 eSIM** | 无多号写入能力 | 仅单卡基础 AT | **可选卡 2 无损触点探测、45s 防失联热切、网页离线扫码写 `9eSIM`/`ESTK`/`5ber`** |
| **无网/弱网体验** | 简单管理页 | 加载较重 | **离线预编译 `app.css` (`6.5 KB` gzip) + 本地 `jsQR`，停机断网秒开** |

---

## 📸 界面预览 (Screenshots)

| **全局概览大盘（5G SA 信号 / 实时吞吐 / 0mA 旁路 / 快捷锁频）** | **免读卡器网页 eSIM 扫码写卡与多号管理 (`lpac` + 离线 `jsQR`)** |
| :---: | :---: |
| ![全局概览大盘](./docs/screenshots/overview.png) | ![免读卡器网页 eSIM 写卡](./docs/screenshots/esim-provisioning.png) |
| **5 步蜂窝自检、双卡在线热切、无损 8 触点探测与 5G 锁频** | **双槽短信验证码自动提取、Bark / Telegram 推送与 USSD / 保号** |
| ![双卡热切与 5G 锁频](./docs/screenshots/dual-sim-network.png) | ![短信验证码推送与 USSD](./docs/screenshots/sms-push.png) |
| **单/多订阅自适应 Mihomo 融合、`XUDP` 协议徽章与出口探测** | **Mihomo 内核与 Geo 规则库网页一键流式热升级 (`<1 MB` 内存)** |
| ![多订阅自适应代理分流](./docs/screenshots/vpn-routing.png) | ![Mihomo 与 Geo 在线热升级](./docs/screenshots/vpn-updater.png) |
| **在线终端管理、按设备 IPv4/IPv6 双栈分流与 `FM11NT08` NFC** | **SQC 0mA 零循环旁路、`BQ2560x HIZ` 免拔线放电与 8 温区矩阵** |
| ![在线终端与 NFC 一碰连](./docs/screenshots/wifi-clients.png) | ![硬件旁路限充与 8 区温控](./docs/screenshots/power-thermal.png) |

> 以上 8 张高清预览图均由最新 `U30Air Linux` 开源前端配合 100% 脱敏演示数据实景渲染。

---

## 🧭 我该从哪一步开始？

| 你当前设备所处状态 | 推荐入口 | 预计耗时 |
| :--- | :--- | :---: |
| **① 原厂 Android（尚未 Root）** | 先用浏览器打开仓库内离线图文指引 `standalone/upstream-installer/site/zh/install/index.html` 完成 Magisk Root，再走 **路径 A** | 15~25 分钟 |
| **② 原厂 Android（已安装 Magisk Root）** | 按下方 **[路径 A](#路径-a原厂-root-android--全离线刷入满血-ubuntu-2404)** 执行第 0~2 步（保命备份 NV → 刷底座 → 一键注入） | ~10 分钟 |
| **③ 已刷过早期 `mu300-linux` (Ubuntu 24.04 + k5.4)** | 若还没装过改版 VPN/Mihomo 离线包，跑一次 `provision_device.py --mode clean`；已有全套运行环境可直接走 **[路径 B](#路径-b已在运行-ubuntu-2404-底座--直接安装或热更新)** | ~1 分钟 |
| **④ 已经安装旧版 `U30Air Linux` / 面板** | 本地 `git pull` 后运行 `python deploy.py --with-runtime` 平滑热更新（保留 Wi-Fi、订阅与策略规则） | ~15 秒 |
| **⑤ 当前运行 OpenWrt 测试版** | 需先切回/恢复至原厂 Android（确保内核为展锐原厂 `5.4` 分支），再按 **路径 A** 全离线刷入 | ~15 分钟 |

---

## ✨ 核心特性（按使用场景分类）

### 1. 24×7 插电防鼓包与无人值守硬件精控
- **SQC 0mA 零循环旁路充电 + 免拔线自动放电回落 (`BQ2560x EN_HIZ`)**：直接编程展锐 `5.4` 充电芯片 `REG01`、`REG00 (EN_HIZ)` 与 `REG05` 看门狗；插着电源也能把超出阈值的满电（例如 `100% → 60%`）温和消耗回落至存储水位，达标瞬间锁死 `0mA` 外部 USB 直供，彻底避免长插鼓包。
- **无人值守服务器特性**：支持 **断电再来电自动开机 (`POWER_ON_CHARGER`)**、**夜间全熄灯零光污染**、**主动式 CPU Eco 低温档**（下线 `CPU7` + `1.5 GHz` 限频）、**仅 4G 省电驻网**、分场景 `WIFI_IDLE` 休眠保持 5G 蜂窝在线，以及 `journald` 8 MB 内存日志上限保护 3.9 GB eMMC。

### 2. Mihomo 透明代理与 IPv4 / IPv6 双栈按设备分流
- **零手写 YAML 配置**：在面板 **`VPN` → `订阅管理`** 中填入 1 个或多个 Clash / Mihomo 订阅即可开箱即用；多订阅会自动合成为独立策略组（如 `高速主力` + `住宅节点`），支持 24 小时差异化静默刷新与 39 种协议及 UDP/XUDP 能力标签展示。
- **双栈不漏流绑定**：在 **`Wi-Fi`** 页面为指定设备分配固定 IP 与策略组或 `DIRECT`，后端自动同步捕获终端 SLAAC 公网 IPv6 注入 `/128` 分流规则。
- **稳定与安全加固**：通过私有 Unix Socket（`/run/mu300-vpn/mihomo-control.sock`）毫秒切节点（零 TCP 控制端口暴露）；限定 Sniffer 端口为 `80, 443, 8443` 彻底消除面板 `502`；内置 **Mihomo 内核与 GeoIP/GeoSite 网页一键热升级**（流式 `<1 MB` 下载 + SHA256 + `mihomo -t` 预检）；自动置顶 `tailscaled` 与 UDP `3478` 直连保活；包含 `SO_MARK=0x2d0` 订阅直连自愈兜底。

### 3. 极轻量 `:8080` Web 控制台（`~15 MB` RAM）与射频 / Wi-Fi / NFC
- **纯 Python 3 标准库后端 + 离线静态前端**：`app.css` 预编译后仅 `6.5 KB`（gzip），全部前端资源走 `immutable` 本地强缓存，零外部 CDN 依赖。
- **12 个功能模块全覆盖**：`概览`、`移动网络`、`eSIM 写卡`、`短信`、`AT 终端`、`流量统计`、`Wi-Fi`、`VPN`、`电源和 CPU`、`系统`、`更新`、`备份`。
- **射频与无线调优**：5 步蜂窝健康诊断、**`n41` / `n78` / `n28` 一键锁频**、秒级重拨、8 温区热力矩阵、**8 核三段式网络流水线**（`CPU 0` 硬中断 + `CPU 1–3` RPS/RFS 软中断 + `CPU 4–7` Cortex-A76 大核 Mihomo + `memconservative` 内存瘦身）；支持 Wi-Fi 国家码切换（`CN`/`US`/`SG` 解锁 5GHz `149–165` 80 MHz 穿墙信道）、无线中继与 `FM11NT08` NFC 一碰连标签管理。

### 4. 双卡在线热切、短信验证码推送与免读卡器网页 eSIM 写卡
- **全功能蜂窝通信中心（单/双改卡通用）**：双槽适配短信收发与 4~8 位验证码自动提取、**Bark / Telegram Bot / Webhook 多通道推送**、来电识别（`+CLIP`）自动拒接通知、交互式 USSD（`*101#` 等）、信令保号拨号盘（DTMF）与流量配额预警。
- **双卡热切与网页写实体 eUICC（适用于双卡位改卡 / 焊贴片 eSIM 白卡或卡槽）**：独立卡 2 AT 代理（`mu300-atd4`/`atd5`），支持卡 1 不断网前提下对卡 2 执行 **8 脚物理触点 & `ISD-R` 无损探测**、45s 防失联自动回退切换上网卡、`30–300s` 闪切接码自动回切；内置 `lpac v2.3.0` + `mu300-euicc` PTY-AT 桥接与本地离线二维码识别（`BarcodeDetector` + `jsQR`），直接在网页粘贴/选图把海外 eSIM 写入 **`9eSIM` / `ESTK` / `5ber` / 英飞凌 U1–U6 小白卡**。

### 5. 全离线异机安全刷机与保命校准备份 (`standalone/`)
- **一机一备绝不串号**：跨平台 `backup_nv_windows.py` 在刷前导出并 SHA256 校验本机独有的 29 个 IMEI / 5G 射频校准与引导分区；刷机包现场从本机 Android 分区提取固件，绝不跨机覆盖校准数据。
- **一键拉取校验与国内镜像参数**：`fetch_offline_bundles.py` 免登录拉取 Release 资产、实时显示进度并逐字节校验 SHA256，支持 `--essential-only`（仅核心 ~231 MB）与 `--mirror` 代理前缀参数。

---

## 🚀 快速开始

### 路径 A：原厂 Root Android → 全离线刷入满血 Ubuntu 24.04

> 📖 **完整零门槛图文实操手册**：请先阅读 **[`docs/MANUAL_FLASH_AND_MAINTENANCE.md`](./docs/MANUAL_FLASH_AND_MAINTENANCE.md)**（含前置工具检查、国内加速下载与全部报错排查）。

```bash
# 1. 克隆仓库并安装电脑端依赖 (仅需 paramiko)
git clone https://github.com/Yunsuding/u30air-linux.git
cd u30air-linux
pip install -r requirements.txt

# 2. 下载并校验核心离线刷机底包 + 改版 VPN/Mihomo 包 (约 231 MB；全量 9 个包约 433 MB)
python standalone/fetch_offline_bundles.py --essential-only
# 若直连 GitHub 较慢，可传入你自己的代理前缀：
# python standalone/fetch_offline_bundles.py --essential-only --mirror https://your-gh-proxy.example/

# 3. 【第 0 步：Android Root 状态下】备份本机独有的 29 个 IMEI/射频校准分区 (必做！)
python standalone/backup_nv_windows.py
# Windows 用户可直接双击 standalone/01_备份新机校准分区_Android状态.cmd

# 4. 【第 1 步】解压 device-backups/offline-bundles/mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip
#    运行 start.cmd / start.sh：选 Ubuntu 24.04 + Kernel 5.4；Panel 与 VPN 均选 No，等待自动重启进 Ubuntu

# 5. 【第 2 步：进入 Ubuntu 后连接 192.168.78.1】全离线注入改版 VPN + 0mA 限充 + :8080 控制台
python standalone/provision_device.py --host 192.168.78.1 --mode clean
# Windows 用户可直接双击 standalone/02_一键注入满血系统_Ubuntu启动后.cmd
```

完成后打开浏览器访问 **`http://192.168.78.1:8080/`**（使用你的 Ubuntu 系统账号密码登录），接着对照 **[`docs/USER_GUIDE.md`](./docs/USER_GUIDE.md)** 的「首次登录 5 分钟必做清单」完成初始化配置。

---

### 路径 B：已在运行 Ubuntu 24.04 底座 → 直接安装或热更新

- **方式 1（已在设备本地安装 / 更新 WebUI）**：
  ```bash
  git clone https://github.com/Yunsuding/u30air-linux.git /tmp/u30air-linux
  cd /tmp/u30air-linux
  sudo bash install.sh --all -y
  ```
- **方式 2（从电脑端 SFTP 一键部署与同步运行时）**：
  ```bash
  cp .env.example .env      # 填入设备 SSH_PASSWORD（默认连接 192.168.78.1）
  python deploy.py --with-runtime
  ```
  > 若现有设备从早期 `mu300-linux` 迁移而来且尚未安装本项目的改版 VPN + Mihomo 离线引擎，请先运行一次路径 A 第 5 步的 `provision_device.py --host 192.168.78.1 --mode clean`。

---

## 📚 文档与指南导航

| 文档 | 内容说明 |
| :--- | :--- |
| **[`docs/MANUAL_FLASH_AND_MAINTENANCE.md`](./docs/MANUAL_FLASH_AND_MAINTENANCE.md)** | 从原厂 Android Root、备份 29 个校准分区、两段式全离线刷机，到卸载与无损回退 Android 的完整步骤 |
| **[`docs/USER_GUIDE.md`](./docs/USER_GUIDE.md)** | 首次登录 5 分钟配置清单、12 个界面模块速查、防鼓包策略、Mihomo 双栈分流、eSIM 写卡与 11 条高频排障 FAQ |
| **[`standalone/README.md`](./standalone/README.md)** | 独立维护底座、`device-runtime/` 290 项脱敏清单说明与常用离线脚本速查 |
| **[`THIRD_PARTY_NOTICES.md`](./THIRD_PARTY_NOTICES.md)** | 第三方组件版权归属与开源许可证说明 |

---

## 📦 目录结构

```text
.
├── u30air-webui/                   # :8080 极轻量 Web 控制台后端、离线前端与私有 controller helper
├── standalone/                     # Ubuntu 24.04 + k5.4 独立底座与全离线刷机套件
│   ├── 01_备份新机校准分区_Android状态.cmd / backup_nv_windows.py
│   ├── 02_一键注入满血系统_Ubuntu启动后.cmd / provision_device.py
│   ├── fetch_offline_bundles.py    # Release 离线包下载器 (支持实时进度、--mirror 与 SHA256 强校验)
│   ├── bundle-manifest.json        # 9 个黄金离线包精确字节与 SHA256 清单
│   ├── device-runtime/             # 290 项实机脱敏运行时清单 (204 个校验文件)、改版 VPN 与调优规则
│   └── upstream-installer/         # 跨平台底座安装器与本地离线中文安装教程网页
├── docs/
│   ├── MANUAL_FLASH_AND_MAINTENANCE.md  # 离线刷机、备份、回退与安全守则手册
│   ├── USER_GUIDE.md                    # 首次上手指南、核心场景实操与 FAQ
│   └── screenshots/                     # 控制台脱敏界面预览图
├── .github/                        # 离线 CI 工作流与 Bug / 功能请求 Issue 模板
├── manage.py                       # PC 端远程运维 CLI (status / exec / webui-restart / reboot)
├── deploy.py                       # PC 端 SFTP 热部署工具 (支持 --check 与 --with-runtime)
├── scripts/                        # 离线语法/JS/SHA256 自检 (check.py) 与端口监听 (monitor.py)
├── install.sh / uninstall.sh       # 设备端本地安装与卸载脚本
├── THIRD_PARTY_NOTICES.md          # 第三方开源组件版权与许可证声明
└── LICENSE                         # MIT 开源许可证
```

> **兼容性说明**：为保证老用户无缝升级与 204 个离线校验文件/Ed25519 签名一致，设备内部既有系统路径（`/opt/mu300/`、`/etc/mu300/`）与底包文件名维持原前缀不变，不影响任何功能与对外品牌体验。

---

## 🛠️ 离线自检与验证

无需连接真实设备即可在任意电脑运行 Python 语法、前端模块化 JS、预编译 CSS 以及 204 个运行时文件的字节级 SHA256 校验：

```bash
python scripts/check.py
```

---

## ⚠️ 免责与安全提示

1. 刷机与修改基带/电源配置存在固有风险；**执行任何刷机操作前请务必运行第 0 步完整备份本机 IMEI 与校准分区**，并妥善异地保存。
2. 请始终保留厂商 **`Linux 5.4`** 内核与 `hostapd` / `kmod` 版本锁定，切勿切换至缺乏展锐 SIPA 转发与 SQC 旁路支持的主线内核。

---

## 📜 开源许可证与致谢

- 本项目采用 **[MIT License](./LICENSE)** 开源。
- 衷心感谢 [`dikeckaan/mu300-linux`](https://github.com/dikeckaan/mu300-linux)（MIT License）奠定的 ZTE U30 Air Linux 引导与硬件抽象基础，[`MetaCubeX/mihomo`](https://github.com/MetaCubeX/mihomo)（GPL-3.0）提供的强大代理内核，以及 [`estkme-group/lpac`](https://github.com/estkme-group/lpac) 提供的轻量 eUICC LPA 工具支持。完整声明见 [`THIRD_PARTY_NOTICES.md`](./THIRD_PARTY_NOTICES.md)。
