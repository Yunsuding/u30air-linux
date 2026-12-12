# ZTE U30 Air 刷入 Ubuntu 24.04 与日常维护

适用于 ZTE U30 Air，基线为 `v2026.10.27.2` 的 Ubuntu 24.04 ARM64 和展锐 5.4 内核。已运行该底座的设备可直接看第 2 步或日常维护。新机按顺序完成**本机备份 → 安装 Ubuntu → 安装面板与运行时**。Windows 的 `01` 和 `02` 分别负责备份和最后一步，中间仍需单独运行底座安装器。

> [!WARNING]
> 不要跨设备写入整盘镜像或校准分区。IMEI、射频校准与 Wi-Fi 参数属于本机。先另行备份 Android 用户数据和已有 Linux 配置，分区校准备份不包含这些数据。
>
> 仅在改卡版 U30 Air 上验证过蜂窝拨号。保留原厂内置云卡的版本缺少对应的 Android 激活后台，拨号能力未经验证。F50 的电池和卡槽不同，请勿照搬本手册的二阶段注入。路径中的 `mu300` 是脚本沿用的设备内部名称。

## 一、在电脑上准备工具和离线包

准备稳定的 USB 数据线和充足电量。电脑安装与离线依赖匹配的 Python 和 Android platform-tools，将 `adb` 加入 `PATH`。以仓库根目录为起点执行命令。macOS 和 Linux 上如只有 `python3`，请用它代替 `python`。

```bash
git clone https://github.com/Yunsuding/u30air-linux.git
cd u30air-linux
```

离线 Python 包按平台和解释器版本分别存放在 `standalone/offline-deps/python/<平台>/`。以下命令适用于 **64 位 Windows 和 CPython 3.12**。其他组合请按[离线依赖说明](../standalone/offline-deps/README.md)同时替换两个平台路径，并保持 `--no-index`、`--require-hashes`。安装器不会联网补齐缺失依赖。

```bash
python -m pip install --no-index --require-hashes --find-links standalone/offline-deps/python/win_amd64-cp312 -r standalone/offline-deps/python/win_amd64-cp312/requirements.lock
```

Windows 用 `python -c "import lz4.block"` 检查压缩模块。macOS / Linux 另需 `lz4` 命令。准备本项目发行文件时可在联网电脑执行以下两条命令。已经复制好文件时仅需第二条进行离线校验。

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

只连接目标设备，打开 USB 调试并授权电脑和 Magisk 的 Shell 权限。用 `adb devices` 核对序列号，`adb shell su -c id` 应返回 `uid=0(root)`。Windows 可双击 `standalone/01_备份新机校准分区_Android状态.cmd`，也可在电脑终端运行以下命令。

```bash
python standalone/backup_nv_windows.py
```

默认核对 **28 个必需分区**（19 个校准等关键分区和 9 个引导链分区），逐项比较设备和本地镜像的 SHA256，另存 GPT。请确认脚本以 0 退出并显示以下成功行的开头。

```text
[SUCCESS] 已校验 28 个分区并保存 GPT
```

- 在 `device-backups/nv-backups/<序列号>-<时间>/` 核对 28 个非空 `.img`、`gpt-header.bin`、`gpt-layout.txt`、`by-name.txt` 和 `sha256sums.txt`。默认清单中还包含 GPT 头的本地哈希，GPT 头单独计数。将整份目录加密另存一份，勿上传公开仓库。
- `--serial` 可指定目标序列号，`--out` 可指定新目录。`--include-boot-images` 还会尝试导出 `boot_a`、`boot_b` 等可选大镜像，成功行的分区数可能高于 28。
- **缺少必需分区、哈希不符或 GPT 不完整时停止刷机。** 复查设备型号、Root 权限和 USB 连接，换空目录重新备份。安装器的 `-Backup` / `--backup` 仅备份部分启动数据，不能代替这一步。

## 三、第 1 步，用仓库内安装器和本地 ZIP 安装 Ubuntu

本仓库维护的 `standalone/upstream-installer/` 安装器不会自行从上游更新。默认安装预构建系统时必须提供本地包。**请保留完整仓库，勿执行 ZIP 内附的旧版启动脚本，也不要直接在 Magisk 中刷入 ZIP。** 这两种方式会绕开本仓库的安装策略。

