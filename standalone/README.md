# U30 Air 的离线刷机与维护工具

设备运行 Go 管理面板和独立的 Wi-Fi Calling 服务。电脑端用 `u30ctl` 巡检、备份、安装和更新。适用于 ZTE U30 Air、Ubuntu 24.04 ARM64 和厂商内核 `5.4.254-gb50db5b6224c`（基线 `v2026.10.27.2`）。

## 选择操作

保留完整仓库，从仓库根目录按 [Go 工具与部署指南](GO.md) 构建 `u30ctl` 并配置 SSH。下文的 `u30ctl` 在 Windows PowerShell 中写为 `.\dist\u30ctl.exe`，在 macOS / Linux 中写为 `./dist/u30ctl`。首次连接前请从可信终端核对 SSH 主机指纹，用 `u30ctl -pin SHA256:已核对的指纹 check` 记录。

| 设备状态 | 操作顺序 |
| --- | --- |
| 已有本项目定制运行时，迁移或升级面板 | `u30ctl check` → 可选 `u30ctl shadow` → `u30ctl deploy` → `u30ctl verify`。无需刷机 |
| 已启动兼容 Ubuntu，尚无本项目定制运行时 | 准备离线 VPN 包，按下文第 2 步安装 |
| 原厂 Android，已 Root | 完整阅读[刷机与维护手册](../docs/MANUAL_FLASH_AND_MAINTENANCE.md)，准备发行文件后依次执行第 0、1、2 步 |

更新前结束通话并关闭临时自动接听窗口。部署会将本次替换的原件保存到电脑的 `device-backups/go-deploy/`，验收失败或超时会尝试回退。可另用 `u30ctl backup` 导出 VPN、DHCP 和终端策略。请加密保管这些文件，并另行备份用户数据。

## 新机离线文件

Android 阶段需要 Android platform-tools，将 `adb` 加入 `PATH`。Windows 平台安装器还需 Python 的 `lz4` 模块，下例适用于 **64 位 Windows 和 CPython 3.12**。其他平台参考[离线依赖说明](./offline-deps/README.md)。macOS / Linux 刷机需安装 `python3` 和 `lz4` 命令。

```bash
python -m pip install --no-index --require-hashes --find-links standalone/offline-deps/python/win_amd64-cp312 -r standalone/offline-deps/python/win_amd64-cp312/requirements.lock
```

以下 Python 脚本从本项目固定版本的 Release 下载文件，不回退到上游仓库。已有完整缓存时只需执行第二条。日常 Go 面板升级无需运行下载脚本。

```bash
python standalone/fetch_offline_bundles.py --essential-only
python standalone/fetch_offline_bundles.py --essential-only --verify-only
```

默认下载目录为 `device-backups/offline-bundles/`。`--essential-only` 包含一个完整发行 ZIP、一个 VPN 压缩包和 4 个发布元数据文件，约 231 MiB。去掉该选项可下载或校验全部 9 项。`--verify-only` 只在本地按 `bundle-manifest.json` 核对 SHA256，有缺失或校验失败时请先补齐。

## 备份、刷机和安装面板

### 0. 在已 Root 的原厂 Android 备份

只连接目标机，用 `adb devices` 核对序列号，并确认 `adb shell su -c id` 返回 `uid=0(root)`。将 `SERIAL` 和 `BACKUP_DIR` 替换为目标序列号及新的备份目录。

```text
u30ctl nv backup --serial SERIAL --out BACKUP_DIR
u30ctl nv verify --serial SERIAL --dir BACKUP_DIR
```

默认校验 **28 个必需分区**，另存 GPT。备份时加 `--include-boot-images` 可保存存在的原厂启动镜像。整份目录加密另存。缺少分区、哈希不符或 GPT 不完整时停止刷机。切勿跨设备写入校准数据。

### 1. 用本机备份和解压后的发行包预检

将 `device-backups/offline-bundles/mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` 完整解压到新目录。将 `EXTRACTED_PACKAGE` 换成包含 `mu300/manifest` 和 `payload/` 的解压根目录，勿运行 ZIP 内的旧脚本。

```text
u30ctl nv preflight --serial SERIAL --confirm-device SERIAL --dir BACKUP_DIR --package EXTRACTED_PACKAGE
```

预检通过后，按[手册第三节](../docs/MANUAL_FLASH_AND_MAINTENANCE.md)在交互终端核对目标、备份和写入摘要，使用 `nv install` 调用仓内平台安装器。新机的本地 VPN 模块选 `no`，留到下一步安装。遇到缩小 `userdata`、格式化 SD 卡或 `ERASE` 先停下，这些操作会清除数据。

### 2. Ubuntu 首次启动后安装 Go 运行时

在电脑上用 `u30ctl offline-check` 校验安装包，`u30ctl check` 核对设备、系统和可用空间。新机使用 `u30ctl provision` 安装。若需导入可信的网络配置，改用 `u30ctl -restore "./backup.tar.gz" provision`，同名策略会被覆盖。已有电源配置会保留，缺少 Mihomo 时使用本项目离线包。

安装后运行 `u30ctl verify`，通过可信网络访问 `http://192.168.78.1:8080/`（按实际地址修改），使用设备账号登录，复查蜂窝、VPN、限充和通信状态。

## 旧版设备兼容入口

Windows `01` 和 `python standalone/backup_nv_windows.py` 用于旧流程的 Android 备份。`02` 和 `python standalone/provision_device.py --wizard` 用于 Ubuntu 启动后的旧版面板安装，中间仍需单独安装 Ubuntu。已启用 Go 面板的设备请使用 `u30ctl deploy`。公开版仓库根目录的 `uninstall.sh` 只用于旧版面板，不适用于 Go 运行时。

## 切换系统和卸载

`sudo /opt/mu300/bin/mu300-next-boot android && sudo reboot` 在 Ubuntu 上执行，会让下次及后续启动进入 Android，保留 Linux。安装了切换模块时，可在 Android 终端执行 `su -c mu300-linux` 临时启动 Linux。回到 Ubuntu 后用 `sudo /opt/mu300/bin/mu300-next-boot linux` 恢复默认启动 Linux。

**永久卸载 Linux** 另用 `upstream-installer/uninstall.ps1` 或 `uninstall.sh`，需要已 Root 的 Android 和 ADB。卸载会覆盖 Linux 启动槽，默认擦除选项还可能清除 eMMC 和 SD 卡上的 Linux 数据。执行前请阅读手册中关于 `keep`、`secure`、`quick`、`erase` 的说明。

## 运行时目录

- `go-runtime/` 提供 ARM64 面板、服务与订阅定时任务配置、SHA256 清单。IMS 程序位于 `device-runtime/opt-mu300/bin/mu300-ims-go`。
- `u30ctl/` 包含电脑端工具与固定版本的 SSH 依赖源码。`offline-deps/go/` 提供 IMS 编译用的离线模块代理。
- `device-runtime/manifest.json` 记录文件权限和校验信息。`opt-mu300/bin/`、`opt-mu300/lib/` 存放设备脚本及公共库。
- `extra-vpn/` 存放改版 VPN 脚本。`systemd/` 包含服务和订阅检查定时器，是否刷新取决于各订阅的更新周期。
- `system-tuning/` 和 `etc-mu300-templates/` 分别存放系统调优文件与配置模板。
- `upstream-installer/` 存放本仓库维护的跨平台安装器和原始项目参考资料。
