# ZTE U30 Air 刷入 Ubuntu 24.04 与日常维护

适用于 ZTE U30 Air，基线为 `v2026.10.27.2` 的 Ubuntu 24.04 ARM64，厂商内核 `5.4.254-gb50db5b6224c`。Go 面板监听 8080，Wi-Fi Calling 由随包提供的 Go 服务独立运行。电脑端使用 [u30ctl](../standalone/GO.md)。

| 设备当前状态 | 从哪里开始 |
| --- | --- |
| 原厂 Android，已 Root | 第一至四节，依次备份本机、预检并安装 Ubuntu、安装 Go 面板与运行时 |
| 已启动兼容 Ubuntu，尚未安装本项目定制运行时 | 第一节准备工具与 VPN 包，第四节执行 `provision` |
| 已有本项目定制运行时，迁移或更新面板 | 按第一节构建工具，按第五节执行 `deploy`。无需重刷系统 |

> [!WARNING]
> 不要跨设备写入整盘镜像或校准分区。IMEI、射频校准与 Wi-Fi 参数属于本机。先另行备份 Android 用户数据和已有 Linux 配置，分区校准备份不包含这些数据。
>
> 仅在改卡版 U30 Air 上验证过蜂窝拨号。保留原厂内置云卡的版本缺少对应的 Android 激活后台，拨号能力未经验证。F50 的电池和卡槽不同，请勿照搬本手册的二阶段注入。路径中的 `mu300` 是脚本沿用的设备内部名称。

## 一、在电脑上准备工具和离线包

在电脑上保留完整仓库，以下命令从仓库根目录执行。已有本地副本可跳过克隆。

```bash
git clone https://github.com/Yunsuding/u30air-linux.git
cd u30air-linux
```

按 [Go 工具与部署指南](../standalone/GO.md) 使用 Go 1.26.3 或更新版本构建电脑端程序。下文 `u30ctl` 在 Windows PowerShell 中写为 `.\dist\u30ctl.exe`，在 macOS / Linux 中写为 `./dist/u30ctl`。仓库已提供设备端 ARM64 程序。日常巡检和面板升级只需电脑端工具、完整仓库和 SSH 配置。

### 新机与离线文件

刷入 Ubuntu 前准备稳定的 USB 数据线和充足电量，安装 Android platform-tools，将 `adb` 加入 `PATH`。下文下载与校验发行文件的脚本使用 Python。macOS / Linux 上如只有 `python3`，请用它代替 `python`。

Windows 平台安装器还需 Python 的 `lz4` 模块。下例适用于 **64 位 Windows 和 CPython 3.12**。其他组合请按[离线依赖说明](../standalone/offline-deps/README.md)同时替换两个平台路径。安装器不会联网补齐缺失依赖。

```bash
python -m pip install --no-index --require-hashes --find-links standalone/offline-deps/python/win_amd64-cp312 -r standalone/offline-deps/python/win_amd64-cp312/requirements.lock
```

Windows 用 `python -c "import lz4.block"` 检查压缩模块。macOS / Linux 平台安装器需要 `python3` 和 `lz4` 命令。准备本项目发行文件时可在联网电脑执行以下两条命令。已经复制好文件时仅需第二条进行离线校验。

```bash
python standalone/fetch_offline_bundles.py --essential-only
python standalone/fetch_offline_bundles.py --essential-only --verify-only
```

首条命令从本项目固定版本的 Release 下载，不回退到上游仓库，第二条只在本地按 `standalone/bundle-manifest.json` 逐项核对 SHA256。选中的文件保存在 `device-backups/offline-bundles/`。**出现 `[MISS]`、`[FAIL]` 或非零退出码时请先补齐或重新下载。**

| 文件 | 用途 |
| --- | --- |
| `mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` | 第 1 步的本地系统和内核安装文件，约 204 MiB |
| `u30air-patched-vpn-mihomo.tar.gz` | 第 2 步的 VPN、Mihomo 和规则库，约 27 MiB，保留压缩包 |
| `mu300-release`、`SHA256SUMS`、`SHA256SUMS.sig`、`SHA256SUMS-magisk` | 随上述两包下载的发布元数据和校验文件 |