1. 将校验通过的 `mu300-magisk-*.zip` 完整解压到新目录，保留 `payload/`、`mu300/manifest` 和 `mu300/SHA256SUMS`。`-Package` / `--package` 接受该解压根目录，直接传 ZIP 文件或平铺的内核和根文件系统分包会失败。
2. 保持目标设备运行在已 Root 的原厂 Android。在**仓库根目录**按平台选用下列命令，替换示例路径后先做预检。预检会检查本地清单及设备存储条件，不能代替前面的 ZIP 哈希校验和本机备份。

### 预检

Windows PowerShell

```powershell
powershell -NoProfile -File .\standalone\upstream-installer\install.ps1 -Package D:\u30air_flash -Check
```

macOS / Linux

```bash
sh standalone/upstream-installer/install.sh --package "$HOME/u30air_flash" --check
```

### 正式安装

Windows PowerShell

```powershell
powershell -NoProfile -File .\standalone\upstream-installer\install.ps1 -Package D:\u30air_flash
```

macOS / Linux

```bash
sh standalone/upstream-installer/install.sh --package "$HOME/u30air_flash"
```

1. 选择终端向导，确认显示 Ubuntu 24.04 和内核 5.4。系统与内核由包内清单固定。选定是否默认启动 Linux、是否沿用 Android 热点，并为 `ubuntu` 设置独立密码。
2. **新机安装时，本地 VPN 模块选 `no`**，改版 VPN 和 Mihomo 留到第 2 步安装。选 `yes` 需要另行指定本地 `MU300_VPN_MODULE`。旧机若触发已有 VPN 保护检查，请停止并核对原配置。
3. 当询问是否将 Linux USB ADB 限于本机公钥时，建议选 `yes`，需要本机的 `adbkey.pub`。选 `no` 会允许任意接入电脑使用 USB ADB。
4. 核对设备、存储目标与写入摘要。安装会写入 Linux 文件系统、另一启动槽和 `misc`，还可能同步引导链。确认无误后才输入 `INSTALL`，保持供电直到重启。

> [!WARNING]
> 遇到 `ERASE`、`wipe`、覆盖已有区域或缩小 `userdata` 时先停下。重建 SD 卡文件系统会清除卡中数据，缩小 `userdata` 会重写分区表并清除 Android 用户数据。它们都超出常规新机安装的范围。

### 可选的应答模板

可复制 `standalone/u30air-ubuntu2404-k54.answers.example` 到仓库外，在正式安装命令末尾加 `-AnswersFile D:\my.answers` 或 `--answers "$HOME/my.answers"`，路径按实际位置替换。模板中 `MU300_ANS_ADB=yes` 限定本机公钥，`MU300_ANS_PASSWORD=@stdin` 和 `MU300_ANS_CONFIRM=@stdin` 要求运行时分别输入登录密码和确认词，保留这两项即可避免在文件中保存明文密码或自动批准写入。遇到模板未覆盖的设备或存储问题时，脚本会停止并指出缺失的应答。

## 四、第 2 步，在 Ubuntu 上安装面板与运行时

设备进入 Ubuntu 后，电脑通过 USB 网卡或受信任的局域网连接。默认地址为 `192.168.78.1`，SSH 端口 `22`，用户 `ubuntu`。地址、用户名或端口不同请修改对应参数。先确认能用目标账号登录并执行 `sudo`。

```bash
python standalone/provision_device.py --host 192.168.78.1 --user ubuntu --port 22 --check
```

预检会通过 SSH 读取架构、系统、内核、剩余空间与服务状态，并在电脑上检查待上传文件。请核对设备身份和可用空间。见到 `[CHECK OK]` 只说明预检通过，尚未安装。系统应为 `aarch64`、Ubuntu 24.04、`5.4.*` 内核。

**安装会替换运行时、重启服务、清理旧 Cockpit 面板，并调整时区和系统服务。** 已在用的设备请先备份。Windows 双击 `standalone/02_一键注入满血系统_Ubuntu启动后.cmd`，或运行 `python standalone/provision_device.py --wizard`。依次填写目标 IP、SSH 用户名、安装方式和登录密码。所选模式决定是否还需输入归档路径。

| 向导选项 | 命令行参数 | 影响 |
| --- | --- | --- |
| `1` 干净安装（默认） | `--mode clean` | 不导入备份配置，也不会清空原设备上的全部数据 |
| `2` 导入 VPN 与终端策略 | `--mode restore-backup --backup 路径` | 输入本地 `.tar.gz` 的路径后再输入密码，同名配置会被归档内容覆盖 |

