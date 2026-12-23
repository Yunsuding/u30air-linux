# 纯血鸿蒙 NEXT 7.0 (`ohos`) 适配与构建指南

纯血鸿蒙 NEXT 不兼容 Android `.apk`，因此 `mobile-app/` 通过 **独立入口（`lib/main_ohos.dart`）+ 共享无插件应用根（`lib/app/u30air_app.dart`）+ 独立 ArkTS 插件** 实现真编译期隔离，保持 Android / iOS 现网行为完全不变。

---

## 1. 已就绪的 Dart 接缝与 ArkTS 原生模板

- **鸿蒙专用入口**：[main_ohos.dart](../lib/main_ohos.dart)（与 Android/iOS 的 [main.dart](../lib/main.dart) 共享 [u30air_app.dart](../lib/app/u30air_app.dart)，**完全不 import** `mobile_scanner_bridge.dart`；注：`pubspec.yaml` 仍声明该依赖，若 OpenHarmony 构建工具拒绝拉取不支持平台的插件，需在鸿蒙分支中另行移除或做条件依赖覆盖）。
- **Dart 扫码适配器**：[ohos_qr_scanner_bridge.dart](../lib/core/platform/ohos_qr_scanner_bridge.dart)
  - 经 `MethodChannel('io.u30air/qr_scanner')` 调用 `scanLpaCode`，返回去空白后的激活码或 `null`；插件缺失/异常/取消时静默返回 `null` 且绝不记录二维码原文。
- **ArkTS 原生插件模板**：
  - [QrScannerBridgePlugin.ets](../tool/native/ohos/QrScannerBridgePlugin.ets)（`@kit.ScanKit`，支持单飞锁防连点与取消码映射）
  - [VoiceAudioBridgePlugin.ets](../tool/native/ohos/VoiceAudioBridgePlugin.ets)（`@kit.AudioKit` 双向语音采集/播放 + 路由监听 + `io.u30air/external_browser` 仅放行 `http`/`https`）
- **安全凭证存储（HUKS）**：
  - [platform_adapters.dart](../lib/core/platform/platform_adapters.dart) 已预留 `SecureVault` 接口；在鸿蒙工程内建议接入社区适配 `ohos` 的 `flutter_secure_storage` 分支或自建 `@kit.UniversalKeystoreKit`（HUKS）加密存储插件。

---

## 2. 工具链准备（需安装 DevEco Studio / OpenHarmony SIG Flutter）

1. 安装 **DevEco Studio（含 HarmonyOS NEXT 7.0 SDK、`ohpm`、`hvigorw`、`hdc`）**。
2. 安装 **OpenHarmony SIG 维护的 Flutter SDK（`flutter_flutter`）** 并配置 `PATH` 与 `OHOS_BASE_SDK_HOME`。
3. 确认环境变量与真机连接：
   ```bash
   flutter doctor -v
   hdc list targets
   ```

> **实编验证基线与避坑提示**：
> - 已在 **DevEco Studio `26.0.1`（HarmonyOS SDK API 26）+ `flutter_flutter` 标签 `3.44.9+ohos-1.0.0`** 上完成无签名 `.hap` 零错误编译验证。若使用 `git clone --depth 1` 浅克隆分支导致版本号显示 `0.0.0-unknown`，请 `git fetch --tags --depth 1` 并切换至正式发布标签（如 `3.44.9+ohos-1.0.0`），否则 `pub get` 无法解析 `flutter_secure_storage_ohos`。
> - **Windows 跨盘符注意**：构建目录与 `PUB_CACHE` 必须位于同一盘符，否则 `hvigorw` 会因无法计算相对 `srcPath` 而报错（临时设置 `PUB_CACHE` 到项目同盘目录即可）。
> - 构建前若在隔离目录移除了 `mobile_scanner`，请同时接入 `flutter_secure_storage_ohos` 作为安全存储联邦实现；使用 `flutter_flutter` 3.44+ 时 `flutter analyze` 会提示旧版 `DropdownButtonFormField.value` 弃用（`info` 级别），为保持与 Android/iOS Flutter 3.29.3 兼容可暂不修改。

