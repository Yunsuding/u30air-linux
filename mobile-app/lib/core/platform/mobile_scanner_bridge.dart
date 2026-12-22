import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';

import 'platform_adapters.dart';

/// Single isolated module importing `package:mobile_scanner`.
/// Injected only by Android/iOS `main.dart` via `qrScannerBridgeProvider` override,
/// keeping eSIM UI/controllers completely free of this dependency on HarmonyOS NEXT.
class MobileScannerQrBridge implements QrScannerBridge {
  const MobileScannerQrBridge({required this.navigatorKey});

  final GlobalKey<NavigatorState> navigatorKey;

  @override
  bool get isSupported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  @override
  Future<String?> scanLpaCode() async {
    if (!isSupported) {
      return null;
    }
    final nav = navigatorKey.currentState;
    if (nav == null) {
      return null;
    }
    return nav.push<String?>(
      MaterialPageRoute<String?>(
        fullscreenDialog: true,
        builder: (_) => const _QrScannerPage(),
      ),
    );
  }
}

class _QrScannerPage extends StatefulWidget {
  const _QrScannerPage();

  @override
  State<_QrScannerPage> createState() => _QrScannerPageState();
}

class _QrScannerPageState extends State<_QrScannerPage> {
  final MobileScannerController _controller = MobileScannerController(
    detectionSpeed: DetectionSpeed.normal,
    formats: const [BarcodeFormat.qrCode],
  );
  bool _completed = false;
  bool _confirmDialogOpen = false;
  final Map<String, DateTime> _rejectedCooldowns = {};

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  bool _isActiveRoute() =>
      mounted && (ModalRoute.of(context)?.isCurrent ?? false);

  void _finish(String? value) {
    if (_completed || !_isActiveRoute()) {
      return;
    }
    _completed = true;
    Navigator.of(context).pop(value);
  }

  bool _looksLikeLpa(String raw) {
    final trimmed = raw.trim();
    return trimmed.toUpperCase().startsWith('LPA:1\$') ||
        trimmed.startsWith('1\$');
  }

  Future<void> _handleDetect(BarcodeCapture capture) async {
    if (_completed || _confirmDialogOpen || !_isActiveRoute()) {
      return;
    }
    final now = DateTime.now();
    _rejectedCooldowns.removeWhere(
      (_, at) => now.difference(at) >= const Duration(seconds: 3),
    );
    final nonEmpty = <String>[];
    for (final barcode in capture.barcodes) {
      final raw = barcode.rawValue?.trim() ?? '';
      if (raw.isEmpty) continue;
      if (_looksLikeLpa(raw)) {
        _finish(raw);
        return;
      }
      nonEmpty.add(raw);
    }
    String? candidate;
    for (final raw in nonEmpty) {
      if (!_rejectedCooldowns.containsKey(raw)) {
        candidate = raw;
        break;
      }
    }
    if (candidate == null) {
      return;
    }

    _confirmDialogOpen = true;
    final preview = candidate.length > 160
        ? '${candidate.substring(0, 160)}…'
        : candidate;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('非标准 LPA 二维码'),
        content: Text('识别到的内容不以 LPA:1\$ 开头，是否仍填入激活码输入框？\n\n$preview'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('继续扫描'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('仍然使用'),
          ),
        ],
      ),
    );
    _confirmDialogOpen = false;
    if (!_isActiveRoute()) {
      return;
    }
    if (accepted == true) {
      _finish(candidate);
    } else {
      _rejectedCooldowns[candidate] = DateTime.now();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('扫描 eSIM 二维码'),
        leading: IconButton(
          tooltip: '关闭扫码',
          icon: const Icon(Icons.close_rounded),
          onPressed: () => _finish(null),
        ),
        actions: [
          ValueListenableBuilder<MobileScannerState>(
            valueListenable: _controller,
            builder: (ctx, state, _) {
              final ready = state.isInitialized &&
                  state.isRunning &&
                  state.error == null;
              final torchOn = state.torchState == TorchState.on;
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: torchOn ? '关闭闪光灯' : '开启闪光灯',
                    icon: Icon(
                      torchOn
                          ? Icons.flash_on_rounded
                          : Icons.flash_off_rounded,
                      color: torchOn ? const Color(0xFFFBBF24) : Colors.white,
                    ),
                    onPressed: (!ready ||
                            state.torchState == TorchState.unavailable)
                        ? null
                        : _controller.toggleTorch,
                  ),
                  IconButton(
                    tooltip: '切换摄像头',
                    icon: const Icon(Icons.cameraswitch_outlined),
                    onPressed: ready ? _controller.switchCamera : null,
                  ),
                ],
              );
            },
          ),
        ],
      ),
      body: Stack(
        fit: StackFit.expand,
        children: [
          MobileScanner(
            controller: _controller,
            onDetect: _handleDetect,
            errorBuilder: (ctx, error, _) {
              final isPermission =
                  error.errorCode == MobileScannerErrorCode.permissionDenied;
              return Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.no_photography_outlined,
                        color: Color(0xFFFB7185),
                        size: 48,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        isPermission
                            ? '未获得相机权限'
                            : '相机启动失败（${error.errorCode.name}）',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        isPermission
                            ? '请在系统设置中允许 U30Air Linux 访问相机，或返回后粘贴 LPA 激活码。'
                            : (error.errorDetails?.message ??
                                '请检查相机是否被其他应用占用，或返回手动粘贴激活码。'),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 13,
                        ),
                      ),
                      const SizedBox(height: 16),
                      OutlinedButton(
                        style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.white,
                        ),
                        onPressed: () => _finish(null),
                        child: const Text('返回手动输入'),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          IgnorePointer(
            child: Center(
              child: Container(
                width: 240,
                height: 240,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: const Color(0xFF22D3EE),
                    width: 2.5,
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            left: 24,
            right: 24,
            bottom: 40,
            child: IgnorePointer(
              child: Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.65),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: const Text(
                  '将运营商 eSIM 二维码（LPA:1\$...）置于框内\n全程本机离线解码，不上传任何第三方服务器',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: Colors.white, fontSize: 12),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
