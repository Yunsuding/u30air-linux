# U30 Air 的离线刷机与维护工具

**Go 新版**　参阅 [Go 工具与部署指南](GO.md)。以下电脑端 Python 操作保留给旧版设备和离线准备。

本目录配合仓库根目录的 `u30air-webui/` 和管理脚本使用，适用于 ZTE U30 Air、Ubuntu 24.04 ARM64 与厂商 5.4 内核（基线 `v2026.10.27.2`）。请保留完整仓库。执行前阅读[刷机与维护手册](../docs/MANUAL_FLASH_AND_MAINTENANCE.md)，并另行备份 Android 用户数据和已有 Linux 配置。

**Windows 的 `01` 和 `02` 之间还要安装 Ubuntu。** `01` 只做本机分区备份，`02` 只在 Ubuntu 启动后通过 SSH 安装运行时和 WebUI。

## 准备离线文件

从仓库根目录执行。先安装 Android platform-tools，将 `adb` 加入 `PATH`。下例适用于 **64 位 Windows 和 CPython 3.12**。其他平台请参考[离线依赖说明](./offline-deps/README.md)，将命令中两处平台目录一起替换。macOS / Linux 另需 `lz4` 命令。

```bash
python -m pip install --no-index --require-hashes --find-links standalone/offline-deps/python/win_amd64-cp312 -r standalone/offline-deps/python/win_amd64-cp312/requirements.lock
```

第一条命令从本项目固定版本的 Release 下载文件，不回退到上游仓库。已有完整缓存时只需执行第二条。

```bash
python standalone/fetch_offline_bundles.py --essential-only
python standalone/fetch_offline_bundles.py --essential-only --verify-only
```

默认下载目录为 `device-backups/offline-bundles/`。`--essential-only` 包含一个完整发行 ZIP、一个 VPN 压缩包和 4 个发布元数据文件，约 231 MiB。去掉该选项可下载或校验全部 9 项。`--verify-only` 只在本地按 `bundle-manifest.json` 核对 SHA256，有缺失或校验失败时请先补齐。

## 备份、刷机和安装面板

### 0. 在已 Root 的原厂 Android 备份

只连接目标机，确认 `adb shell su -c id` 返回 `uid=0(root)`。Windows 双击 `01_备份新机校准分区_Android状态.cmd`，也可执行 `python standalone/backup_nv_windows.py`。

默认校验 **28 个必需分区**，另存 GPT。确认退出码为 0，并看到 `[SUCCESS] 已校验 28 个分区并保存 GPT`。加 `--include-boot-images` 时还会尝试保存额外启动镜像，计数可能更高。把 `device-backups/nv-backups/<序列号>-<时间>/` 整份加密另存，保留 `sha256sums.txt`。缺必需分区、哈希不符或 GPT 不完整时停止刷机。切勿跨设备写入校准数据。

### 1. 用本仓库安装器加载本地发行包

将 `device-backups/offline-bundles/mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` 完整解压到新目录。ZIP 只提供本地安装文件，请勿运行包内旧脚本。在仓库根目录按平台选择一条命令，把示例路径换成包含 `mu300/manifest` 和 `payload/` 的解压根目录。可以先在命令末尾加 `-Check`（Windows）或 `--check`（macOS / Linux）进行预检。

Windows PowerShell

```powershell
powershell -NoProfile -File .\standalone\upstream-installer\install.ps1 -Package D:\u30air_flash
```

macOS / Linux

```bash
sh standalone/upstream-installer/install.sh --package "$HOME/u30air_flash"
```

底座已固定为 Ubuntu 24.04 和内核 5.4。新机安装时本地 VPN 模块选 `no`，将 Linux USB ADB 限于本机公钥选 `yes`。核对设备和写入摘要再输入 `INSTALL`。遇到缩小 `userdata`、格式化 SD 卡或 `ERASE` 先停下，相关操作会清除数据。

本仓库的预构建系统安装流程要求本地包，安装器不会自行从上游更新。可复制 `u30air-ubuntu2404-k54.answers.example` 并通过 `-AnswersFile` 或 `--answers` 指定副本。模板的 `MU300_ANS_ADB=yes` 限于本机公钥，`MU300_ANS_PASSWORD=@stdin` 和 `MU300_ANS_CONFIRM=@stdin` 会在运行时读取密码和确认词。

### 2. 在 Ubuntu 启动后通过 SSH 安装

在电脑上先预检，确认设备、系统、存储空间和 `[CHECK OK]` 提示。

```bash
python standalone/provision_device.py --host 192.168.78.1 --user ubuntu --check
```

Windows 双击 `02_一键注入满血系统_Ubuntu启动后.cmd`，或运行 `python standalone/provision_device.py --wizard`。填写 IP 和 SSH 用户名，选择模式后按提示输入归档路径或登录密码。

- **`1` 默认干净安装**对应 `--mode clean`，不导入个人配置。
- **`2` 导入配置**对应 `--mode restore-backup --backup 路径`，需指定可信的 `.tar.gz`。仅导入匹配的 VPN、DHCP 静态租约与终端策略，同名文件会被覆盖。可先用相同参数加 `--check` 核对可导入文件数量。命令行也接受 `--mode clone-personal`。

脚本会下发运行时和 WebUI、清理旧 Cockpit 面板并重启服务。缺少 Mihomo 时会使用 `u30air-patched-vpn-mihomo.tar.gz`。默认保留已有 `power.conf`，文件缺失时才自动写入 60% 停充、50% 复充及常在线模板。`--apply-power-defaults` 会覆盖现有电源策略。

检查 `WEBUI_HEALTH=200_OK` 和 `[SUCCESS] U30 Air` 后，在电脑访问 `http://192.168.78.1:8080/`（按实际 IP 修改），分别核对登录、蜂窝、VPN 和限充状态。

## 切换系统和卸载

`sudo /opt/mu300/bin/mu300-next-boot android && sudo reboot` 在 Ubuntu 上执行，会让下次及后续启动进入 Android，保留 Linux。安装了切换模块时，可在 Android 终端执行 `su -c mu300-linux` 临时启动 Linux。回到 Ubuntu 后用 `sudo /opt/mu300/bin/mu300-next-boot linux` 恢复默认启动 Linux。

**永久卸载 Linux** 另用 `upstream-installer/uninstall.ps1` 或 `uninstall.sh`，需要已 Root 的 Android 和 ADB。卸载会覆盖 Linux 启动槽，默认擦除选项还可能清除 eMMC 和 SD 卡上的 Linux 数据。执行前请阅读手册中关于 `keep`、`secure`、`quick`、`erase` 的说明。公开版仓库根目录的 `uninstall.sh` 只用于卸载 WebUI。

## 运行时目录

- `device-runtime/manifest.json` 记录文件权限和校验信息。`opt-mu300/bin/`、`opt-mu300/lib/` 存放设备脚本及公共库。
- `extra-vpn/` 存放改版 VPN 脚本。`systemd/` 包含服务和订阅检查定时器，是否刷新取决于各订阅的更新周期。
- `system-tuning/` 和 `etc-mu300-templates/` 分别存放系统调优文件与配置模板。
- `upstream-installer/` 存放本仓库维护的跨平台安装器和原始项目参考资料。
