# U30Air Linux — ZTE U30 Air 从原厂 Android 到满血 Ubuntu 24.04 全离线刷机与维护指南

> **适用机型**：中兴 ZTE U30 Air 5G 随身路由器（紫光展锐 `Unisoc T760 / UMS9620` 平台，主板 `ums9620_2h10_feimao`）  
> **锁定黄金固件基线**：`Ubuntu 24.04.5 LTS (ARM64)` + 展锐原厂内核 `Linux 5.4.254-gb50db5b6224c`（`v2026.10.27.2`）

由于早期上游 `mu300-linux` 项目重心已转向 OpenWrt，**U30Air Linux** 将 **Ubuntu 24.04 LTS 完整运行底座、跨平台离线刷机工具、改版 Mihomo 透明代理框架、SQC 0mA 硬件旁路限充以及 `:8080` 极轻量 Web 控制台** 整合为一套可完全离线部署的独立发行版。

> [!IMPORTANT]
> - **SIM 卡硬件与改卡前提说明（国行必读）**：国行版 ZTE U30 Air 出厂无外置卡槽，主板两个卡位原装焊接的是中兴官方内置双贴片云卡（国际版自带外置 Nano 卡槽）。**本项目基于已拆掉原厂中兴贴片卡的改卡机实测验证**（如卡位 1 换装自购物联网卡/改 Nano 卡槽 + 卡位 2 改装 eSIM 小白卡或 Nano 卡槽；仅改了单卡/单卡槽的机器也可正常使用单卡全部能力）。纯 Ubuntu 下没有中兴原厂内置云卡激活与切卡后台，**未在保留原厂中兴贴片卡的未改机上实测过蜂窝拨号**。
> - **关于 ZTE F50 的说明**：ZTE F50 虽同为 `ums9620_2h10_feimao` 主板，但无内置电池且卡槽硬件不同，本手册的二阶段限充/双卡/NFC 脚本仅在 **ZTE U30 Air** 实机完整验证，F50 用户请勿直接整套注入。
> - **关于内部路径前缀说明**：为确保 204 个离线校验文件、Ed25519 签名与老版本无损升级兼容，部分底包文件名（如 `mu300-magisk-*.zip`）及设备内部路径（如 `/opt/mu300/`、`/etc/mu300/`、`mu300-next-boot`）保留原始命名，请按手册中的命令原样使用。

---

## 一、刷机前准备清单

开始前请核对以下 5 项条件（准备齐全约 3 分钟）：

1. **设备状态与电量**：U30 Air 处于原厂 Android 系统，剩余电量 **≥ 50%**，准备一根传输稳定的 Type-C 数据线（建议直插电脑主板 USB 接口，避免经过不稳定扩展坞）。
2. **已获取 Android Magisk Root**：确认执行 `adb shell su -c id` 返回 `uid=0(root)`。
   - **如果还未 Root**：请用浏览器直接打开仓库内置的离线中文图解指南：**`standalone/upstream-installer/site/zh/install/index.html`**，按页面步骤先完成解 BL / 刷入 Magisk。
3. **电脑已安装 Python 3.10+ 与依赖**：需要安装 `requirements.txt` 中的 `paramiko`（纯 Python 管理端依赖）。
4. **电脑已备好 `adb`（Android `platform-tools`）**：
   - 将 `adb` 加入系统 `PATH` 环境变量，**或**直接把 Google 官方 `platform-tools` 文件夹解压放到以下任意默认搜索路径之一（`backup_nv_windows.py` 会自动识别）：
     - `<仓库根目录>/platform-tools/`
     - `<仓库上层目录>/platform-tools/`
     - `~/Downloads/platform-tools/`（下载目录）或 `~/Desktop/platform-tools/`（桌面）
5. **电脑已获取本仓库代码**：通过 `git clone` 克隆，或在 GitHub 页面右上角点击 `Code -> Download ZIP` 解压到纯英文无空格路径（如 `D:\u30air-linux\`）。

---

## 二、跨设备安全铁律与两段式流程总览

1. **严禁跨设备直接 `dd` 全盘镜像！**
   - 每一台 ZTE U30 Air 的 `prodnv`、`nr_fixnv1_a/b`、`nr_fixnv2_a/b`、`nr_runtimenv1/2`、`calinv`、`miscdata`、`persist` 等分区均存有**该台设备独一无二的 IMEI 串号、5G 射频校准参数与 Wi-Fi MAC**。把 A 机的全盘镜像直接写给 B 机会导致串号冲突或无 5G 信号。
2. **标准「两段式全离线刷机法」（同型号任意机器 100% 安全通用）**：

```mermaid
flowchart LR
    A["原厂 Root Android"] -->|"第 0 步: backup_nv_windows.py"| B["导出并校验 29 个本机校准/引导分区"]
    B -->|"第 1 步: 离线包 start.cmd / Magisk"| C["提取本机固件合成纯净 Ubuntu 24.04 + k5.4"]
    C -->|"第 2 步: provision_device.py --mode clean"| D["注入改版 VPN+Mihomo / 0mA 限充 / :8080 WebUI"]
    D --> E["浏览器访问 http://192.168.78.1:8080/"]
