# U30 Air 的 Go 面板与电脑工具

适用于已刷入本仓库 Ubuntu 24.04 ARM64、厂商内核 5.4.254-gb50db5b6224c 的 U30 Air。设备保留两个独立服务。管理端使用 Go 内嵌网页，监听 8080。通信端运行自带的 mu300-ims-go，独立处理 IMS 注册、短信和语音。更新面板时，若通信程序和服务文件校验值都相同，工具会跳过这两个文件。

## 从仓库根目录构建

需要本机 Go 1.26.3 或更新版本以及完整仓库。Windows PowerShell 示例

```powershell
$env:GOTOOLCHAIN="local"
$env:GOPROXY="off"
$env:GOWORK="off"
$env:CGO_ENABLED="0"
go -C standalone/u30ctl build -mod=vendor -trimpath -buildvcs=false -ldflags="-s -w" -o ../../dist/u30ctl.exe .
if (!(Test-Path .env)) { Copy-Item .env.example .env }
```

Linux 或 macOS 示例

```sh
export GOTOOLCHAIN=local GOPROXY=off GOWORK=off CGO_ENABLED=0
go -C standalone/u30ctl build -mod=vendor -trimpath -buildvcs=false -ldflags="-s -w" -o ../../dist/u30ctl .
test -f .env || cp .env.example .env
```

后文的 `u30ctl` 在 Windows PowerShell 中写为 `.\dist\u30ctl.exe`，在 macOS / Linux 中写为 `./dist/u30ctl`。默认根目录是当前工作目录，可以在子命令前用 `-root` 指向仓库。电脑端应用读取仓库根目录的本地 .env 或环境变量 SSH_HOST、SSH_PORT、SSH_USER、SSH_PASSWORD，兼容 SSH_KEY_PASS。支持密码登录与 sudo。设备的面板和 SSH 使用同一系统账号。管理页面使用 HTTP，请仅限可信管理网络访问。

已有指纹按 SSH_KNOWN_HOSTS_FILE 和 SSH_HOST_KEY_ALIAS 使用，默认是 .ssh_known_hosts 和 u30air-device。新机先在可信本地终端核对 SSH 主机公钥指纹，用 `u30ctl -pin SHA256:已核对的指纹 check` 记录。主机密钥冲突或认证失败立即停止，只有 TCP 无法连接时才回退至 USB 网卡地址。这不包括 ADB 端口转发。更换设备请使用独立的指纹文件。

## 日常管理和恢复