命令行也接受 `--mode clone-personal` 作为导入模式。建议始终明确传入 `--backup`。支持保留原路径的基线归档和含 `backup.json` 的索引快照。仅导入归档中的 `/etc/mu300/vpn/`、`vpn.conf`、`dhcp-hosts.conf` 和受支持路径下的 `client_policies.json`，不迁移 SSH 主机密钥、Tailscale 身份、校准分区或电源配置。请使用可信备份，在导入前核对新设备的 LAN 网段及静态租约。

直接用命令行进行新机安装时运行以下命令。

```bash
python standalone/provision_device.py --host 192.168.78.1 --user ubuntu --mode clean
```

如果要从归档导入，改用以下命令。把示例路径换成实际文件。核对预检显示的导入数量后，去掉 `--check` 再执行一次。

```bash
python standalone/provision_device.py --host 192.168.78.1 --mode restore-backup --backup "./backup.tar.gz" --check
```

- 缺少 Mihomo 时，脚本会解压离线 VPN 包。可用 `--vpn-bundle` 指定包路径。已有核心时，只有显式传入 `--force-vpn-bundle` 才重新解压，可能替换已升级的版本。
- **默认保留已有 `/etc/mu300/power.conf`。** 仅在文件缺失时自动使用 60% 停充、50% 复充和常在线模板。`--apply-power-defaults` 会覆盖整份文件，包括自定义限充与 Wi-Fi 空闲策略。

成功时应出现这两行，地址以目标设备为准。

```text
WEBUI_HEALTH=200_OK
[SUCCESS] U30 Air (192.168.78.1) 满血独立维护版注入完成！
```

这表示设备本机的 `/api/ping` 返回 HTTP 200。请在电脑上访问 `http://192.168.78.1:8080/`，使用设备账号登录，再检查电源策略、蜂窝连接、热点和 VPN 状态。需要 Tailscale 时请单独为新设备授权。首次使用请参阅[上手指南](./USER_GUIDE.md)。

## 五、已安装系统的日常维护

以下命令在电脑的项目根目录执行。先检查本机 `.env` 中的连接地址、用户名和密码，避免覆盖已有配置。部署前备份当前配置，并保留 USB 连接以便排障。

```bash
python deploy.py --check
```

预检通过后，按需选择 `python deploy.py` 或 `python deploy.py --with-runtime`。后者额外下发定制运行时和 VPN 脚本。部署可能重启服务，完成后重新登录面板验证。

### 公开版的安装选项

首次配置可将 `.env.example` 复制为 `.env` 并在本机填入 SSH 参数。也可以在设备上进入完整仓库根目录，运行 `sudo bash install.sh` 选择是否应用推荐优化。此脚本适合已有 Ubuntu 24.04 和相应底座的设备。新机缺少 Mihomo 二进制包时，先执行第 2 步。

- `sudo bash install.sh --all -y` 和电脑端公开版 `deploy.py` 都会启用推荐优化。单独传 `-y` 且不选具体优化项也会启用全部优化。
- `--enable-battery-limit` 在 `CHARGE_TO` 为空或为 `100` 时写入 80% 停充和 75% 复充，保留其他自定义上限。`--keep-online` 只补全缺少的空闲策略项。这些规则与第 2 步的整份模板行为不同。
- `--optimize-mihomo` 调整 CPU 绑定等设置，`--disable-cockpit` 停用 Cockpit。

电脑上可用 `python manage.py status` 查看状态，用 `python manage.py exec "free -h" --sudo` 检查内存。`python manage.py webui-restart` 只重启 WebUI 服务。

### 只卸载 WebUI，保留 Ubuntu

在设备上的公开版仓库根目录运行 `sudo bash uninstall.sh`。它会停用并移除面板服务、程序和相关 CPU 绑定文件，保留用户策略、封禁名单及通知设置。现有封禁规则可能继续生效，需要解除时请在卸载前先从面板解封。重装前核对保留的设置。该操作不会卸载 Linux，也不会恢复所有系统改动。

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
- 修改运行时或面板前运行 `python scripts/check.py`。调整 VPN 合成逻辑时保留 Tailscale 直连规则，并避免让流量嗅探接管管理端口 `8080`。
- Mihomo 内核和 Geo 规则库可在面板的 VPN 页面检查更新，在线更新需要网络。完成后核对当前版本、VPN 运行状态及终端连接。