若通过浏览器从 [基线发行页](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2) 下载，请把表中 **6 个文件**放到上述目录后运行第二条命令。下载时可加 `--mirror https://your-gh-proxy.example/` 并替换为自己的代理前缀。去掉两条命令中的 `--essential-only` 可下载并验证全部 9 项，额外的内核、根文件系统和清单分包只供单独归档。

## 二、第 0 步，在已 Root 的原厂 Android 备份

只连接目标设备，打开 USB 调试并授权电脑和 Magisk 的 Shell 权限。用 `adb devices` 核对序列号，`adb shell su -c id` 应返回 `uid=0(root)`。把 `SERIAL` 替换为本机实际序列号，`BACKUP_DIR` 替换为新的备份目录。每一步都要确认上一条命令成功再继续。

```text
u30ctl nv backup --serial SERIAL --out BACKUP_DIR
u30ctl nv verify --serial SERIAL --dir BACKUP_DIR
```

- 备份包含 **28 个必需分区**（19 个校准等关键分区和 9 个引导链分区）、GPT 及设备信息。备份时可加 `--include-boot-images` 保存存在的原厂启动镜像。省略 `--out` 时，请将后续的 `BACKUP_DIR` 换成工具打印的实际目录。
- `nv verify` 在电脑上离线核验。保留整份目录，包括 `nv-device.json`、分区镜像、GPT、布局和 `sha256sums.txt`，另存一份加密副本，勿公开上传。
- **必需分区缺失、哈希不符、设备身份或 GPT 异常时停止刷机。** 核对设备、Root 权限和 USB 连接，换空目录重新备份。平台安装器自身的部分启动备份不能代替这一步。

## 三、第 1 步，预检并安装 Ubuntu

将校验通过的 `mu300-magisk-*.zip` 完整解压到新目录。以下 `EXTRACTED_PACKAGE` 为同时包含 `payload/`、`mu300/manifest` 和 `mu300/SHA256SUMS` 的解压根目录。**不要运行 ZIP 内附的旧脚本，也不要直接在 Magisk 中刷入 ZIP。**

### 预检

保持设备运行在已 Root 的原厂 Android。两处序列号均填写刚才核对过的目标机序列号。预检会比对备份、实机校准数据、GPT 及安装文件哈希，并调用仓内平台安装器检查存储条件。可能上传临时检查脚本，尚未发起分区写入。

```text
u30ctl nv preflight --serial SERIAL --confirm-device SERIAL --dir BACKUP_DIR --package EXTRACTED_PACKAGE
```

### 正式安装

预检通过并再次核对目标与备份后，在交互终端将上条命令中的 `preflight` 改为 `install`。工具会重做预检，要求手动输入目标序列号，直接回车可取消。确认后会再次核对设备和文件，调用 `standalone/upstream-installer/` 中的 Windows PowerShell 或 POSIX shell 安装器。保留安装器自身的确认步骤。

1. 在终端向导中确认显示 Ubuntu 24.04 和内核 5.4。系统与内核由包内清单固定。选定是否默认启动 Linux、是否沿用 Android 热点，并为 `ubuntu` 设置独立密码。
2. **新机安装时，本地 VPN 模块选 `no`**，改版 VPN 和 Mihomo 留到第 2 步安装。旧机若触发已有 VPN 保护检查，请停止并核对原配置。
3. 当询问是否将 Linux USB ADB 限于本机公钥时，建议选 `yes`，需要本机的 `adbkey.pub`。选 `no` 会允许任意接入电脑使用 USB ADB。
4. 核对设备、存储目标与写入摘要。安装会写入 Linux 文件系统、另一启动槽和 `misc`，还可能同步引导链。确认无误后才输入 `INSTALL`，保持供电直到重启。

> [!WARNING]
> 遇到 `ERASE`、`wipe`、覆盖已有区域或缩小 `userdata` 时先停下。重建 SD 卡文件系统会清除卡中数据，缩小 `userdata` 会重写分区表并清除 Android 用户数据。它们都超出常规新机安装的范围。

## 四、第 2 步，在 Ubuntu 上安装 Go 面板与运行时

### 建立可信的 SSH 连接