| 操作 | 实际效果 |
|---|---|
| `u30ctl check` 或 `u30ctl status` | 核对设备型号、内核、系统工具、空间、进程和资源，最后的卡槽索引 0 表示 SIM1 |
| `u30ctl shadow` | 在设备回环地址 18081 启动有时限的临时实例。登录会话只留在内存，禁用后台任务和业务写入口。比对所有静态文件并读取首页、供电和网络状态 |
| `u30ctl backup` | 只导出 VPN、DHCP 和终端策略到本机 device-backups/network。包含敏感网络配置，需加密保存，不要公开 |
| `u30ctl snapshot` | 不停服务，单独保存并检查当前 Go 面板、命令入口、服务文件及 IMS 的运行时快照 |
| `u30ctl -restore 路径/previous.tar.gz rollback-check` | 只在电脑检查配套摘要、文件清单、程序架构和服务兼容性。给出目标面板 SHA256，无需连接设备 |
| `u30ctl -restore 路径/previous.tar.gz rollback` | 先检查原件，再备份设备当前版本并执行回退。验收失败时尝试恢复到操作前的版本 |
| `u30ctl deploy` | 已装定制底座的升级。替换 Go 面板、CLI、订阅定时任务和需要更新的 IMS 文件。保留现有用户数据及本机私有配置 |
| `u30ctl -keep-ims deploy` | 在部署锁内确认 IMS 与现行程序一致，拒绝需要重启通信端的更新。仍会短暂停止面板 |
| `u30ctl deploy-status 任务号` | 使用安装前输出的八位任务号，只读查询本次升级、首装或回退进度及结果。设备重启后记录清除 |
| `u30ctl verify` | 核对磁盘文件、脚本执行位、运行进程和 SHA256，再经 SSH 登录 8080 验证资源与接口并注销。IMS 未启动时只核验其磁盘文件 |
| `u30ctl offline-check` | 先按[离线准备说明](README.md#新机离线文件)准备 VPN 包。在电脑上校验该包、ARM64 文件和服务清单，并试组装完整包 |
| `u30ctl provision` | 已启动到兼容 Ubuntu 的新机，安装定制运行时及离线 VPN，现有电源配置保持不变。缺少引擎时需预备本项目固定离线包 |
| `u30ctl -restore 备份路径 provision` | 只按白名单恢复网络配置。兼容旧的 tar.gz 和带索引的快照。不会迁移 SSH 身份、Tailscale 身份、消息或会话 |

正在使用通信功能时建议在备份和预验后使用 `-keep-ims`。该参数也可加在 `rollback` 前。已知两个版本之间仅修改 IMS 联网启动依赖时，更新和回退只重新加载服务定义。保护模式记录 IMS 的进程与启动实例，拒绝需要重启 IMS 或在通信期间长时间独占读卡通道的旧版回退。遇到保护提示请保留现场，核对已装版本和通信状态。此参数无法避免外部网络引发的注册变化。自启沿用用户已有选择，新版本使用带超时的 `u30air-uplink-ready.service`。

普通升级不替换常驻流量脚本。维护底座时应先检查流量账本和断网策略，验证采样和文件发布成功才允许执行配额动作。原有 Python 安装、卸载和恢复流程遇到 Go 面板会中止。

完整首装会分别报告当前已运行和需要重启后核验的服务。工具核对启动配置与实际运行状态，只有在通道空闲时才尝试启动缺失的副卡 AT 服务。SIM 准备和无线预热留给下次开机。为避免影响供电与联网，工具保留现有电源和 VPN 进程。已有订阅的设备如未启动订阅定时器，也会提示重启后再核验。首装工具不会替你重启设备。

Go 面板优先使用系统订阅定时器。若定时器停用、服务失败或仍调用旧命令，面板在下一轮检查时按订阅到期时间接管，检查间隔为 15 分钟。若部署或 eSIM 写卡正在进行，自动刷新跳过这一轮。手动刷新仍可用。关闭日志自动清理后，性能策略仍会按计划应用。

运行时快照和升级前的原件都保存在 `device-backups/go-deploy/时间戳/`。仅使用自己保存的可信原件，连同 `previous.tar.gz.sha256` 一起保管。摘要可检测损坏，不能证明文件来源。先执行 `rollback-check` 并核对版本，确需回退再执行 `rollback`。23 项快照包含 IMS 和 10 个双卡相关脚本，21 项升级原件保留设备现有 IMS。旧版 13 项与 11 项原件仍可校验，但不包含双卡脚本。回退只接受完整的 Go 升级文件集，命令入口和服务定义须与本工具兼容。完整装机包、网络配置、eSIM、短信和录音不在回退范围。

部署与回退和新版面板的 eSIM 写卡共用互斥锁。安装器停止旧面板和替换文件时还会锁定读卡通道，随后释放读卡锁，供 IMS 读取设备标识并完成鉴权。部署锁持续到事务结束。回退到可能不识别部署锁的旧面板时，在启动该面板前重新锁定读卡通道。遇到忙提示，等操作结束后再试。首次从旧版升级前，请先确认下载、切卡和通话已结束。网络配置备份的配套摘要存在时必须匹配，缺少摘要的旧包会提示。网页里的“备份”使用设备支持的 JSON 或 ENC，导入时先预览，默认跳过登录密码和 SSH 公钥。

升级先用 SHA256 验证上传内容和下载到本机 device-backups/go-deploy 的替换前原件。设备端用 flock 串行安装，检查文件没有被并发修改，逐个同目录替换。若正在通话或自动接听窗口未结束会中止。通信文件变化时可能短暂重新注册。设备在后台独立等待面板、原 IMS 注册和电脑验收，电脑失联或拒绝验收会触发回退。若显示回滚未确认，应先核对服务与本机原件。不要混用旧版部署脚本。旧 VPN 库若仍为实体目录，完整安装将中止并保留该目录。

设备就绪后有 210 秒确认窗口。各项验收共享剩余时间，扣除查询耗时，并为反馈预留 30 秒。设备拒绝逾期确认。若 SSH 超时，工具关闭失联连接。请重新运行 `u30ctl deploy-status 任务号` 核对状态。查询不会补发确认。尚未确认时断线，设备到期会自动尝试回退。若设备已重启或查不到结果，请用 `u30ctl check` 和 `u30ctl verify` 核对实际状态。

## Ubuntu 双卡双待（实验功能，默认关闭）

本功能使用两张卡各自的蜂窝通道。SIM 1 为唯一上网卡，SIM 2 使用当时启用的一个号码接收蜂窝短信。双待不支持同一 eUICC 上多个配置同时驻网。当前只完成离线验证，射频、漫游准入、短信投递及业务开通须分开验收。

1. 按下节升级。仅在确认备份可回退、主卡工作正常、无通话或写卡、没有多号待机和未决切换时安排启用。确认开机默认和当前数据卡均为 SIM 1，两个卡槽的射频许可均已开启。不要更改主卡的 APN 或 VPN。
2. 在网络页预约双待。预约本身不触发重启、切号或断网。需要更换副卡号码时，在获准的空闲窗口内、重启之前手动选中已安装的目标配置并核对。此操作会影响原副卡的 IMS 服务。切号后不会自动拉起 IMS。没有目标配置时停下，不重复下载。
3. 由设备所有者安排一次正常重启。开机准备读取一次 `/etc/mu300/sim2-standby`，本次开机由 `/run/mu300/sim2-standby-mode` 固定。期间锁定切卡、流量超限切换、修改副卡数据及蜂窝发送。副卡只允许读取配置。取消预约不会在本次双待中立即解锁，须等下一次正常开机。
4. 先验证主卡网络。确认 `sim-slot` 为 0、基带数据路由为 0、上网接口为 `sipa_eth0`，副卡接口 `sipa_eth8` 无地址和默认路由。核对 DNS、双栈 HTTPS、VPN、远程管理和 SIM 1 短信。数据路由不能可靠回读时暂停拨号，防止误走副卡。程序不会为副卡创建用户数据连接。基带注册信令和运营商计费需另行核实。
5. 查看面板的射频和注册状态。启动状态 `ready` 仅表示射频启动和主卡路由检查完成。仅收到有效的注册查询回包才显示驻网。拒绝、未知、锁卡或存储不可用时查看 `/run/mu300/sim2-standby-state`，不要反复切号、重启或发送。副卡收件读取 SIM 的 SM 存储，前后核对卡身份。无空间时保留原件并停止副卡启动。意外直达的短信帧在 `/etc/mu300/sms-pool.slot1/incoming/` 单独保留，不自动确认为主卡短信。
6. 核实副卡能收到属于本号码的短信，并用运营商开通记录或套餐状态确认业务已激活。只有这一步通过后，才在面板确认启动单号 Wi-Fi Calling。原有 IMS 自启偏好不变，双待每次开机都要单独确认。本次许可只保存在 `/run`。禁止用 IMS 注册失败推断写卡失败或重新写卡。
7. 如需回退，先在面板取消双待，安排下一次正常开机并确认已退出保护，再使用已校验的运行时原件。回退程序不会还原卡内配置或切换号码。

## 已装设备的升级验收

1. 在新电脑上拉取目标提交，按本页开头的命令从当前源码重新构建 `u30ctl`。检查本机凭据和可信设备指纹。不要把密码、号码、卡号、激活码或备份放入仓库。
2. 依次执行 `u30ctl check`、`u30ctl snapshot`。记下当前卡槽、服务状态和快照位置，用 `u30ctl -restore 快照路径/previous.tar.gz rollback-check` 验证。设备空闲时运行 `u30ctl shadow`，失败则先排查。
3. 确认没有通话、临时接听窗口、写卡、切卡或其他安装任务后执行 `u30ctl deploy`。记下八位任务号和本机原件路径。若失联先查 `u30ctl deploy-status 任务号`，避免重复部署。IMS 有更新时会短暂重新注册。
4. 成功后执行 `u30ctl verify` 和 `u30ctl check`。核对运行程序与 `standalone/go-runtime/checksums.json`，确认原有网络、卡槽、IMS 注册已恢复，服务无意外重启。若回滚未完成，先查任务状态和本机原件，确认设备空闲后再决定是否执行 `rollback`。
5. 打开通信页面，检查注册时间、脱敏诊断、短信时间线与会话分页、待发送及重试统计。Wi-Fi Calling 默认使用单号。实验性多号码待机使用 SIM 2 上的独立配置，升级前先停止多号码服务并核对异常切换标记。恢复后逐号检查，不能只看注册总数。需要测试短信或通话时先核实本机号码，注意运营商计费和接听策略。记录投递阶段，只有全部分段都有送达回执时才算已送达。
6. 连续观察面板和 IMS 的内存、CPU 时间、重启次数、未完成通知和注册状态。分开记录空闲与打开页面时的样本，并注明采样间隔和实际观察时长。断电、断网、切卡和写卡中断优先使用离线模拟环境验证。

### 状态和恢复边界

- 短信通知队列按目标计数，最多同时存放 40 个任务，持久化待发记录最多 400 条。重启后按原消息和目标指纹恢复，普通待恢复记录保留至多 24 小时，验证码在 5 分钟后停止投递。删除原短信、换卡或更改接收目标会影响恢复。外部平台已经接收而设备尚未记下结果时断电，可能重复通知。
- eSIM 下载在提交前保存操作编号和芯片、号码列表的摘要，保留最近 64 个操作编号。遇到未确认任务，回到原卡槽刷新号码和回执，人工核对后再结束跟踪。恢复过程不会重发激活码或自动启用号码。简要结果可通过 `mu300-euicc download-status` 查看。
- 配额保存会核对活动卡与账本。若档案已保存但策略未同步，先刷新并核对原卡，再重新保存。未完成同步时会暂停相关自动切卡。

## Android 备份和安装

请先阅读[刷机与维护手册](../docs/MANUAL_FLASH_AND_MAINTENANCE.md)，准备 ADB、设备侧权限和本仓库的离线安装包。平台安装器在 Windows 上使用 Python 的 `lz4` 模块，在 macOS 和 Linux 上使用 `python3` 与 `lz4` 命令。NV 备份包含标定与启动链，无法代替个人数据备份。另行保存个人数据，核实目标机和供电后再操作。

```text
u30ctl nv backup --serial SERIAL --out BACKUP_DIR --include-boot-images
u30ctl nv verify --serial SERIAL --dir BACKUP_DIR
u30ctl nv preflight --serial SERIAL --confirm-device SERIAL --dir BACKUP_DIR --package EXTRACTED_PACKAGE
```

预检将读取真机并可能上传临时检查脚本。正式写入需要在交互终端中将最后一个命令的 preflight 改成 install。程序会验证 19 个校准分区、9 个启动链分区、GPT、备份与实机、内核与根文件系统哈希。手工输入设备序列号后会重新校验，再调用仓内平台安装器，保留安装器自身的确认。刷写可能导致数据丢失，请勿用其他设备的 NV 文件。

## 维护和运行边界

- 面板业务与定时任务无需 Python。系统认证用 perl-base 调用系统 crypt，口令和散列通过标准输入传递。保留 chpasswd、systemd、mu300-api、AT 代理、lpac、Mihomo、ADB 与芯片平台安装器。不卸载 Ubuntu 自带软件。旧 Python 源码、安装器和测试用于旧版本恢复及兼容验证。
- `standalone/go-runtime` 提供已编译的管理程序、systemd 服务与哈希清单。内嵌资源仅来自 web。设备 /opt/u30air-webui/vpn_overlay.json 独立保存，不随构建复制。通信程序位于 device-runtime/opt-mu300/bin，匹配源代码和许可见 [IMS 模块](../optional/mu300-ims-go/README.md)。
- PC 的 SSH 依赖由 go.mod、go.sum 与 vendor 固定。包含 golang.org/x/crypto v0.61.0 和 golang.org/x/sys v0.51.0 的构建源码、LICENSE、PATENTS。IMS 依赖由仓内 [离线代理](offline-deps/go/README.md) 提供。生产构建不会从上游源码仓拉取代码。
- 发行校验固定使用 Go 1.27.5。Linux 上运行 `sh standalone/check_go.sh`，脚本从空模块缓存开始，使用仓内依赖执行静态检查和测试，重新构建 ARM64 面板与 IMS，并与发行文件逐字节比对。面板维护者用 `CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go -C u30air-webui build -trimpath -buildvcs=false -ldflags="-s -w" -o ../standalone/go-runtime/u30air-panel .` 重新构建。替换发行文件后须重新核对 checksums.json、设备清单和源码版本。勿在目标设备上编译。
