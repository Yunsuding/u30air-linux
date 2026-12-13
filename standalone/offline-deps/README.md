# 离线依赖与更新边界

设备管理面板和 IMS 服务随包提供 ARM64 程序。电脑端 [u30ctl](../GO.md) 使用 [vendor](../u30ctl/vendor/) 中的 SSH 依赖，在完整仓库中用 Go 构建即可。IMS 构建使用本目录的 [Go 离线代理](go/README.md)。源码、版本和许可证随仓库存储，更新时需重新核对锁文件与校验值。

## 刷机和旧版工具的 Python 依赖

下面的 wheel 用于 Windows 平台刷机、旧版 SSH 工具和兼容测试。日常通过 `u30ctl` 更新面板无需安装这些包。每个 wheel 保留 PyPI 原始内容及其内置许可证。

| 电脑环境 | python 下的目录 | 用途 |
| --- | --- | --- |
| Windows x64，CPython 3.12 | win_amd64-cp312 | SSH、Windows 刷机压缩 |
| Windows x64，CPython 3.8 | win_amd64-cp38 | 旧电脑兼容，推荐迁移到 3.12 |
| Linux x86_64，CPython 3.12，glibc ≥ 2.28 | linux-x86_64-cp312 | SSH |
| macOS Apple Silicon，CPython 3.12 | macos-arm64-cp312 | SSH |

先激活匹配的 Python 虚拟环境，从仓库根目录执行。下面是 Windows 3.12 示例，其他平台同时替换命令中的两处目录。

~~~sh
python -m pip install --no-index --require-hashes --find-links standalone/offline-deps/python/win_amd64-cp312 -r standalone/offline-deps/python/win_amd64-cp312/requirements.lock
~~~

刷机需要 ADB。Windows 平台安装器使用 Python 的 `lz4` 模块，macOS 和 Linux 使用 `python3` 与 `lz4` 命令。开发检查另需本机 Go 工具链、Node.js 和 POSIX Shell。其他平台可在准备机用 `pip download --only-binary=:all: -r requirements.txt` 另备文件，校验后带到目标电脑。

## 发行包与业务连接

- 大镜像及 VPN 引擎保存在本项目 [固定 Release](https://github.com/Yunsuding/u30air-linux/releases/tag/baseline-v2026.10.27.2)，[清单](../bundle-manifest.json) 锁定字节数和 SHA-256。下载后可断网校验，失败停止。安装用本仓库脚本和解压出的本地数据，避免启动 ZIP 中的旧安装器。
- 首装 Ubuntu 叠加本仓库的更新策略，第二阶段安装离线 VPN。原生定时检查和缺引擎处理不会自动回到上游。上游修复先在维护电脑按提交审阅，再移植和测试。
- 订阅、推送、转写、运营商注册、出口探测是配置或操作触发的联网功能。手动检查或更新 Mihomo 与地理库仍使用对应发布方的 API。离线包已包含基线引擎与数据库，安装及正常启动无需在线更新。
- 未包含运营商数据、个人设备分区、密钥、登录会话或账号配置。不要把设备导出物复制到本目录。
