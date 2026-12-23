import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/app_build_info.dart';
import '../../core/platform/platform_adapters.dart';
import 'update_controller.dart';
import 'update_models.dart';

Future<void> showAppUpdateSheet(BuildContext context, WidgetRef ref) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (_) => const _AppUpdateSheet(),
  );
}

class _AppUpdateSheet extends ConsumerStatefulWidget {
  const _AppUpdateSheet();

  @override
  ConsumerState<_AppUpdateSheet> createState() => _AppUpdateSheetState();
}

class _AppUpdateSheetState extends ConsumerState<_AppUpdateSheet> {
  final TextEditingController _urlCtrl = TextEditingController();
  bool _showSourceSettings = false;
  bool _urlDirty = false;

  @override
  void initState() {
    super.initState();
    Future.microtask(() async {
      if (!mounted) return;
      final ctrl = ref.read(appUpdateProvider.notifier);
      await ctrl.initialize();
      if (!mounted) return;
      final st = ref.read(appUpdateProvider);
      if (!_urlDirty) {
        _urlCtrl.text = st.customManifestUrl;
      }
      if (st.phase == AppUpdatePhase.idle && st.effectiveManifestUrl.isNotEmpty) {
        await ctrl.checkForUpdates(silent: false);
      }
    });
  }

  @override
  void dispose() {
    _urlCtrl.dispose();
    super.dispose();
  }

