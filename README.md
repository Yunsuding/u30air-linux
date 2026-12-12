# U30Air Linux — Standalone Ubuntu 24.04 LTS Distribution, Offline Flasher & Lightweight Web Console for ZTE U30 Air

**Go release**  Use [the Go deployment guide](standalone/GO.md) for the embedded WebUI, Wi-Fi Calling service, offline SSH client, backup and installation commands. The Python installer below is for legacy devices.

**English** | **[简体中文文档（中文用户推荐）](./README_CN.md)**

[![Offline CI](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml/badge.svg)](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-emerald.svg)](./LICENSE)
[![Ubuntu 24.04 LTS](https://img.shields.io/badge/Ubuntu-24.04.5_LTS_ARM64-E95420)](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2)
[![WebUI RAM](https://img.shields.io/badge/WebUI_RAM-~15_MB-06b6d4)](#why-u30air-linux)

Turn the budget **ZTE U30 Air 5G Pocket Router (Unisoc T760 / UMS9620)** into an unattended **24/7 Ubuntu 24.04 ARM64 micro-server** featuring true **0mA hardware battery bypass + plug-in auto-drain**, adaptive **Mihomo dual-stack split routing**, **SMS/OTP forwarding**, optional **reader-free web eSIM QR provisioning**, and an ultra-lightweight `:8080` Web Console (`~15 MB` RAM).

**U30Air Linux** maintains its own Ubuntu 24.04 LTS distribution and installer based on `mu300-linux` release `v2026.10.27.2` and the vendor 5.4 kernel. Once the tools and release files are available locally, you can install offline. The installer uses local images and does not update itself from upstream.

> [!IMPORTANT]
> - **SIM Hardware & Modding Caveat (Important for China Domestic Units)**: China-market ZTE U30 Air units ship with two factory-soldered ZTE cloud SIM chips and no external Nano-SIM tray (whereas international units include an external Nano-SIM slot). **This distribution is verified on SIM-modded units where stock ZTE cloud chips were replaced** (e.g., **SIM 1 replaced with a self-owned IoT/data card or Nano-SIM slot** + **SIM 2 modded with an eUICC white-card chip or Nano-SIM slot for `9eSIM` / `ESTK` / `5ber`**; single-slot modded units also work cleanly for all single-SIM features). Pure Ubuntu does not include ZTE's proprietary cloud-SIM activation service, and **unmodded China-domestic units keeping stock ZTE cloud chips have NOT been tested for cellular dialing**.
> - **Device scope & F50 caveat**: Deeply verified on **ZTE U30 Air**. While ZTE F50 shares the same `ums9620_2h10_feimao` board and Unisoc T760 SoC in upstream `mu300-linux`, F50 lacks a battery and uses a different SIM layout—Stage-2 battery bypass (`EN_HIZ`), Slot-2 hot-switch, and NFC scripts in this distribution are **not verified on F50**.

---

## Why `U30Air Linux`?

| Area | Stock Android | Earlier `mu300-linux` (Ubuntu + Cockpit) | **`U30Air Linux` (Standalone Distribution)** |
| :--- | :--- | :--- | :--- |
| **Console Memory** | Closed vendor UI | Cockpit `9090` (`110 MB+` RAM) | **Pure Python stdlib `:8080` console (`~15 MB` RAM)** |
| **Offline Longevity** | Vendor firmware | Release-specific installer | **Locally maintained installer, images and verification files hosted by this project** |
| **24/7 Plug-In Safety** | Trickle charges near 100% | Basic limit only | **SQC 0mA bypass + `BQ2560x EN_HIZ` plug-in auto-drain to target SoC** |
| **Proxy & Dual-Stack** | None | Manual YAML, IPv4-only tweaks | **Web multi-sub merger + IPv4/IPv6 client binding + A76 affinity + Web updater** |
| **Dual-SIM & eSIM** | No profile writing | Single-SIM basic AT | **Optional Slot-2 contact probe, 45s auto-rollback switch, offline web `lpac` QR writer** |
| **Zero-Network UI** | Basic portal | Heavy assets | **Offline precompiled `app.css` (`6.5 KB` gzip) + local `jsQR` (loads instantly offline)** |

---

## 📸 Screenshots

| **Overview Dashboard (5G SA, Live Throughput & 0mA Bypass)** | **Reader-Free Web eSIM QR Provisioning (`lpac` + Offline `jsQR`)** |
| :---: | :---: |
| ![Overview Dashboard](./docs/screenshots/overview.png) | ![Reader-Free Web eSIM Provisioning](./docs/screenshots/esim-provisioning.png) |
| **5-Step Cellular Check, Dual-SIM Hot-Switch & 5G Band Lock** | **SMS OTP Extraction, Bark / Telegram Push, USSD & Call Keep-Alive** |
| ![Dual-SIM Hot-Switch & Band Lock](./docs/screenshots/dual-sim-network.png) | ![SMS OTP Push & USSD](./docs/screenshots/sms-push.png) |
| **Adaptive Multi-Subscription Mihomo Routing & `XUDP` Badges** | **Streaming `<1 MB` Web Updater for Mihomo Kernel & Geo Databases** |
| ![VPN Multi-Subscription Routing](./docs/screenshots/vpn-routing.png) | ![Mihomo & Geo Online Updater](./docs/screenshots/vpn-updater.png) |
| **Wi-Fi Clients, Dual-Stack Policy Binding & `FM11NT08` NFC** | **SQC 0mA Bypass, `BQ2560x HIZ` Auto-Drain & 8-Zone Thermals** |
| ![Wi-Fi Clients & NFC Tap-to-Connect](./docs/screenshots/wifi-clients.png) | ![Power Bypass & 8-Zone Thermal Matrix](./docs/screenshots/power-thermal.png) |

> All 8 high-DPI screenshots are rendered directly from the latest `U30Air Linux` frontend using sanitized demo telemetry.

---

## 🧭 Where Should I Start?

| Your Current Device State | Recommended Path | Est. Time |
| :--- | :--- | :---: |
| **Stock Android (not rooted yet)** | Back up Android data, obtain Magisk root and authorize ADB before following **Track A** | 15–25 min |
| **Stock Rooted Android (Magisk)** | Follow **[Track A](#track-a-flash-a-stock-rooted-android-u30-air)** (Step 0 NV backup → Step 1 clean base → Step 2 provision) | ~10 min |
| **Already running `mu300-linux` (Ubuntu 24.04 + k5.4)** | Run `provision_device.py --mode clean` once if you do not have our patched VPN/Mihomo bundle yet; otherwise use **[Track B](#track-b-already-running-ubuntu-2404-base)** | ~1 min |
| **Updating an existing `U30Air Linux` setup** | `git pull && python deploy.py --with-runtime` (preserves Wi-Fi, subscriptions & policies) | ~15 sec |

---

## ✨ Highlights

1. **24/7 Anti-Swelling Power & Unattended Server Controls**:
   - Programs Unisoc 5.4 charger IC `REG01`, `REG00 (EN_HIZ)`, and `REG05` watchdog for true **0mA battery bypass** when plugged in continuously, plus **plug-in auto-drain (`EN_HIZ`)** that bleeds over-charged batteries (e.g., `100% → 60%`) down to the target storage SoC without unplugging USB power.
   - **Unattended controls**: **Auto-Boot on Charger (`POWER_ON_CHARGER`)**, **Dark Night LED Mode**, **Active CPU Eco Mode** (`cpu7` offline + `1.5 GHz` cap), **4G-Only Power Save**, per-supply `WIFI_IDLE` sleep while keeping 5G online, and an 8 MB `journald` cap protecting the 3.9 GB eMMC.
2. **Adaptive Single / Multi-Subscription Mihomo Proxy & Dual-Stack Client Routing**:
   - Configure one or multiple Clash/Mihomo subscriptions directly in **`VPN` → `订阅管理`** with zero manual YAML editing, live exit-IP probing, 24h diff-based auto-refresh, and protocol capability (`UDP`/`XUDP`) badges across 39 protocols.
   - Bind individual Wi-Fi/LAN clients to specific policy groups or `DIRECT` with automatic IPv4 (`/32`) + SLAAC global IPv6 (`/128`) rule injection, private Unix socket control (`/run/mu300-vpn/mihomo-control.sock`), **one-click WebUI Mihomo kernel & GeoIP/GeoSite updater** (`<1 MB` streaming download, SHA256 verify & `mihomo -t` preflight), Sniffer `502` protection, `SO_MARK=0x2d0` direct subscription recovery, and automatic Tailscale bypass coexistence.
3. **Ultra-Lightweight `:8080` Web Console (`~15 MB` RAM) + 3-Stage 8-Core Pipeline**:
   - Pure Python 3 stdlib backend + offline-precompiled `app.css` (`6.5 KB` gzip) & modular `app.js` across 12 tabs (`概览`, `移动网络`, `eSIM 写卡`, `短信`, `AT 终端`, `流量统计`, `Wi-Fi`, `VPN`, `电源和 CPU`, `系统`, `更新`, `备份`).
   - Spreads packet `NET_RX` softirqs across **CPU 1–3 (`RPS=0x0e` + `RFS`)** while **CPU 0** handles `multi-sipa-0` baseband IRQs and **CPU 4–7 (Cortex-A76)** run Mihomo with `geodata-loader: memconservative` (~25% lower proxy RAM) and `vm.swappiness=20`.
   - Includes 5-step cellular diagnostics, one-click `n41` / `n78` / `n28` band locking, 8-zone thermal matrix, Wi-Fi regulatory country switching (`CN`/`US`/`SG` unlocking 5 GHz `149–165` at 80 MHz), Wi-Fi repeater mode, and `FM11NT08` NFC tag sync.
4. **Dual-SIM Hot-Switch, SMS/OTP Push & Reader-Free Web eSIM Provisioning**:
   - **Full Messaging & Keep-Alive Center**: Dual-slot-aware SMS inbox with 4–8 digit OTP extraction, multi-channel push (**Bark / Telegram Bot / Webhook**), incoming call (`+CLIP`) auto-hangup alerts, interactive USSD (`*101#`), DTMF signaling dialer, and per-ICCID traffic quota alerts.
   - **Dual-SIM & Physical eUICC Ready (for Slot-2 Nano-SIM / eUICC chip mods)**: Dedicated Slot-2 AT brokers (`mu300-atd4`/`atd5`), **non-intrusive 8-pin contact & `EF_DIR`/`ISD-R` probe** without dropping SIM 1, live `AT+SPSWDATA` hot-switch with 45s watchdog auto-rollback, `30–300s` timed OTP flash-switch, and built-in `lpac v2.3.0` + `mu300-euicc` PTY-AT APDU bridge with 100% offline browser QR decoding (`BarcodeDetector` + local `jsQR`) for **`9eSIM` / `ESTK` / `5ber` / Infineon U1–U6** cards.
5. **Safe Multi-Unit Offline Flashing (`standalone/`)**:
   - **`backup_nv_windows.py`**: Cross-platform ADB backup & SHA256 verifier for 28 required partitions, including calibration and bootchain data. The tool also saves GPT information.
   - **`fetch_offline_bundles.py`**: Tokenless HTTPS downloader with live progress output, strict SHA256 verification, `--essential-only` (`~231 MB`), and optional user-supplied `--mirror` release proxy support.

---

## 🚀 Quick Start

### Track A: Flash a Stock Rooted Android U30 Air

Read the [flashing and maintenance guide](./docs/MANUAL_FLASH_AND_MAINTENANCE.md) before proceeding. Install Android platform-tools and put `adb` on your `PATH`. The offline Python command below targets **64-bit Windows with CPython 3.12**. For other systems, replace both platform paths as shown in the [offline dependencies guide](./standalone/offline-deps/README.md). On macOS and Linux, also install the `lz4` command.

```bash
git clone https://github.com/Yunsuding/u30air-linux.git
cd u30air-linux
python -m pip install --no-index --require-hashes --find-links standalone/offline-deps/python/win_amd64-cp312 -r standalone/offline-deps/python/win_amd64-cp312/requirements.lock
```

Download the release files while connected. If the files are already cached, run only the second command to verify them offline.

```bash
python standalone/fetch_offline_bundles.py --essential-only
python standalone/fetch_offline_bundles.py --essential-only --verify-only
```

**Step 0. Back up the device.** With the device running rooted Android, run `python standalone/backup_nv_windows.py` on the computer. The default success line begins with `[SUCCESS] 已校验 28 个分区并保存 GPT`. Stop if any required partition or GPT data is missing. Keep an encrypted copy of the entire backup and never transfer calibration data between devices.

**Step 1. Install Ubuntu.** Fully extract `device-backups/offline-bundles/mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` to a fresh directory. Use the ZIP as a local source of files only. Do not run the older launchers inside it. From the repository root, choose the command for your platform and substitute the extracted directory containing `mu300/manifest` and `payload/`. For a preflight check, append `-Check` on Windows or `--check` on macOS/Linux.

Windows PowerShell

```powershell
powershell -NoProfile -File .\standalone\upstream-installer\install.ps1 -Package D:\u30air_flash
```

macOS / Linux

```bash
sh standalone/upstream-installer/install.sh --package "$HOME/u30air_flash"
```

Confirm Ubuntu 24.04 and kernel 5.4. On a new device, choose `no` for the local VPN module and `yes` to restrict Linux USB ADB to this computer's key. Check the target storage before entering `INSTALL`. Stop if prompted to shrink `userdata` or erase an SD card, as either operation destroys data.

For scripted answers, copy `standalone/u30air-ubuntu2404-k54.answers.example` and supply it via `-AnswersFile` or `--answers`. Keep `MU300_ANS_ADB=yes`. Both the login password and write confirmation use `@stdin` for manual input.

**Step 2. Install the WebUI and runtime.** Once Ubuntu starts, run the check on your computer. If it succeeds, start the wizard. Choose `1` for a clean install or `2` to import VPN and client settings from a trusted archive.

```bash
python standalone/provision_device.py --host 192.168.78.1 --check
python standalone/provision_device.py --wizard
```

Then open **`http://192.168.78.1:8080/`**, sign in with your Ubuntu credentials, and follow the 5-minute setup checklist in **[`docs/USER_GUIDE.md`](./docs/USER_GUIDE.md)**.

---

### Track B: Already Running Ubuntu 24.04 Base

- **On-device install**:
  ```bash
  git clone https://github.com/Yunsuding/u30air-linux.git /tmp/u30air-linux
  cd /tmp/u30air-linux && sudo bash install.sh --all -y
  ```
- **Remote SFTP deploy from PC**:
  ```bash
  cp .env.example .env      # Set SSH_PASSWORD (defaults to SSH_HOST=192.168.78.1)
  python deploy.py --with-runtime
  ```
  > If you are migrating from an earlier `mu300-linux` install without our patched VPN/Mihomo offline bundle, run `python standalone/provision_device.py --host 192.168.78.1 --mode clean` once first. Note: internal system paths (`/opt/mu300/`, `/etc/mu300/`) and base archive filenames retain their original prefix for lossless compatibility and signature verification.

---

## 📚 Documentation

| Document | Scope |
| :--- | :--- |
| **[`README_CN.md`](./README_CN.md)** | Full Chinese project overview & quick start |
| **[`docs/MANUAL_FLASH_AND_MAINTENANCE.md`](./docs/MANUAL_FLASH_AND_MAINTENANCE.md)** | Step-by-step offline flashing, NV backup, Android rollback & maintenance safety rules (Chinese) |
| **[`docs/USER_GUIDE.md`](./docs/USER_GUIDE.md)** | First-5-minute setup checklist, 12-tab WebUI reference, dual-stack Mihomo / eSIM / power guides & FAQ (Chinese) |
| **[`standalone/README.md`](./standalone/README.md)** | Runtime layout and offline installation commands (Chinese) |
| **[`THIRD_PARTY_NOTICES.md`](./THIRD_PARTY_NOTICES.md)** | Third-party attributions & licenses |

---

## 🛠️ Offline Verification

Run syntax checks, modular/inline JavaScript checks, precompiled CSS checks, and byte-exact SHA256 verification of the runtime manifest files without connecting a device.

```bash
python scripts/check.py
```

---

## 📜 License & Acknowledgments

- Released under the **[MIT License](./LICENSE)**.
- Built on top of [`dikeckaan/mu300-linux`](https://github.com/dikeckaan/mu300-linux) (MIT License), powered by [`MetaCubeX/mihomo`](https://github.com/MetaCubeX/mihomo) (GPL-3.0) and [`estkme-group/lpac`](https://github.com/estkme-group/lpac) for eUICC management. See **[`THIRD_PARTY_NOTICES.md`](./THIRD_PARTY_NOTICES.md)** for full details.

## Wi-Fi Calling

The release bundles a GPL-3.0 Linux ARM64 service for SMS, IMS calls,
recording and browser audio. It runs separately from the Web UI and reads
existing settings. See the [service guide and source](optional/mu300-ims-go/README.md)
for microphone access, recording retention, upgrade checks and offline builds.