设备进入 Ubuntu 后，电脑通过 USB 网卡或受信任的局域网连接。首次配置可将仓库根目录的 `.env.example` 复制为 `.env`，填写 `SSH_HOST`、`SSH_PORT`、`SSH_USER` 和 `SSH_PASSWORD`。默认 USB 地址为 `192.168.78.1`，SSH 端口 `22`，用户 `ubuntu`。需要密码登录和 sudo 权限。不要提交本机配置。

在可信本机终端核对设备的 SSH 主机公钥指纹，第一次连接用 `u30ctl -pin SHA256:已核对的指纹 check`。已固定指纹时运行 `u30ctl check`。遇到密钥冲突、认证失败或系统不匹配时先停下复核。设备须满足本手册的系统与内核版本，并提供 `mu300-api`、`perl`、`systemd-run`、`flock`，`/tmp` 可用空间需大于 96 MiB。

### 首次安装

先用 `u30ctl offline-check` 在电脑上验证离线 VPN 包、ARM64 程序和服务清单。确认目标与所需备份后，在下面两种方式中选一种。安装会替换运行时文件并重启相关服务。

| 需求 | 在电脑端执行 |
| --- | --- |
| 安装运行时和面板，不导入其他设备的配置 | `u30ctl provision` |
| 同时导入可信的网络配置 | 先运行 `u30ctl -restore "./backup.tar.gz" offline-check`，通过后运行 `u30ctl -restore "./backup.tar.gz" provision` |

导入支持旧版路径归档和带 `backup.json` 的索引快照。仅恢复 VPN、DHCP 静态租约和终端策略，同名配置会被覆盖。先核对 LAN 网段和租约。不会迁移 SSH、Tailscale 身份、消息、校准分区或电源策略。安装默认保留已有 `/etc/mu300/power.conf`，缺少 Mihomo 时使用离线包。若工具提示旧 VPN 库仍为实体目录，请保留原目录并先检查兼容性。

安装通过后，执行 `u30ctl verify` 复查面板。通过可信网络访问 `http://192.168.78.1:8080/`（按实际地址修改），使用设备账号登录，检查蜂窝、热点、VPN、限充和所需的 Wi-Fi Calling 注册状态。新设备的 Tailscale 需要单独授权。首次使用请参阅[上手指南](./USER_GUIDE.md)。

## 五、已安装系统的日常维护

在电脑的完整仓库根目录执行。连接与指纹设置见第四节。升级前保留 USB 连接，结束通话并关闭临时自动接听窗口。

| 操作 | 用途 |
| --- | --- |
| `u30ctl status` | 巡检系统、服务、空间和主卡索引 |
| `u30ctl shadow` | 在设备回环地址临时运行待升级面板，只读比对静态资源及状态 |
| `u30ctl backup` | 按需将 VPN、DHCP 与终端策略保存到电脑的 `device-backups/network/`。含敏感数据，需加密保管 |
| `u30ctl deploy` | 更新 Go 面板、兼容命令及订阅任务。IMS 程序与服务文件都未变化时跳过通信更新 |
| `u30ctl verify` | 通过 SSH 隧道登录 8080，检查静态资源和只读业务查询并注销 |

若通信程序更新，IMS 可能短暂重新注册。部署前原件保存在电脑的 `device-backups/go-deploy/`。设备会等待验收，安装失败或未按时收到确认会尝试回退。若回滚未确认，请先核对实际服务状态与原件。上述归档只覆盖相应的文件，不能代替系统、用户数据或 NV 备份。

## 六、切换启动系统或永久卸载 Linux

### 保留双系统，切换启动目标

先记下安装器是否成功安装 Magisk 的 `MU300 Linux` 切换模块。缺少模块时，先确认可用的返回 Linux 途径。通过 SSH 在 **Ubuntu** 运行 `sudo /opt/mu300/bin/mu300-next-boot status`，核对默认系统、槽位、锁定状态和 `boot control: writable`。状态异常时停止操作。