  Future<void> _copyText(String value, String label) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已复制$label')),
    );
  }

  Future<void> _openUrl(String rawUrl) async {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme.toLowerCase() != 'https' || uri.host.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无效的 HTTPS 下载链接')),
      );
      return;
    }
    final ok = await ref.read(externalBrowserBridgeProvider).openUrl(uri);
    if (!mounted || ok) return;
    await Clipboard.setData(ClipboardData(text: rawUrl.trim()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('无法唤起浏览器，已自动复制链接')),
    );
  }

  Future<void> _openOhosEnterpriseUpdate(
    String enterpriseManifestUrl,
    String? installPageUrl,
    String fallbackUrl,
  ) async {
    final entUri = Uri.tryParse(enterpriseManifestUrl.trim());
    final browser = ref.read(externalBrowserBridgeProvider);
    if (entUri != null &&
        entUri.scheme.toLowerCase() == 'https' &&
        entUri.host.isNotEmpty) {
      final launched = await browser.openOhosEnterpriseManifest(entUri);
      if (!mounted || launched) return;
    }
    if (installPageUrl != null && installPageUrl.isNotEmpty) {
      final pageUri = Uri.tryParse(installPageUrl.trim());
      if (pageUri != null &&
          pageUri.scheme.toLowerCase() == 'https' &&
          pageUri.host.isNotEmpty) {
        final opened = await browser.openUrl(pageUri);
        if (!mounted || opened) return;
      }
    }
    if (!mounted) return;
    final copyTarget = (installPageUrl != null && installPageUrl.isNotEmpty)
        ? installPageUrl
        : fallbackUrl;
    await Clipboard.setData(ClipboardData(text: copyTarget.trim()));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('未能直接拉起安装器，已复制安装链接')),
    );
  }

  Future<void> _saveSourceUrl() async {
    final res = await ref
        .read(appUpdateProvider.notifier)
        .setManifestUrl(_urlCtrl.text);
    if (!mounted) return;
    if (res.ok) {
      _urlDirty = false;
    }
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(res.message)),
    );
  }

  Widget _buildVersionCard(BuildContext context, AppUpdateState st) {
    final scheme = Theme.of(context).colorScheme;
    final m = st.manifest;
    final badgeColor = st.hasUpdate
        ? const Color(0xFF06B6D4)
        : (st.phase == AppUpdatePhase.error
            ? const Color(0xFFFB7185)
            : const Color(0xFF10B981));
    final badgeText = st.phase == AppUpdatePhase.checking
        ? '检查中'
        : (st.hasUpdate
            ? (st.isForcedUpdate ? '建议立即升级' : '发现新版本')
            : (st.phase == AppUpdatePhase.upToDate ? '已是最新' : '待检查'));

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.45),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: badgeColor.withValues(alpha: st.hasUpdate ? 0.55 : 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.system_update_rounded, color: Color(0xFF06B6D4)),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  st.hasUpdate && m != null
                      ? '${st.displayCurrentVersion}  →  ${m.displayVersion}'
                      : '当前版本 ${st.displayCurrentVersion}',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.16),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  badgeText,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: badgeColor,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            m != null
                ? '当前 Build ${st.currentBuild} · 远端 Build ${m.buildNumber}'
                    '${m.publishedAt.isNotEmpty ? ' · ${m.publishedAt}' : ''}'
                : '当前 Build ${st.currentBuild}',
            style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
          ),
          if (st.statusMessage != null && st.statusMessage!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              st.statusMessage!,
              style: TextStyle(fontSize: 12, color: scheme.onSurface),
            ),
          ],
          if (st.errorMessage != null && st.errorMessage!.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              st.errorMessage!,
              style: const TextStyle(fontSize: 12, color: Color(0xFFFB7185)),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildPlatformActions(BuildContext context, AppUpdateState st) {
    final m = st.manifest;
    if (m == null || !st.hasUpdate) return const SizedBox.shrink();
    final ctrl = ref.read(appUpdateProvider.notifier);
    final art = st.selectedArtifact;
    final scheme = Theme.of(context).colorScheme;

    if (st.platformKind == UpdatePlatformKind.android) {
      final downloading = st.phase == AppUpdatePhase.downloading ||
          st.phase == AppUpdatePhase.verifying;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (art == null)
            const Text(
              '未在更新清单中找到适配当前设备架构的 APK。',
              style: TextStyle(fontSize: 12, color: Color(0xFFFB7185)),
            )
          else ...[
            Text(
              '匹配架构：${art.abi ?? 'universal'} · 大小：${formatUpdateSize(art.sizeBytes)} · SHA-256：${art.shortSha256}…',
              style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            if (downloading) ...[
              LinearProgressIndicator(value: st.downloadProgress),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Expanded(
                    child: Text(
                      st.phase == AppUpdatePhase.verifying
                          ? '正在校验 SHA-256…'
                          : '${formatUpdateSize(st.receivedBytes)} / ${formatUpdateSize(st.totalBytes)}',
                      style: TextStyle(fontSize: 11.5, color: scheme.onSurfaceVariant),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  TextButton(
                    onPressed: ctrl.cancelDownload,
                    child: const Text('取消'),
                  ),
                ],
              ),
            ] else if (st.phase == AppUpdatePhase.needPermission) ...[
              FilledButton.icon(
                onPressed: ctrl.openInstallPermissionSettings,
                icon: const Icon(Icons.security_rounded, size: 18),
                label: const Text('前往开启“安装未知应用”权限'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: ctrl.installDownloadedApk,
                icon: const Icon(Icons.install_mobile_rounded, size: 18),
                label: const Text('已授权，继续安装'),
              ),
            ] else ...[
              FilledButton.icon(
                onPressed: st.downloadedApkPath != null
                    ? ctrl.installDownloadedApk
                    : ctrl.downloadAndInstallAndroid,
                icon: Icon(
                  st.downloadedApkPath != null
                      ? Icons.install_mobile_rounded
                      : Icons.download_rounded,
                  size: 18,
                ),
                label: Text(
                  st.downloadedApkPath != null
                      ? '立即安装已下载安装包'
                      : '下载并安装（${art.abi ?? 'APK'} · ${formatUpdateSize(art.sizeBytes)}）',
                ),
              ),
            ],
            const SizedBox(height: 6),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                TextButton.icon(
                  onPressed: () => _copyText(art.url, ' APK 下载链接'),
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('复制链接'),
                ),
                TextButton.icon(
                  onPressed: () => _openUrl(art.url),
                  icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                  label: const Text('浏览器下载'),
                ),
                if (st.downloadedApkPath != null)
                  TextButton.icon(
                    onPressed: ctrl.clearDownloadCache,
                    icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                    label: const Text('清理缓存'),
                  ),
              ],
            ),
          ],
        ],
      );
    }

    if (st.platformKind == UpdatePlatformKind.ios) {
      final sidestore = m.iosSidestoreSourceUrl;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFF06B6D4).withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              art != null
                  ? 'iOS 受系统签名限制不支持应用内自装。包大小 ${formatUpdateSize(art.sizeBytes)}（SHA-256: ${art.shortSha256}…），可复制链接用 Sideloadly 重签，或使用 SideStore 源刷新升级。'
                  : 'iOS 受系统签名限制不支持应用内自装，当前清单尚未包含 iOS IPA 产物。',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          if (art != null) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.icon(
                  onPressed: () => _openUrl(art.url),
                  icon: const Icon(Icons.open_in_browser_rounded, size: 18),
                  label: const Text('浏览器下载 IPA'),
                ),
                OutlinedButton.icon(
                  onPressed: () => _copyText(art.url, ' IPA 下载链接'),
                  icon: const Icon(Icons.copy_rounded, size: 16),
                  label: const Text('复制 IPA 链接'),
                ),
                if (sidestore != null && sidestore.isNotEmpty)
                  OutlinedButton.icon(
                    onPressed: () => _copyText(sidestore, ' SideStore 源地址'),
                    icon: const Icon(Icons.rss_feed_rounded, size: 16),
                    label: const Text('复制 SideStore 源'),
                  ),
              ],
            ),
          ],
        ],
      );
    }

    if (st.platformKind == UpdatePlatformKind.ohos) {
      final manifestUri = validateUpdateManifestUrl(st.effectiveManifestUrl);
      final rawEntUrl = m.ohosEnterpriseManifestUrl;
      final entUrl = (manifestUri != null &&
              rawEntUrl != null &&
              buildOhosEnterpriseDeepLink(
                    manifestUri: manifestUri,
                    enterpriseManifestUrl: rawEntUrl,
                  ) !=
                  null)
          ? rawEntUrl
          : null;
      final rawInstallPage = m.ohosInstallPageUrl;
      final installPageUrl = (manifestUri != null &&
              rawInstallPage != null &&
              isSafeArtifactUrl(manifestUri, rawInstallPage))
          ? rawInstallPage
          : null;

      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: const Color(0xFF06B6D4).withValues(alpha: 0.10),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Text(
              art != null
                  ? (entUrl != null
                      ? '支持鸿蒙企业/指定设备在线覆盖安装，无需电脑且保留本地配置与数据。包大小 ${formatUpdateSize(art.sizeBytes)}（SHA-256: ${art.shortSha256}…）。'
                      : '鸿蒙调试签名 HAP 需通过电脑无线调试 `hdc install -r` 覆盖安装。包大小 ${formatUpdateSize(art.sizeBytes)}（SHA-256: ${art.shortSha256}…）。')
                  : '当前清单尚未包含鸿蒙 HAP 产物。',
              style: const TextStyle(fontSize: 12),
            ),
          ),
          if (art != null) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                if (entUrl != null) ...[
                  FilledButton.icon(
                    onPressed: () => _openOhosEnterpriseUpdate(
                      entUrl,
                      installPageUrl,
                      art.url,
                    ),
                    icon: const Icon(Icons.system_update_rounded, size: 18),
                    label: const Text('立即在线安装更新'),
                  ),
                  if (installPageUrl != null)
                    OutlinedButton.icon(
                      onPressed: () => _openUrl(installPageUrl),
                      icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                      label: const Text('浏览器安装页'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () => _copyText(art.url, ' HAP 下载链接'),
                    icon: const Icon(Icons.copy_rounded, size: 16),
                    label: const Text('复制 HAP 链接'),
                  ),
                ] else ...[
                  FilledButton.icon(
                    onPressed: () => _copyText(art.url, ' HAP 下载链接'),
                    icon: const Icon(Icons.copy_rounded, size: 18),
                    label: const Text('复制 HAP 链接'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _openUrl(art.url),
                    icon: const Icon(Icons.open_in_browser_rounded, size: 16),
                    label: const Text('浏览器打开'),
                  ),
                ],
              ],
            ),
          ],
        ],
      );
    }

    return const SizedBox.shrink();
  }

  @override
  Widget build(BuildContext context) {
    final st = ref.watch(appUpdateProvider);
    final ctrl = ref.read(appUpdateProvider.notifier);
    final scheme = Theme.of(context).colorScheme;
    final m = st.manifest;

    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 18,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const Text(
              '应用更新',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 12),
            _buildVersionCard(context, st),
            if (m != null && m.releaseNotes.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(
                st.hasUpdate ? '新版本更新内容' : '当前版本更新日志',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: scheme.primary,
                ),
              ),
              const SizedBox(height: 6),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Text(
                  m.releaseNotes,
                  style: const TextStyle(fontSize: 12.5, height: 1.45),
                ),
              ),
            ],
            if (st.hasUpdate) ...[
              const SizedBox(height: 14),
              _buildPlatformActions(context, st),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              children: [
                OutlinedButton.icon(
                  onPressed: (st.phase == AppUpdatePhase.checking ||
                          st.phase == AppUpdatePhase.downloading ||
                          st.phase == AppUpdatePhase.verifying)
                      ? null
                      : () => ctrl.checkForUpdates(silent: false),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('重新检查'),
                ),
                if (st.hasUpdate && !st.isForcedUpdate)
                  TextButton(
                    onPressed: () async {
                      await ctrl.ignoreAvailableUpdate();
                      if (context.mounted) Navigator.pop(context);
                    },
                    child: const Text('忽略此版本'),
                  ),
              ],
            ),
            const Divider(height: 22),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启动时静默检查更新', style: TextStyle(fontSize: 13.5)),
              subtitle: const Text(
                '仅读取更新清单 JSON，不自动下载安装包',
                style: TextStyle(fontSize: 11.5),
              ),
              value: st.autoCheckEnabled,
              onChanged: ctrl.setAutoCheckEnabled,
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () =>
                    setState(() => _showSourceSettings = !_showSourceSettings),
                icon: Icon(
                  _showSourceSettings
                      ? Icons.expand_less_rounded
                      : Icons.tune_rounded,
                  size: 18,
                ),
                label: Text(_showSourceSettings ? '收起更新源设置' : '自定义更新源'),
              ),
            ),
            if (_showSourceSettings) ...[
              const SizedBox(height: 6),
              TextField(
                controller: _urlCtrl,
                keyboardType: TextInputType.url,
                onChanged: (_) => _urlDirty = true,
                decoration: InputDecoration(
                  labelText: '更新清单地址（HTTPS manifest.json）',
                  hintText: AppBuildInfo.defaultUpdateManifestUrl.isNotEmpty
                      ? '留空使用内置默认更新源'
                      : '留空则保持完全离线不检查',
                  border: const OutlineInputBorder(),
                  isDense: true,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  FilledButton.tonal(
                    onPressed: _saveSourceUrl,
                    child: const Text('保存更新源'),
                  ),
                  if (st.isUsingCustomUrl)
                    TextButton(
                      onPressed: () async {
                        await ctrl.resetManifestUrl();
                        if (!mounted) return;
                        _urlCtrl.clear();
                        _urlDirty = false;
                      },
                      child: const Text('恢复默认'),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}