```

---

## 三、获取仓库与离线刷机包（含国内加速方式）

在电脑终端执行（Windows 可使用 PowerShell 或 CMD）：

```bash
git clone https://github.com/Yunsuding/u30air-linux.git
cd u30air-linux
pip install -r requirements.txt
```

### 清单与体积说明

| 文件名 | 体积 | 作用 | 是否必须 |
| :--- | :---: | :--- | :---: |
| `mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` | 204.1 MB | 第 1 步全合一离线刷机包（解压运行 `start.cmd`/`start.sh` 或 Magisk 刷入） | **核心必选** |
| `u30air-patched-vpn-mihomo.tar.gz` | 26.9 MB | 第 2 步改版 VPN 框架 + Mihomo ARM64 核心 + GeoIP/GeoSite 离线包 | **核心必选** |
| `mu300-kernel.tar.gz` + `mu300-ubuntu-rootfs.tar.gz` 等 | 202.2 MB | 拆分版内核与 rootfs（供 `upstream-installer/install.ps1` 使用） | 可选 |
| `SHA256SUMS` / `SHA256SUMS.sig` / `SHA256SUMS-magisk` | < 5 KB | 官方 SHA256 哈希与 Ed25519 签名校验文件 | 自动包含 |

### 下载方式（三选一，全部强制 SHA256 逐字节校验）

1. **方式一：仅下载核心包（推荐，约 231 MB，带实时进度条）**
   ```bash
   python standalone/fetch_offline_bundles.py --essential-only
   ```
   > 如需下载全量 9 个包（约 433 MB），去掉 `--essential-only` 即可。

2. **方式二：使用自备 GitHub Release 加速代理下载（推荐国内网络用户）**
   ```bash
   # 将 https://your-gh-proxy.example/ 替换为你自己的 GitHub 文件加速前缀，或设置环境变量 MU300_GH_MIRROR
   python standalone/fetch_offline_bundles.py --essential-only --mirror https://your-gh-proxy.example/
   ```
   > 脚本仍会强制校验官方 SHA256 哈希值，只要校验通过即可确保镜像内容未被篡改。

3. **方式三：浏览器手工下载后本地校验**
   - 直接打开 GitHub Release 页面 `baseline-v2026.10.27.2`，用浏览器或下载工具把核心压缩包下载到 `device-backups/offline-bundles/` 目录；
   - 运行校验命令确认完整性：
     ```bash
     python standalone/fetch_offline_bundles.py --essential-only --verify-only
     ```

---

## 四、路径 A：原厂 Root Android 三步刷入实操

### 第 0 步：备份本机 IMEI 与 5G 校准分区（必做！）

1. 将处于 **原厂 Android 开机状态** 的 U30 Air 通过 USB 连接电脑（开启 USB 调试，并在弹窗点允许；首次执行 `su` 时留意设备端 Magisk 弹窗点「允许」）。
2. 运行备份工具：
   - **Windows**：直接双击 `standalone/01_备份新机校准分区_Android状态.cmd`
   - **macOS / Linux / 命令行**：
     ```bash
     python standalone/backup_nv_windows.py
     # 如希望连同原厂 boot_a/boot_b 等大镜像一起冷备，可追加 --include-boot-images
     ```
3. 看到终端输出如下成功提示后，将 `device-backups/nv-backups/<序列号>-<时间>/` 文件夹额外拷贝一份到网盘或 U 盘永久保存：
   ```text
   [SUCCESS] 全部 29 个关键分区已导出并通过 SHA256 逐字节校验！
   ```

---

### 第 1 步：离线刷入纯净 Ubuntu 24.04 + Linux 5.4 底座

1. 将 `device-backups/offline-bundles/mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` 解压到一个**纯英文无空格目录**（例如 `D:\u30air_flash\`）。
2. 双击运行解压目录内的 `start.cmd`（macOS / Linux 运行 `./start.sh`）：
   - 也可参考 `standalone/u30air-ubuntu2404-k54.answers.example` 预设非交互应答文件（记住修改 `MU300_ANS_PASSWORD`）；
   - 按向导逐项选择：
     - 系统：**`Ubuntu 24.04`**
     - 内核：**`5.4`**（**切勿选 6.6**）
     - `Panel`（旧版 9090 Cockpit）：**`No`**
     - `VPN`（上游未打补丁原版 VPN）：**`No`**
     - 设置你的 `ubuntu` 登录密码（至少 6 位），最后输入大写 **`INSTALL`** 回车确认。
3. 等待约 **3~5 分钟**，脚本会自动提取本机基带/Wi-Fi 固件、写入系统并自动重启进入 Ubuntu。

> **免电脑备选方式**：也可以把 `mu300-magisk-v2026.10.27.2-ubuntu-24.04-k5.4.zip` 拷到设备，在安卓端打开 **Magisk App → 模块 → 从本地安装** 选择该压缩包，刷完点「重启」即可直接进入 Ubuntu 24.04。

---

### 第 2 步：一键离线注入改版 VPN、0mA 限充与 `:8080` WebUI

1. 设备重启约 **60 秒** 后，通过 **USB 线（RNDIS 网卡）** 或连接设备发出的 **随身 Wi-Fi** 接入，默认网关为 `192.168.78.1`（可先执行 `ping 192.168.78.1` 确认连通）。
2. （可选）先运行只读预检核对设备系统、内核和磁盘状态：
   ```bash
   python standalone/provision_device.py --check --host 192.168.78.1
   ```
3. 执行全离线注入：
   - **Windows**：双击 `standalone/02_一键注入满血系统_Ubuntu启动后.cmd`（直接回车使用默认 `192.168.78.1`）
   - **跨平台命令行**：
     ```bash
     python standalone/provision_device.py --host 192.168.78.1 --mode clean
     ```
     > 如果本地 `.env` 已配置 `SSH_PASSWORD`，可附加 `--use-env-password` 免交互输入密码。
4. 输入第 1 步设置的 `ubuntu` 密码，等待约 30 秒看到以下输出即全部就绪：
   ```text
   WEBUI_HEALTH=200_OK
   [SUCCESS] U30 Air (192.168.78.1) 满血独立维护版注入完成！
     -> 管理面板地址: http://192.168.78.1:8080/
   ```
   > 新机首次注入时，若设备不存在 `/etc/mu300/power.conf`，注入脚本会自动写入推荐的 **60% 停充 / 50% 复充防鼓包 + 全场景 5G 常在线** 默认配置；后续随时可在网页端 **`电源和 CPU`** 页面按外出或插电需求自由调节。
5. 用浏览器打开 **`http://192.168.78.1:8080/`**，使用 `ubuntu` 账号密码登录，然后继续阅读 **[`docs/USER_GUIDE.md`](./USER_GUIDE.md)** 完成首次 5 分钟配置！