| 目的 | 在哪里操作 | 命令及效果 |
| --- | --- | --- |
| 下次启动到 Android，并保留 Linux | Ubuntu 终端 | `sudo /opt/mu300/bin/mu300-next-boot android && sudo reboot`。这也会把**后续默认启动**改为 Android，不会自动在再下一次重启时回到 Linux |
| 从默认 Android 临时进入 Linux | 已 Root 的 Android 终端 | 在切换模块可用时执行 `su -c mu300-linux`，或使用该模块的操作按钮。设备会重启进入 Linux，未更改默认设置时再重启回到 Android |
| 恢复默认启动 Linux | 已进入 Ubuntu 后 | `sudo /opt/mu300/bin/mu300-next-boot linux`，再用 `status` 确认 |

`mu300-next-boot lock` 会让正常的连续启动失败回退机制失效，`unlock` 恢复按失败次数回退。通常无需修改锁定设置。切换系统会断开 SSH 连接，以上操作均保留 Linux 文件系统。

### 永久移除 Linux 引导

**只想进入 Android 时到此为止。** 以下卸载器会修改启动控制信息，并用当前 Android 启动镜像覆盖 Linux 槽的启动镜像。即使选择 `keep`，原 Linux 也不能再按上述方式启动。它还会清理安装残留并尝试移除 Magisk 切换模块。

先备份需要保留的所有数据，进入已 Root 的 Android，连接 USB、确认 ADB 授权与序列号。仅在决定卸载后才从**电脑的仓库根目录**运行对应平台的独立卸载器。请勿将它与仓库根目录的面板卸载脚本混用。

```powershell
powershell -NoProfile -File .\standalone\upstream-installer\uninstall.ps1
```

```bash
sh standalone/upstream-installer/uninstall.sh
```

### 单独决定是否清除数据

- 若检测到 eMMC 上的 Linux，默认 `secure` 会覆盖 Linux 区域并抽样检查。`quick` 只擦除文件系统头部，数据仍可能被读取。**要保留文件系统内容需显式选 `keep`。**
- 若检测到 SD 卡上的 `mu300sd` 文件系统，默认 `erase` 会覆盖前 64 MiB。要保留请另选 `keep`。两处选项互相独立。
- 请逐项读完摘要再决定是否输入大写 `UNINSTALL`。不确定时取消。macOS / Linux 脚本还可能询问是否将空间归还 `userdata`，该实验选项会重写分区表并清除 Android 用户数据。需要保留 Android 数据时选择 `no`，不要确认 `ERASE`。

## 七、维护边界

- 本项目独立维护这套系统和安装器，不自动跟随上游发行版。运行时按厂商 5.4 内核适配。保留 `hostapd` 和 `kmod` 的版本锁定，避免未经验证的内核或上游整机更新覆盖定制驱动与脚本。
- 在 Linux 主机上运行 `sh standalone/check_go.sh` 检查 Go 面板、电脑工具与 IMS，运行 `python scripts/check.py` 检查兼容性和交付文件。调整 VPN 合成逻辑时保留 Tailscale 直连规则，并避免让流量嗅探接管管理端口 `8080`。
- Mihomo 内核和 Geo 规则库可在面板的 VPN 页面检查更新，在线更新需要网络。完成后核对当前版本、VPN 运行状态及终端连接。

## 八、旧版设备兼容说明

旧版 Windows `01` 或 `python standalone/backup_nv_windows.py` 负责校准备份，`02` 或 `python standalone/provision_device.py --wizard` 只适用于 Ubuntu 启动后安装旧版运行时。两者之间仍需安装 Ubuntu。旧版面板使用 `python deploy.py --check` 预检。已启用 Go 面板时请使用第五节的命令，避免混用旧安装和恢复脚本。

旧版直接调用平台安装器时使用的 `standalone/u30air-ubuntu2404-k54.answers.example` 适用于安装器本身的 `-AnswersFile` 或 `--answers` 参数。`u30ctl nv install` 需要交互式确认，不接受应答模板。

公开版仓库根目录的 `install.sh` 和 `uninstall.sh` 仅供旧版面板使用。旧版 `--all -y` 会启用推荐优化，包括电源和网络设置。卸载脚本会停用面板服务，并保留部分设置与封禁规则，不能完整移除 Go 运行时。永久卸载 Linux 另见第六节。