---

## 3. 生成 `ohos/` 工程并构建 `.hap`

```bash
cd mobile-app
flutter create --platforms=ohos --org io.u30air --project-name u30air_app .
# 1. 将 tool/native/ohos/*.ets 拷入 ohos/entry/src/main/ets/plugins/
# 2. 在 EntryAbility.ets configureFlutterEngine 中注册两个插件并注入 this.context
# 3. 在 ohos/entry/src/main/module.json5 添加以下权限声明：
#    - ohos.permission.INTERNET
#    - ohos.permission.MICROPHONE (reason: VoWiFi 实时双向语音通话)
#    - ohos.permission.CAMERA     (reason: 扫描 eSIM 二维码激活码)
flutter pub get
flutter build hap --release -t lib/main_ohos.dart
```

---

## 4. 真机验收清单与注意事项

- 在 DevEco Studio 配置调试/自签证书签名后，用 `hdc install <signed.hap>` 安装到华为纯血鸿蒙 NEXT 7.0 真机。
- 实测重点：
  1. 配置中心连接 U30 Air `:8443` HTTPS（证书钉扎或公信域名 HTTPS）与 Bearer Token 持久化重启保留。
  2. `@kit.ScanKit` 扫 `LPA:1$...` 二维码回传与取消操作。
  3. `@kit.AudioKit` 8kHz / 16kHz 双向通话、硬件回声消除（AEC）、听筒/免提/蓝牙路由切换（当前模板 `applyRoute` 为保守校验骨架，若 SDK 版本提供 `setCommunicationDevice` / `selectOutputDevice` 需在真机联调时补齐切换调用并确认路由回读）。
  4. 外部浏览器仅放行 `http`/`https`，拦截 `file:` / `javascript:` / 自定义 Scheme。

---

## 5. GitHub Release 未签名 `.hap` 自签安装步骤

公开仓库与 GitHub Release **仅提供未签名包 `u30air-v<version>-ohos-unsigned.hap`**（不包含任何私有或企业签名证书）。下载后需自行签名方可安装到 HarmonyOS NEXT 真机：

### 方式一：命令行自签（推荐，使用 DevEco Studio 自带 `hap-sign-tool.jar`）
1. 在华为开发者联盟 / AppGallery Connect 创建自己的应用与证书（个人实名调试证书有效期 1 年，或企业账号「指定设备发布」证书有效期 3 年），添加目标手机 UDID，获取 `.p12`、`.cer`、`.p7b`。
2. 执行签名并安装（注意替换为你自己的路径与密码）：
   ```bash
   java -jar "<DEVECO_SDK>/default/openharmony/toolchains/lib/hap-sign-tool.jar" sign-app \
     -keyAlias "<your_alias>" -signAlg SHA256withECDSA -mode localSign \
     -appCertFile "<your_cert.cer>" -profileFile "<your_profile.p7b>" \
     -inFile "u30air-v1.2.9-ohos-unsigned.hap" \
     -keystoreFile "<your_keystore.p12>" \
     -outFile "u30air-v1.2.9-ohos-selfsigned.hap" \
     -keyPwd "<key_pwd>" -keystorePwd "<store_pwd>" -signCode 1
   hdc install -r u30air-v1.2.9-ohos-selfsigned.hap
   ```

### 方式二：从源码打开 DevEco Studio 自动签名构建
按上文第 3 节生成 `ohos/` 工程后，在 DevEco Studio 打开 `File -> Project Structure -> Signing Configs` 勾选 `Automatically generate signature`（或手动填入你的发布/内测签名材料），然后执行构建与真机安装。

> 若使用企业账号的「指定设备发布（内部测试）」证书，还可结合 `mobile-app/tool/publish_app_release.py`（通过本地 `.env` 配置 `OHOS_MANIFEST_SIGN_TOOL` 与自有 HTTPS 服务器）启用 App 内 `store://enterprise/manifest` 免电脑一键在线覆盖更新。