---

## 五、路径 B：已在运行 Ubuntu 24.04 (`mu300-linux`) 安装与日常热更新

### 1. 首次安装 `U30Air Linux` 控制台与优化套件

- **如果你的设备从早期 `mu300-linux` 迁移而来、尚未装过本项目的改版 VPN + Mihomo 离线包**：直接走上一节第 2 步执行一次 `python standalone/provision_device.py --host 192.168.78.1 --mode clean` 即可补齐全部运行时与 Mihomo 引擎。
- **如果你的设备已具备 `5.4` 内核与改版 VPN 底座，仅安装/更新面板与优化脚本**：
  - **在设备本地 SSH 运行**：
    ```bash
    git clone https://github.com/Yunsuding/u30air-linux.git /tmp/u30air-linux
    cd /tmp/u30air-linux
    sudo bash install.sh --all -y
    ```
    常用可选参数：`--optimize-mihomo`（Mihomo 绑定 CPU 4–7 大核并开启 Unix Socket）、`--enable-battery-limit`（当 `CHARGE_TO` 未配置或为 `100` 时设为 `80%/75%`，已自定义的限充阈值如 `60%` 会被自动保留）、`--keep-online`（仅补全缺失的常在线键值）、`--disable-cockpit`（停用占 110 MB 内存的 9090 Cockpit）。
  - **或从电脑端一键 SFTP 部署**：
    ```bash
    cp .env.example .env      # 填入 SSH_PASSWORD（默认连接 192.168.78.1）
    python deploy.py --with-runtime
    ```

