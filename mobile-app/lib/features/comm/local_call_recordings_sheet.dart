import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/platform/platform_adapters.dart';
import 'phase4d_models.dart';
import 'local_call_recorder.dart';
import 'phase4d_backend/recording_player_controller.dart';

Future<void> showLocalCallRecordingsSheet(BuildContext context) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final playerCtrl = container.read(recordingPlayerProvider.notifier);
  try {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      showDragHandle: true,
      builder: (_) => const _LocalCallRecordingsSheet(),
    );
  } finally {
    unawaited(playerCtrl.stopAndCleanup());
  }
}

class _LocalCallRecordingsSheet extends ConsumerStatefulWidget {
  const _LocalCallRecordingsSheet();

  @override
  ConsumerState<_LocalCallRecordingsSheet> createState() =>
      _LocalCallRecordingsSheetState();
}

class _LocalCallRecordingsSheetState
    extends ConsumerState<_LocalCallRecordingsSheet> {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted) ref.read(localCallRecorderProvider.notifier).refreshIndex();
    });
  }

  String _formatSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / 1024).toStringAsFixed(0)} KB';
  }

  String _formatTime(String iso) {
    final dt = DateTime.tryParse(iso)?.toLocal();
    if (dt == null) return iso;
    String p(int v) => v.toString().padLeft(2, '0');
    return '${p(dt.month)}-${p(dt.day)} ${p(dt.hour)}:${p(dt.minute)}';
  }

  Future<void> _confirmDelete(LocalCallRecordingMeta item) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除本地录音'),
        content: Text('确定删除与「${item.peer}」的本地通话录音？此操作不可撤销。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final player = ref.read(recordingPlayerProvider);
    if (player.messageId == 'local:${item.id}') {
      await ref.read(recordingPlayerProvider.notifier).stopAndCleanup();
    }
    await ref.read(localCallRecorderProvider.notifier).deleteRecording(item.id);
  }

  Future<void> _confirmClearAll() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空全部本地录音'),
        content: const Text('将删除本机保存的全部 VoWiFi 通话录音（不影响路由器服务端短信/语音验证码记录）。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFFEF4444)),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('全部清空'),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    await ref.read(recordingPlayerProvider.notifier).stopAndCleanup();
    await ref.read(localCallRecorderProvider.notifier).clearAllRecordings();
  }

  @override
  Widget build(BuildContext context) {
    final rec = ref.watch(localCallRecorderProvider);
    final player = ref.watch(recordingPlayerProvider);
    final playerCtrl = ref.read(recordingPlayerProvider.notifier);

    return ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * 0.72,
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.graphic_eq_rounded, color: Color(0xFF06B6D4), size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '本地通话录音（${rec.items.length}/$kMaxSavedCallRecordings）',
                    style: const TextStyle(fontSize: 15, fontWeight: FontWeight.bold),
                  ),
                ),
                if (rec.items.isNotEmpty)
                  TextButton(
                    onPressed: _confirmClearAll,
                    child: const Text('清空', style: TextStyle(color: Color(0xFFFB7185))),
                  ),
              ],
            ),
            Text(
              '仅保存在本机应用私有目录，不占用路由器 3.9GB 磁盘空间。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (player.error != null && player.error!.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                player.error!,
                style: const TextStyle(fontSize: 11, color: Color(0xFFFB7185)),
              ),
            ],
            const SizedBox(height: 10),
            if (rec.items.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 32),
                child: Center(
                  child: Text(
                    '暂无本地通话录音\n接通 VoWiFi 手机语音后，点击静音旁的「录音」即可录制。',
                    textAlign: TextAlign.center,
                    style: TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                  ),
                ),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: rec.items.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 6),
                  itemBuilder: (ctx, i) {
                    final item = rec.items[i];
                    final activeHere = player.messageId == 'local:${item.id}';
                    final playing = activeHere &&
                        player.phase == RecordingPlaybackPhase.playing;
                    final durMs = activeHere && player.durationMs > 0
                        ? player.durationMs
                        : item.durationSec * 1000;
                    final posMs = activeHere ? player.positionMs : 0;
                    return Card(
                      margin: EdgeInsets.zero,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(10, 8, 6, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                IconButton(
                                  tooltip: playing ? '暂停' : '播放',
                                  onPressed: player.blockedByCall
                                      ? null
                                      : () async {
                                          final r = await playerCtrl
                                              .togglePlayLocalFile(
                                            recordingId: item.id,
                                            filePath: item.filePath,
                                          );
                                          if (!mounted || r.ok) return;
                                          ScaffoldMessenger.of(this.context)
                                              .showSnackBar(
                                            SnackBar(content: Text(r.message)),
                                          );
                                        },
                                  icon: Icon(
                                    playing
                                        ? Icons.pause_circle_filled_rounded
                                        : Icons.play_circle_fill_rounded,
                                    color: const Color(0xFF10B981),
                                    size: 30,
                                  ),
                                ),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.peer,
                                        style: const TextStyle(
                                          fontWeight: FontWeight.w600,
                                          fontSize: 13.5,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                      Text(
                                        [
                                          if (item.lineLabel.isNotEmpty)
                                            item.lineLabel,
                                          _formatTime(item.createdAtIso),
                                          formatCallDuration(item.durationSec),
                                          _formatSize(item.sizeBytes),
                                        ].join(' · '),
                                        style: Theme.of(context).textTheme.bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                                IconButton(
                                  tooltip: '分享导出',
                                  onPressed: () async {
                                    final shareBridge =
                                        ref.read(fileShareBridgeProvider);
                                    final ok = await shareBridge.shareFile(
                                      filePath: item.filePath,
                                      mimeType: 'audio/wav',
                                      title: '分享通话录音 - ${item.peer}',
                                    );
                                    if (!mounted || ok) return;
                                    await Clipboard.setData(
                                      ClipboardData(text: item.filePath),
                                    );
                                    if (!mounted) return;
                                    ScaffoldMessenger.of(this.context)
                                        .showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          '当前平台不支持直接分享音频，已复制录音文件路径',
                                        ),
                                      ),
                                    );
                                  },
                                  icon: const Icon(
                                    Icons.ios_share_rounded,
                                    size: 18,
                                    color: Color(0xFF06B6D4),
                                  ),
                                ),
                                IconButton(
                                  tooltip: '删除录音',
                                  onPressed: () => _confirmDelete(item),
                                  icon: const Icon(
                                    Icons.delete_outline_rounded,
                                    size: 19,
                                    color: Color(0xFFFB7185),
                                  ),
                                ),
                              ],
                            ),
                            if (activeHere && durMs > 0)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(12, 0, 12, 4),
                                child: LinearProgressIndicator(
                                  value: (posMs / durMs).clamp(0.0, 1.0),
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
