# U30Air Linux for ZTE U30 Air

**English** · [简体中文](README_CN.md) · [Go deployment guide (中文)](standalone/GO.md) · [Mobile App](mobile-app/README.md) · [Wi-Fi Calling](optional/mu300-ims-go/README.md)

[![Offline CI](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml/badge.svg)](https://github.com/Yunsuding/u30air-linux/actions/workflows/ci.yml)
[![Version](https://img.shields.io/badge/Version-v1.1.0-06B6D4)](./VERSION)
[![Mobile App](https://img.shields.io/badge/Mobile_App-v1.2.9-4F46E5)](./mobile-app/README.md)
[![Project license](https://img.shields.io/badge/License-MIT-emerald.svg)](./LICENSE)
[![Ubuntu 24.04 LTS](https://img.shields.io/badge/Ubuntu-24.04.5_LTS_ARM64-E95420)](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2)
[![Go](https://img.shields.io/badge/Go-1.26.3%2B-00ADD8?logo=go&logoColor=white)](standalone/GO.md)

**U30Air Linux** brings Ubuntu 24.04 LTS ARM64 to the ZTE U30 Air 5G hotspot. Use the **Go web console** (`:8080` local HTTP and `:8443` native HTTPS) or the **Flutter mobile companion app** (`v1.2.9+12`) to manage cellular data, dual SIMs, eSIM profiles, Wi-Fi Calling, SMS, Mihomo routing and charging. The **`u30ctl`** command-line tool installs and updates the services from Windows, Linux or macOS.

## How the Go release works

| Component | What it does |
|---|---|
| [`u30air-panel`](u30air-webui/) | Serves the embedded web interface (11 tabs, 10 lazy-loaded immutable-cached `web/panels/*.html` partials + URL Hash routing to preserve the active tab across reloads) and API (`:8080` local + `:8443` native HTTPS with hot-reloaded cert / self-signed `tls-fingerprint`, `U30_ALLOWED_HOSTS` and Bearer Token auth) with unified `v1.1.0` versioning (`u30air-panel version`, header pill, and unified System/Version card), manages network and power settings, handles notifications and runs subscription updates. Browser assets load locally. |
| [`mu300-ims-go`](optional/mu300-ims-go/) | Manages SMS and calls on the selected SIM, with optional independent IMS clients for multiple profiles. The console and mobile app use a local socket bridge, with no engine selector or separate plugin to install. |
| [`u30ctl`](standalone/u30ctl/) | Checks the device and SSH host key, backs up network settings, deploys the runtime, verifies the console, handles Android partition backup and installation checks, and provides offline `u30ctl version` reporting. |
| [`mobile-app`](mobile-app/) | Cross-platform Flutter companion client (`v1.2.9+12`) for Android (direct-install APKs), iOS (**unsigned IPA**, self-signing required) and HarmonyOS NEXT (**unsigned HAP**, self-signing required, `-t lib/main_ohos.dart`) covering monitoring, compact VPN dashboard, dual-SIM/eSIM, SMS, VoWiFi voice, local recording/bilingual translation, `u30air://` deep links, `U30CFG2:` encrypted config migration and optional self-hosted HTTPS Ed25519-signed updates. |

The console and IMS daemon run as separate systemd services. A console update skips the IMS daemon when its executable and unit are unchanged. Updating IMS itself may require re-registration. End any call and close temporary answer windows before deploying.

## Choose your starting point

| Current device | Next step |
|---|---|
| U30Air Linux is already installed | [Build the CLI](#build-the-cli) from your updated checkout. Check the target, optionally preview the console, then use `deploy` and `verify`. |
| Compatible Ubuntu base without this runtime | Prepare the [offline bundle](#offline-files-and-first-install), check the device, then use `provision` and `verify`. |
| Stock Android | Back up personal data first. Read the [flashing guide (中文)](docs/MANUAL_FLASH_AND_MAINTENANCE.md) before using `u30ctl nv`. Installing Ubuntu can erase data. |

> [!IMPORTANT]
> The supported target is **ZTE U30 Air** with Ubuntu 24.04 ARM64 and vendor kernel `5.4.254-gb50db5b6224c`. This project maintains a local installer and a fixed [system baseline](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2) derived from `mu300-linux`. The baseline release contains system and VPN assets. Build the current CLI from this repository.
>
> Cellular testing used SIM-modified hardware. Stock China-market cloud SIMs rely on vendor services absent from Ubuntu. Check the actual SIM slots and eUICC hardware before using dual-SIM or eSIM features. The F50 has a different battery and SIM layout and is outside the tested scope.

## Build the CLI

Use Go 1.26.3 or newer on the computer. Run the commands from the root of a complete checkout. The device binaries are included. The PC build uses vendored dependencies.

For a new checkout, run the following commands. If you already have a checkout, use its root directory.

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

**Linux or macOS**

```sh
export GOTOOLCHAIN=local GOPROXY=off GOWORK=off CGO_ENABLED=0
go -C standalone/u30ctl build -mod=vendor -trimpath -buildvcs=false -ldflags="-s -w" -o ../../dist/u30ctl .
test -f .env || cp .env.example .env
```

Use `.\dist\u30ctl.exe` on Windows or `./dist/u30ctl` on Linux and macOS wherever the examples say `u30ctl`. Keep the repository available for deployment. Set `SSH_HOST`, `SSH_PORT`, `SSH_USER` and `SSH_PASSWORD` in your local `.env`. Keep credentials, SSH pins and backups private.

## Update an existing installation

1. Verify the device’s SSH host key fingerprint through a trusted channel. For a new host, replace the placeholder in `u30ctl -pin SHA256:VERIFIED_FINGERPRINT check`. For a known host, run `u30ctl check`. Resolve any key mismatch before continuing.
2. Optionally run `u30ctl shadow` to test a temporary read-only instance on the device’s loopback interface.
3. Run `u30ctl deploy`. The tool saves the previous files under `device-backups/go-deploy/` on the computer. If verification fails or the computer stops acknowledging the installation, the device attempts to roll back.
4. Run `u30ctl verify` to check login, embedded assets and read-only queries. Sign in with the system account at the [default USB address](http://192.168.78.1:8080/). Use a trusted management network or an SSH tunnel for HTTP access.

The Go console and IMS service run without Python. The platform still uses systemd, system password utilities, `lpac` and Mihomo. Python remains in some installer, download, test and legacy recovery workflows. Avoid running legacy Python deploy scripts or `install.sh` over a Go installation.

## Offline files and first install

- **Compatible Ubuntu base** — Put `u30air-patched-vpn-mihomo.tar.gz` from the [fixed release](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2) in `device-backups/offline-bundles/`. Run `u30ctl offline-check` on the computer to validate and assemble the package. After SSH verification and `check`, run `u30ctl provision` and `u30ctl verify`.
- **Android** — Prepare ADB, root access, the platform installer dependencies and the [offline files](standalone/README.md). Use `u30ctl nv backup` and `u30ctl nv verify` for the target’s 19 calibration and 9 boot partitions and GPT data. Run `nv preflight` before any write. Never use another device’s partition backup.
- **Go runtime recovery** — Run `u30ctl snapshot` to save the current runtime and its checksum. Follow the [recovery guide](standalone/GO.md#日常管理和恢复) to inspect a trusted archive with `rollback-check` before using `rollback`. This preserves personal settings and messages.
- **Network migration** — `u30ctl backup` exports VPN, DHCP and client policy files. Store them privately. The [restore workflow](standalone/GO.md) accepts only selected settings and excludes SSH and Tailscale identities, messages and login sessions.

## What you can manage

- **Wi-Fi Calling and SMS** — Open **eSIM / VoWiFi → 通话** (Calls) to check the SIM in use and IMS registration. Expand **来电策略与运营商配置** to set the calling SIM, carrier and incoming call policy. The SIM selector on the Numbers and Provisioning tabs only controls eSIM management. Browser audio needs trusted HTTPS or a loopback connection over SSH. Disconnecting audio leaves the call active until you hang up. Carrier support varies.
- **eUICC caching & live closable progress modal** — The profile overview uses a 10-minute fresh TTL, 24-hour background stale-while-revalidate refresh and tmpfs cache, with a manual chip/cache refresh action. Profile cards expose an outer Disable (`停用`) button alongside `Wi-Fi Calling` and auto-start (`· 自启`) badges; during active multi-line standby, cards display clear combined status badges (`在线 · 芯片当前` / `多号在线` / `芯片当前` / `多号待机`) instead of ambiguous chip-only enabled/disabled pills. Enable/disable skips blocking receipt reporting by default, refreshes profile and IMS status automatically, and opens a live scrollable progress modal (tracking APDU frames, slot reset, cache refresh and auto-started Wi-Fi Calling registration; closing the modal never aborts the backend task).
- **Per-card VoWiFi policy & multi-line standby** — Carrier presets, outbound ePDG routes (`auto` / `default` / `direct` / `socks5`), PDN types (`auto` / `ipv4` / `ipv6` / `ipv4v6`) and switch auto-start are configured per card without switching the active eSIM or touching global call policies. For multi-line standby, select 2–8 installed profiles on SIM 2 while SIM 1 provides data; a shared reader switches profiles only for authentication/reconnection (idle keepalive stays in RAM), so include only profiles that register reliably to avoid fruitless retry switches. See [setup and limitations](optional/mu300-ims-go/README.md#multi-line-standby).
- **Install a second profile without enabling it.** Keep data on SIM 1 and select SIM 2 under **写卡**. Lebara UK install-only mode requires the chip EID and an explicit proxy. Select a simple TLS-enabled HTTP proxy in the active VPN configuration or a saved VoWiFi SOCKS5 proxy that supports TCP CONNECT. The UK label is a name hint only. The proxy applies to this download and its installation receipt. This mode skips IMEI attachment, radio reset and automatic profile activation. If the result is uncertain, inspect profiles and receipts before doing anything else.
- **Lebara UK calling preset.** The engine derives the gateway from the selected SIM. The status page labels gateway hints separately from the active SIM identity read by diagnostics. Check [carrier activation requirements](https://www.lebara.co.uk/en/help/esim.html) before use.
- **eSIM transport security.** The Go panel handles downloads and notification receipts through lpac's stdio HTTP driver. It only sends HTTPS requests to ES9+ endpoints. It rejects redirects and never falls back to the native curl driver or retries an uncertain request. The HTTPS proxy uses system roots. SM-DP+ requires a matching host name and a valid, directly signed TLS certificate with an explicit DP TLS policy under one of the two bundled [consumer production roots](https://euicc-manual.osmocom.org/docs/pki/ci/). Test roots, intermediate CAs and online revocation checks are unsupported. Avoid collecting full process arguments because native lpac still accepts matching codes as arguments.
- **Registration diagnostics.** Final IKE_AUTH notification 9003 means authorization was rejected under [3GPP TS 24.302](https://www.etsi.org/deliver/etsi_ts/124300_124399/124302/18.06.00_60/ts_124302v180600p.pdf#page=108). Check activation and Wi-Fi Calling eligibility with the carrier before trying multi-line standby.
- **Dual SIM and eSIM** — Switch the data SIM, track quotas by ICCID, manage profiles with `lpac` and decode QR codes locally. Profile downloads require network access to the provider. SMS notifications support Bark, Telegram and webhooks.
- **Routing and Wi-Fi** — Combine Mihomo subscriptions, assign per-client IPv4 and IPv6 policies, manage hotspots and inspect connected devices.
- **Power and system** — Set charging thresholds and plug-in discharge policies, inspect thermal sensors and adjust CPU, LED and Wi-Fi idle settings. The System tab now unifies the U30Air Linux `v1.1.0` panel version, Ubuntu base image version, and kernel details in one maintenance card (retiring the legacy locked Update tab).

### Choosing between Dual-Standby and Wi-Fi Calling

- **How they differ** — Wi-Fi Calling (`mu300-ims-go`) only reads SIM 2 over the local AT/APDU channel for EAP-AKA authentication and carries all SWu and IMS traffic over SIM 1 data; it does **not** require SIM 2 cellular RF. Experimental **Dual-Standby (`sim2-standby=1`, off by default)** keeps SIM 1 as the sole data SIM (`sipa_eth0`) while bringing up SIM 2 cellular RF on cold boot strictly to receive cellular SMS on the currently enabled SIM 2 profile (`sipa_eth8` stays `DOWN` with zero IP, route or cellular data usage).

| Your SIM 2 scenario | Recommended mode | Notes & limits |
|---|---|---|
| All SIM 2 profiles support Wi-Fi Calling | **Normal mode (Dual-Standby off) + single- or multi-line VoWiFi** | Keeps SIM 2 cellular RF off to save power without lockouts; multi-line standby time-shares profile authentication across separate IMS sessions (not hardware MEP) and requires per-carrier verification |
| A SIM 2 profile cannot use VoWiFi and needs continuous cellular SMS while keeping SIM 1 online | **Enable Dual-Standby (`sim2-standby=1`)** | SIM 1 provides 5G data while the single active SIM 2 profile stays registered on cellular for SMS; after per-boot confirmation, you may also run single-line VoWiFi on that **same enabled profile** |
| Mostly VoWiFi profiles, with occasional OTP needs on a cellular-only profile | **Normal mode (Dual-Standby off) + on-demand flash-switch** | Stay in normal mode for VoWiFi and trigger a flash-switch only when cellular OTP reception is needed |

- **Mutual exclusivity and how to exit** — Because a physical eUICC can enable only one profile at a time, Dual-Standby cannot keep one cellular-only profile camped on SIM 2 while switching to other profiles for multi-line VoWiFi. For the current boot, Dual-Standby locks SIM switching, quota auto-switch, SIM 2 APN/data edits, cellular outbound sends, eSIM profile changes/downloads and multi-line standby. To switch eSIM profiles or return to normal mode, disable Dual-Standby in the Network tab and perform a normal reboot (see [Dual-Standby rules (中文)](standalone/GO.md#ubuntu-双卡双待实验功能默认关闭)).

## 📸 Screenshots

| **Overview Dashboard (5G SA, Live Throughput & 0mA Bypass)** | **Reader-Free Web eSIM QR Provisioning (`lpac` + Offline `jsQR`)** |
| :---: | :---: |
| ![Overview Dashboard](./docs/screenshots/overview.png) | ![Reader-Free Web eSIM Provisioning](./docs/screenshots/esim-provisioning.jpg) |
| **eSIM Profiles, `Wi-Fi Calling` Badges & Cache Status (Demo Data)** | **Live Closable eSIM Switch & Wi-Fi Calling Progress Modal (Demo Data)** |
| ![eSIM Profiles and Renewal Reminders (Demo Data)](./docs/screenshots/esim-profiles.jpg) | ![Live eSIM Enable Progress Modal (Demo Data)](./docs/screenshots/esim-progress-modal.jpg) |
| **Wi-Fi Calling Status & Controls (Demo Data)** | **Per-Card VoWiFi Carrier Preset, Route & Auto-Start Editor (Demo Data)** |
| ![Wi-Fi Calling and Incoming Call Policy (Demo Data)](./docs/screenshots/wifi-calling.jpg) | ![Per-Card VoWiFi Carrier and Route Policy (Demo Data)](./docs/screenshots/wifi-calling-policies.jpg) |
| **5-Step Cellular Check, Dual-Standby & Dual-SIM Hot-Switch** | **SMS OTP Extraction, Bark / Telegram Push, USSD & Call Keep-Alive** |
| ![Dual-SIM Hot-Switch & Band Lock](./docs/screenshots/dual-sim-network.png) | ![SMS OTP Push & USSD](./docs/screenshots/sms-push.png) |
| **Adaptive Multi-Subscription Mihomo Routing & `XUDP` Badges** | **Web Updater for Mihomo Kernel & Geo Databases** |
| ![VPN Multi-Subscription Routing](./docs/screenshots/vpn-routing.png) | ![Mihomo & Geo Online Updater](./docs/screenshots/vpn-updater.png) |
| **Wi-Fi Clients, Dual-Stack Policy Binding & `FM11NT08` NFC** | **SQC 0mA Bypass, `BQ2560x HIZ` Auto-Drain & 8-Zone Thermals** |
| ![Wi-Fi Clients & NFC Tap-to-Connect](./docs/screenshots/wifi-clients.png) | ![Power Bypass & 8-Zone Thermal Matrix](./docs/screenshots/power-thermal.png) |

Screenshots use sanitized demo data.

## Documentation and checks

[Console guide (中文)](docs/USER_GUIDE.md) · [Mobile App](mobile-app/README.md) · [Offline dependencies](standalone/offline-deps/README.md) · [Go runtime checksums](standalone/go-runtime/checksums.json) · [IMS source and build instructions](optional/mu300-ims-go/README.md)

On Linux, use Go 1.27.5 to run `sh standalone/check_go.sh`. It tests all three Go modules with local dependencies and an empty module cache, then compares the rebuilt ARM64 panel and IMS binaries byte for byte with the release files. Run `python scripts/check.py` for the remaining offline checks, including frontend syntax and runtime file integrity. For the mobile client, run `flutter analyze && flutter test -j 4` inside `mobile-app/` and `python -m unittest discover -s mobile-app/tool -p "test_*.py"` from the repository root.

## Mobile Companion App (`mobile-app/`)

A lightweight Flutter companion app (**`v1.2.8+11`** with Ed25519-signed update manifest verification) targeting **Android** (split-ABI release APKs), **iOS** (unsigned IPA for AltStore / SideStore / Sideloadly), and **HarmonyOS NEXT** (`-t lib/main_ohos.dart` with ArkTS bridges) is included under `mobile-app/`.

- **Connect without Tailscale on phones** — Supports own-domain HTTPS (`U30_ALLOWED_HOSTS`), local `:8443` native HTTPS with strict SHA-256 certificate pinning (`/opt/mu300/bin/u30air-panel tls-fingerprint`), and optional custom reverse-proxy headers.
- **Capabilities** — Multi-device management with SWR local snapshots, 3-way theme (`system`/`light`/`dark`), Overview/VPN/Dual-SIM/eUICC QR provisioning, SMS search/mark-all-read/push retry, VoWiFi bidirectional voice (focus-loss `inactive` resilience, keep-screen-on, Android/iOS audio interruption handling), local WAV recording playback/re-transcribe/share, live bilingual translation & PTT speaking, `u30air://` deep links, `U30CFG1` encrypted cross-phone config migration, and an optional self-hosted HTTPS update center + SideStore source configured at build time via `--dart-define=U30_UPDATE_MANIFEST_URL=...`.
- **Build & release helpers** — See [mobile-app/README.md](mobile-app/README.md), `mobile-app/tool/patch_platforms.py`, `mobile-app/tool/build_ios_unsigned_ipa.sh`, `mobile-app/tool/release_all.py`, and `mobile-app/tool/publish_app_release.py` (all host/path settings are read solely from CLI flags, env vars, or a local gitignored `.env`).

## License and acknowledgments

See the [project license](LICENSE) and [third-party notices](THIRD_PARTY_NOTICES.md). The bundled [IMS service](optional/mu300-ims-go/LICENSE) is distributed under GPL-3.0. This project builds on [mu300-linux](https://github.com/dikeckaan/mu300-linux) and integrates [Mihomo](https://github.com/MetaCubeX/mihomo) and [lpac](https://github.com/estkme-group/lpac).