### 2. 日常远程运维命令行 (`manage.py`)

```bash
python manage.py status                    # 一键巡检设备负载、内存、电池、5G 信号与服务状态
python manage.py exec "free -h" --sudo     # 远程执行命令
python manage.py webui-restart             # 仅重启 :8080 WebUI，不打断 Wi-Fi 与蜂窝连接
python deploy.py --check                   # 本地语法 + 远端只读预检
```

---

## 六、卸载 WebUI 与无损回退原厂 Android

### 1. 仅卸载 `U30Air Linux` Web 控制台（保留 Ubuntu 系统）

```bash
sudo bash /path/to/u30air-linux/uninstall.sh
```

该脚本会停止/移除 `u30air-webui.service`、清除 `mu300-vpn.service.d/affinity.conf` 并删除 `/opt/u30air-webui`。

### 2. 无损切回原厂 Android（双系统引导回退）

由于刷机保留了原厂 Android 分区引导链，可通过 SSH 执行（注意完整命令名为 **`mu300-next-boot`**）：

```bash
sudo /opt/mu300/bin/mu300-next-boot android && sudo reboot
```

常用引导控制命令速查：

| 命令 | 作用 |
| :--- | :--- |
| `sudo /opt/mu300/bin/mu300-next-boot status` | 查看当前引导槽位、锁定状态与失败回退次数 |
| `sudo /opt/mu300/bin/mu300-next-boot android` | 将下次及后续启动目标设为原厂 Android |
| `sudo /opt/mu300/bin/mu300-next-boot linux` | 设回默认启动 Ubuntu Linux |
| `sudo /opt/mu300/bin/mu300-next-boot lock` / `unlock` | 锁定/解锁启动目标，防止异常启动计数误切回 Android |

若需要从电脑端彻底卸载 Linux 分区引导，也可使用仓库内安装器卸载入口：

```powershell
# Windows PowerShell
powershell -ExecutionPolicy Bypass -File standalone\upstream-installer\install.ps1 -Uninstall
```

```bash
# macOS / Linux
bash standalone/upstream-installer/uninstall.sh
```

---

## 七、长期维护「红黄绿灯」安全守则

### 🟢 绿灯区（随时放心自主更新）
- **自研 `:8080` WebUI (`u30air-webui/`)**：纯 Python 标准库 + 离线静态前端，本地拉新代码后执行 `python deploy.py` 秒级生效。
- **Mihomo 内核与 GeoIP/GeoSite 规则库**：可直接在网页端 **`VPN` → `核心引擎`** 点击一键在线检查与流式热升级（自动 SHA256 校验与 `mihomo -t` 预检）。
- **常规用户态安全更新**：如 `tailscale`、`curl`、`ca-certificates`、`openssl`、`python3` 等 Ubuntu 24.04 官方源软件包。

### 🟡 黄灯区（改动前先在本地跑 `python scripts/check.py`）
- **VPN 合成分流逻辑（`server.py` 与 `extra-vpn/lib/vpn/mihomo.sh`）**：务必保留置顶的 `PROCESS-NAME,tailscaled,DIRECT`、`PROCESS-NAME,tailscale,DIRECT` 与 `DST-PORT,3478,DIRECT` 规则，且不要将 `8080` 加入 Sniffer 端口列表，以免 Tailscale 断联或面板 `502`。
- **充电保护阈值（`/etc/mu300/power.conf`）**：24×7 插电当服务器用推荐 `60%` 停充 / `50%` 复充；外出便携可在面板 **`电源和 CPU`** 临时切回 `80% / 75%` 或启用「充满一次」。

### 🔴 红灯禁区（请勿触碰）
- **严禁切换至主线 `6.6+` 内核**：缺乏展锐 5G SIPA 硬件转发与 SQC `0mA` 硬件旁路控制寄存器支持。
- **严禁强行解除 `/opt/mu300/bin/mu300-update` 独立维护安全锁并运行 `apply`**：会导致上游镜像覆盖根分区并丢失定制运行时与防鼓包控制。
- **严禁解除 `hostapd` 与 `kmod` 的 `apt-mark hold` 锁定**：避免原厂 Wi-Fi 驱动兼容失效。
- **严禁重新启用旧版 `9090` Cockpit 面板**：常驻占用 `110 MB+` 内存且在移动端适配不佳。

---

> 下一步：系统刷好进入面板后，请继续阅读 **[`docs/USER_GUIDE.md`](./USER_GUIDE.md)** 了解 5 分钟上手设置、各功能模块实战与高频排障 FAQ。
