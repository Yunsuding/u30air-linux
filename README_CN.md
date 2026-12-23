# U30Air Linux · 中兴 U30 Air 的 Go 管理面板与 Wi-Fi Calling

[English](README.md) · **简体中文** · [Go 部署指南](standalone/GO.md) · [移动伴侣 App](mobile-app/README.md) · [面板使用指南](docs/USER_GUIDE.md)

[![Offline CI](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml/badge.svg)](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml)
[![Version](https://img.shields.io/badge/Version-v1.1.0-06B6D4)](./VERSION)
[![Mobile App](https://img.shields.io/badge/Mobile_App-v1.2.9-4F46E5)](./mobile-app/README.md)
[![Project license](https://img.shields.io/badge/License-MIT-emerald.svg)](./LICENSE)
[![Ubuntu 24.04 LTS](https://img.shields.io/badge/Ubuntu-24.04.5_LTS_ARM64-E95420)](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2)
[![Go](https://img.shields.io/badge/Go-1.26.3%2B-00ADD8?logo=go&logoColor=white)](standalone/GO.md)

**U30Air Linux** 为中兴 ZTE U30 Air 5G 随身 Wi-Fi 提供 Ubuntu 24.04 LTS ARM64 系统和配套管理工具。在浏览器打开 **Go 面板**（`:8080` 本地 HTTP 与 `:8443` 原生 HTTPS）或使用 **Flutter 移动伴侣 App**（`v1.2.9+12`）即可管理双卡、eSIM、短信、Wi-Fi 通话、Mihomo 分流和电源。电脑端使用 **`u30ctl`** 完成巡检、安装、升级和验收。

## 核心组件

| 程序 | 用途 |
|---|---|
| [`u30air-panel`](u30air-webui/) | 在设备的 `8080`（本地管理）与 `8443`（原生 HTTPS，支持证书热重载、自签 `tls-fingerprint`、`U30_ALLOWED_HOSTS` 及移动端 Bearer Token 鉴权）端口提供内嵌网页与 API（11 个标签页，非首屏采用 10 个 `web/panels/*.html` 强缓存按需懒加载 + URL Hash 路由，刷新后自动停留在当前页），统一提供 `v1.1.0` 版本查询（`u30air-panel version`、顶栏徽标与「系统」统一版本维护卡），处理网络配置、电源、通知与订阅定时更新。网页资源全部本地交付 |
| [`mu300-ims-go`](optional/mu300-ims-go/) | 由系统直接启动，为所选 SIM 维护 IMS 注册。每个号码的短信和通话共用该号码的会话，面板与 App 通过本机套接字桥接控制，无需另装插件或切换引擎 |
| [`u30ctl`](standalone/u30ctl/) | 运行于 Windows、Linux 或 macOS，核对设备和 SSH 指纹，备份网络策略，部署并验证服务，支持 Android 分区备份、刷机预检及离线 `u30ctl version` 版本查看 |
| [`mobile-app`](mobile-app/) | 面向 Android（直接可装 APK）、iOS（**未签名** IPA，需自签）与 HarmonyOS NEXT（**未签名** HAP，需自签，`-t lib/main_ohos.dart`）的 Flutter 跨端伴侣 App（`v1.2.9+12`），覆盖设备监控、紧凑 VPN 仪表盘、双卡/eSIM、短信、VoWiFi 双向语音、本地录音/双语同传、`u30air://` 深链、`U30CFG2:` 加密配置迁移与可选自托管 HTTPS Ed25519 签名更新中心 |

面板和通信核心是两个独立的 systemd 服务。如果 IMS 程序及服务文件未变，面板更新会跳过通信服务。更新 IMS 本身可能触发重新注册。升级前请先结束通话并关闭临时接听窗口。

## 从哪一步开始

| 设备现状 | 建议操作 |
|---|---|
| 已安装 U30Air Linux | 更新本地仓库并[构建电脑工具](#构建电脑工具)，检查设备后用 `deploy` 更新、`verify` 验收 |
| 已启动兼容的 Ubuntu 底座，尚未安装本项目运行时 | 准备[离线文件](#离线文件与首次安装)，核对设备后用 `provision` 安装、`verify` 验收 |
| 原厂 Android | 先备份个人数据，阅读[刷机与维护手册](docs/MANUAL_FLASH_AND_MAINTENANCE.md)，再用 `u30ctl nv` 备份和预检。刷机会有数据丢失风险 |

> [!IMPORTANT]
> 支持 **中兴 U30 Air**、Ubuntu 24.04 ARM64 和厂商内核 `5.4.254-gb50db5b6224c`。本项目基于 `mu300-linux` 的 [固定版本](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2) 独立维护系统与安装器。该发行页提供系统与 VPN 底包，当前电脑工具从本仓库源码构建。
>
> 蜂窝功能在改卡设备上验证。国行原厂贴片云卡依赖的厂商服务未随 Ubuntu 提供。双卡、eSIM 功能取决于实际卡槽和 eUICC 硬件。F50 的供电与卡槽布局不同，未按本项目方案验证。

## 构建电脑工具

在电脑上安装 Go 1.26.3 或更高版本，保留完整仓库并从根目录执行。仓库已提供设备端 ARM64 程序和构建电脑工具所需的 Go 依赖。

首次获取仓库时执行以下两条命令。已有仓库可直接进入根目录。

```sh
git clone https://github.com/Yunsuding/u30air-linux.git
cd u30air-linux
```

**Windows PowerShell**

```powershell
$env:GOTOOLCHAIN="local"
$env:GOPROXY="off"
$env:GOWORK="off"
$env:CGO_ENABLED="0"
go -C standalone/u30ctl build -mod=vendor -trimpath -buildvcs=false -ldflags="-s -w" -o ../../dist/u30ctl.exe .
if (!(Test-Path .env)) { Copy-Item .env.example .env }
```

**Linux 或 macOS**

```sh
export GOTOOLCHAIN=local GOPROXY=off GOWORK=off CGO_ENABLED=0
go -C standalone/u30ctl build -mod=vendor -trimpath -buildvcs=false -ldflags="-s -w" -o ../../dist/u30ctl .
test -f .env || cp .env.example .env
```

下文 `u30ctl` 在 Windows 上对应 `.\dist\u30ctl.exe`，Linux 和 macOS 上对应 `./dist/u30ctl`。在本机 `.env` 设置 `SSH_HOST`、`SSH_PORT`、`SSH_USER` 和 `SSH_PASSWORD`。妥善保管凭据、指纹和备份。

## 更新现有设备

1. 首次连接先通过可信渠道核对设备 SSH 公钥指纹，替换占位值后运行 `u30ctl -pin SHA256:已核对的指纹 check`。已保存指纹的设备直接执行 `u30ctl check`。指纹冲突时先核实设备身份。
2. 可用 `u30ctl shadow` 在设备回环地址启动临时只读实例，先检查登录、页面与查询结果。
3. 用 `u30ctl deploy` 更新。电脑将替换前的原件保存到 `device-backups/go-deploy/`。验收失败或电脑确认超时，设备会尝试回滚。
4. 用 `u30ctl verify` 核对登录、内嵌资源和只读接口。通过[默认 USB 地址](http://192.168.78.1:8080/)使用系统账号登录。面板采用 HTTP，请在可信管理网络或 SSH 隧道内访问。

设备上的 Go 面板与 IMS 服务无需 Python。系统仍使用 systemd、系统口令工具、`lpac` 和 Mihomo。部分刷机步骤、离线文件下载、开发测试与旧版恢复仍使用 Python。请勿在 Go 设备上混用旧版 Python 部署脚本或 `install.sh`。

## 离线文件与首次安装

- **兼容 Ubuntu 底座**　从[固定发行页](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2)下载 `u30air-patched-vpn-mihomo.tar.gz` 到 `device-backups/offline-bundles/`。先用 `u30ctl offline-check` 在电脑上校验并试组包，完成 SSH 指纹核对和 `check` 后执行 `u30ctl provision`、`u30ctl verify`。
- **原厂 Android**　准备 ADB、Root 权限、平台安装器依赖和[离线文件](standalone/README.md)。用 `u30ctl nv backup` 和 `u30ctl nv verify` 核对本机的 19 个校准分区、9 个启动链分区及 GPT 信息，写入前执行 `nv preflight`。切勿跨设备恢复 NV。
- **Go 运行时回退**　用 `u30ctl snapshot` 保存原件和配套摘要。按[回退说明](standalone/GO.md#日常管理和恢复)先运行 `rollback-check` 核对版本，再用 `rollback` 恢复可信原件。用户配置和通讯记录保持不变。
- **网络配置迁移**　`u30ctl backup` 可导出 VPN、DHCP 和终端策略。备份含敏感数据，请妥善保存。[恢复流程](standalone/GO.md)仅导入白名单配置，不迁移 SSH 或 Tailscale 身份、短信和登录会话。

## 主要功能

- **Wi-Fi Calling 与短信**　在 **eSIM / VoWiFi → 通话** 查看通信卡槽和注册状态，展开「来电策略与运营商配置」选择通信卡槽、运营商与接听方式。号码和写卡页的卡槽选择只用于管理 eSIM。网页音频需要浏览器信任的 HTTPS 或 SSH 转发到本机回环地址。断开音频后仍需单独挂断。可用功能取决于运营商和套餐。
- **eUICC 缓存、外置操作与实时进度弹窗**　芯片概览内置 10 分钟新鲜 TTL 与 24 小时后台刷新（SWR）tmpfs 缓存，「刷新芯片 / 更新芯片缓存」可随时手动重读物理芯片。号码卡片外置 `停用` 按钮并展示 `Wi-Fi Calling` 与 `· 自启` 徽章；在多号码待机激活时，卡片自动切换展示 `在线 · 芯片当前` / `多号在线` / `芯片当前` / `多号待机` 组合状态徽标，避免单卡 `已启用`/`已停用` 造成误判。启用/停用默认不阻塞回执上报，自动刷新列表与通信状态，并弹出可随时关闭的实时滚动日志弹窗（依次展示 APDU 帧数、卡槽复位、缓存刷新与切卡自启 Wi-Fi Calling 上线进程）。
- **VoWiFi 按卡独立配置与多号码待机（默认关闭）**　支持无需切卡即为每张 eSIM 独立保存运营商预设、出站路由（`auto`/`default`/`direct`/`socks5`）、PDN 类型与切卡自启，并与全局来电策略严格隔离。多号码待机需在通话页读取 SIM 2 号码并勾选 2 至 8 个配置（包含当前启用项，保持 SIM 1 上网）；日常保活全在内存中完成，仅鉴权与重连时切卡，建议**只勾选可稳定注册的号码**，避免异常卡反复重试引发高频切卡。
- **忙时录音**　一路人工通话接通后，其他号码默认拒接，也可选择按白名单自动接听并分别录音。忙时录音仅保存在设备内存中，重启后音频丢失。无自动语音告知，请事先告知来电人并取得所需同意。
- **双卡与 eSIM**　支持上网卡切换、按 ICCID 统计流量、通过 `lpac` 管理配置文件，以及 Bark、Telegram 和 Webhook 短信通知。二维码可在本地识别，下载配置仍需联网访问运营商。
- **分流与 Wi-Fi**　支持 Mihomo 多订阅合并、按终端指定 IPv4 和 IPv6 策略、热点设置和终端管理。
- **电源与系统**　支持限充、插电回落、温度监测，以及 CPU、指示灯和 Wi-Fi 空闲策略调整；原独立锁定的「更新」标签页已合并进「系统」页，统一展示面板 `v1.1.0`、Ubuntu 底座系统与内核版本。

### 双卡双待模式与 Wi-Fi Calling 选型

- **核心原理与差异**　Wi-Fi Calling（`mu300-ims-go`）仅借 SIM 2 触点读卡完成 EAP-AKA 鉴权，所有 SWu 加密隧道与 IMS 信令均经 SIM 1 网络承载，**无需 SIM 2 开启蜂窝射频**。而「Ubuntu 双卡双待（实验，默认关闭，`sim2-standby=1`）」仅在冷启动时分时唤醒 SIM 2 蜂窝射频，专用于让 SIM 2 **当前启用的那一张卡**蜂窝待机收短信（副卡网口 `sipa_eth8` 全程保持 `DOWN`，无 IP/路由/蜂窝流量消耗，SIM 1 为唯一上网卡）。

| 你的用卡场景 | 推荐模式 | 说明与边界 |
|---|---|---|
| SIM 2 目标卡均支持且能拉起 Wi-Fi Calling | **普通模式（关闭双待）+ 单号或多号码待机** | 副卡不开射频更省电且不锁切卡；多号码待机为分时切卡鉴权并各自保活独立会话（非硬件 MEP），需逐卡实网核验 |
| 存在拉不起 VoWiFi、需 7×24 免切换收蜂窝短信的卡且不断 SIM 1 上网 | **开启双卡双待（`sim2-standby=1`）** | SIM 1 专职 5G 上网，SIM 2 当前启用卡蜂窝待机收短信；每次开机手动确认后，可为**同一张启用卡**叠加单号 Wi-Fi Calling |
| 平时只用支持 VoWiFi 的卡，偶发给无 VoWiFi 卡接码 | **普通模式（关闭双待）+ 按需闪切接码** | 保持普通模式日常使用，需要接码时发起一次闪切，收码完毕自动切回 SIM 1 |

- **互斥与退出方式**　实体 eUICC 同一时刻只能启用一个配置文件，因此双待模式下**无法**在保持一张卡蜂窝常驻的同时切去给同卡槽其他 eSIM 拉起多号 VoWiFi；进入双待的当次开机期间会自动锁定切卡、超限切副卡、副卡 APN/数据修改、蜂窝外发、eSIM 切换/写卡及多号码待机。需要更换 eSIM 或退回普通模式时，先在移动网络页取消双待预约并执行一次正常重启即可解锁（详见 [双待操作与边界说明](standalone/GO.md#ubuntu-双卡双待实验功能默认关闭)）。

## 📸 界面预览 (Screenshots)

| **全局概览大盘（5G SA 信号 / 实时吞吐 / 0mA 旁路 / 快捷锁频）** | **免读卡器网页 eSIM 扫码写卡与多号管理 (`lpac` + 离线 `jsQR`)** |
| :---: | :---: |
| ![全局概览大盘](./docs/screenshots/overview.png) | ![免读卡器网页 eSIM 写卡](./docs/screenshots/esim-provisioning.jpg) |
| **eSIM 号码管理、`Wi-Fi Calling` 徽章与缓存状态（模拟数据）** | **eSIM 启停实时滚动进度弹窗（可随时关闭 · 模拟数据）** |
| ![eSIM 号码管理与保号（模拟数据）](./docs/screenshots/esim-profiles.jpg) | ![eSIM 启停实时进度弹窗（模拟数据）](./docs/screenshots/esim-progress-modal.jpg) |
| **Wi-Fi 通话状态与拨号控制（模拟数据）** | **VoWiFi 按卡独立运营商、路由与自启配置（模拟数据）** |
| ![Wi-Fi 通话与来电策略（模拟数据）](./docs/screenshots/wifi-calling.jpg) | ![VoWiFi 按卡独立配置（模拟数据）](./docs/screenshots/wifi-calling-policies.jpg) |
| **5 步蜂窝自检、双卡双待、在线热切与 5G 锁频** | **双槽短信验证码自动提取、Bark / Telegram 推送与 USSD / 保号** |
| ![双卡热切与 5G 锁频](./docs/screenshots/dual-sim-network.png) | ![短信验证码推送与 USSD](./docs/screenshots/sms-push.png) |
| **单/多订阅自适应 Mihomo 融合、`XUDP` 协议徽章与出口探测** | **Mihomo 内核与 Geo 规则库网页更新** |
| ![多订阅自适应代理分流](./docs/screenshots/vpn-routing.png) | ![Mihomo 与 Geo 在线热升级](./docs/screenshots/vpn-updater.png) |
| **在线终端管理、按设备 IPv4/IPv6 双栈分流与 `FM11NT08` NFC** | **SQC 旁路、`BQ2560x HIZ` 免拔线放电与 8 温区矩阵** |
| ![在线终端与 NFC 一碰连](./docs/screenshots/wifi-clients.png) | ![硬件旁路限充与 8 区温控](./docs/screenshots/power-thermal.png) |

截图使用脱敏演示数据。

## 维护与验证

[界面与常见问题](docs/USER_GUIDE.md) · [移动伴侣 App](mobile-app/README.md) · [离线依赖](standalone/offline-deps/README.md) · [设备文件校验值](standalone/go-runtime/checksums.json) · [IMS 源码与构建说明](optional/mu300-ims-go/README.md)

在 Linux 上使用 Go 1.27.5 执行 `sh standalone/check_go.sh`。脚本使用仓内依赖测试面板、电脑工具和 IMS，重建并逐字节比对两个 ARM64 发行程序。运行 `python scripts/check.py` 执行其他离线检查，包括前端语法与运行时文件完整性校验。移动端可在 `mobile-app/` 执行 `flutter analyze && flutter test -j 4`，并在仓库根目录执行 `python -m unittest discover -s mobile-app/tool -p "test_*.py"`。

## 移动伴侣 App（`mobile-app/`）

仓库内置轻量 Flutter 跨端伴侣客户端（当前 **`v1.2.9+12`**，更新清单已启用 Ed25519 签名与端侧 fail-closed 验签），**GitHub Release 仅 Android 提供可直接安装的分 ABI APK；iOS（`*-ios-unsigned.ipa`）与 HarmonyOS NEXT（`*-ohos-unsigned.hap`）均为未签名包，需使用自己的个人或企业证书自行签名安装**。

- **免手机端 Tailscale 直连**　支持自有域名 HTTPS（配合设备侧 `U30_ALLOWED_HOSTS`）、局域网 `:8443` 原生 HTTPS 证书 SHA-256 指纹固定（SSH 执行 `/opt/mu300/bin/u30air-panel tls-fingerprint` 获取），以及反向代理自定义请求头。
- **核心功能**　多设备管理与 SWR 本地快照、三态主题（跟随系统/浅色/深色）、概览/VPN 节点切换与重启、双卡/eUICC 扫码管理、短信本地筛选/一键已读/推送测试、VoWiFi 双向语音（`inactive` 瞬时失焦保持、通话期间屏幕常亮、Android/iOS 音频中断自动断连与清理）、本地 WAV 录音播放/重转写/分享、实时双语同传与 PTT 发声、`u30air://` 深链、`U30CFG1` 加密跨机配置迁移，以及构建期通过 `--dart-define=U30_UPDATE_MANIFEST_URL=...` 启用的可选自托管 HTTPS 更新中心与 SideStore 源。
- **构建与发布脚本**　详见 [mobile-app/README.md](mobile-app/README.md)、`mobile-app/tool/patch_platforms.py`、`mobile-app/tool/build_ios_unsigned_ipa.sh`、`mobile-app/tool/release_all.py` 与 `mobile-app/tool/publish_app_release.py`（所有域名/主机/路径均通过命令行参数、环境变量或本地 `.env` 注入，仓库零硬编码）。

## 许可与致谢

见[项目许可](LICENSE)与[第三方声明](THIRD_PARTY_NOTICES.md)。随包提供的 [IMS 服务](optional/mu300-ims-go/LICENSE)使用 GPL-3.0。本项目基于 [mu300-linux](https://github.com/dikeckaan/mu300-linux)，集成 [Mihomo](https://github.com/MetaCubeX/mihomo) 和 [lpac](https://github.com/estkme-group/lpac)。
