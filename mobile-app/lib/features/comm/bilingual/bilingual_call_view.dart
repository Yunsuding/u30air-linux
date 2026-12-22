import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/platform/platform_adapters.dart';
import '../local_call_recorder_models.dart';
import 'bilingual_call_widgets.dart';
import 'bilingual_models.dart';
import 'bilingual_ptt_bar.dart';
import 'bilingual_speak_models.dart';

/// Active-call simultaneous interpretation panel (Phase 5A + Phase 5B PTT).
class BilingualCallView extends StatefulWidget {
  const BilingualCallView({
    super.key,
    required this.peerLabel,
    required this.bilingualState,
    this.speakState = const BilingualSpeakState(),
    required this.muted,
    required this.recordingHere,
    required this.recordBusy,
    required this.recordElapsedSec,
    required this.route,
    required this.routeError,
    required this.onSelectMode,
    this.onToggleSpeakArmed,
    this.onPttPress,
    this.onPttRelease,
    this.onObservePointerTimeStamp,
    this.onPttCancel,
    this.onPttCancelPointer,
    this.onInterruptSpeak,
    this.onRetrySpeakConnect,
    required this.onOpenSettings,
    required this.onCollapse,
    required this.onStop,
    required this.onToggleMute,
    required this.onToggleRecord,
    required this.onHangup,
    required this.onOpenDtmf,
    required this.onToggleSpeaker,
  });

  final String peerLabel;
  final BilingualState bilingualState;
  final BilingualSpeakState speakState;
  final bool muted;
  final bool recordingHere;
  final bool recordBusy;
  final int recordElapsedSec;
  final AudioRoute route;
  final String? routeError;
  final ValueChanged<BilingualReceiveMode> onSelectMode;
  final VoidCallback? onToggleSpeakArmed;
  final void Function(int pointerId, {int? eventTimeStampMs})? onPttPress;
  final void Function(
    int pointerId, {
    int? eventHeldMs,
    int? eventTimeStampMs,
  })? onPttRelease;
  final ValueChanged<int>? onObservePointerTimeStamp;
  final VoidCallback? onPttCancel;
  final ValueChanged<int>? onPttCancelPointer;
  final VoidCallback? onInterruptSpeak;
  final VoidCallback? onRetrySpeakConnect;
  final VoidCallback onOpenSettings;
  final VoidCallback onCollapse;
  final VoidCallback onStop;
  final VoidCallback? onToggleMute;
  final VoidCallback? onToggleRecord;
  final VoidCallback? onHangup;
  final VoidCallback? onOpenDtmf;
  final VoidCallback? onToggleSpeaker;

  @override
  State<BilingualCallView> createState() => _BilingualCallViewState();
}

class _BilingualCallViewState extends State<BilingualCallView> {
  final ScrollController _scrollCtrl = ScrollController();

  List<BilingualBubble> _mergedBubbles() {
    final all = <BilingualBubble>[
      ...widget.bilingualState.bubbles,
      ...widget.speakState.myBubbles,
    ];
    all.sort((a, b) {
      final t = a.timestampMs.compareTo(b.timestampMs);
      return t != 0 ? t : a.id.compareTo(b.id);
    });
    return all;
  }

  @override
  void didUpdateWidget(covariant BilingualCallView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldLen = oldWidget.bilingualState.bubbles.length +
        oldWidget.speakState.myBubbles.length;
    final newLen =
        widget.bilingualState.bubbles.length + widget.speakState.myBubbles.length;
    if (newLen != oldLen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_scrollCtrl.hasClients) return;
        _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
      });
    }
  }

  @override
  void dispose() {
    _scrollCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final bs = widget.bilingualState;
    final ss = widget.speakState;
    final scheme = Theme.of(context).colorScheme;
    final duckPct = (bs.config.duckingRatio * 100).round();
    final isWhisper = bs.receiveMode == BilingualReceiveMode.whisper;
    final bubbles = _mergedBubbles();
    final statusColor = bs.phase == BilingualConnectionPhase.ready
        ? const Color(0xFF818CF8)
        : (bs.errorKind != null
            ? const Color(0xFFFB7185)
            : const Color(0xFFF59E0B));

    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (e) =>
          widget.onObservePointerTimeStamp?.call(e.timeStamp.inMilliseconds),
      onPointerMove: (e) =>
          widget.onObservePointerTimeStamp?.call(e.timeStamp.inMilliseconds),
      onPointerUp: (e) =>
          widget.onObservePointerTimeStamp?.call(e.timeStamp.inMilliseconds),
      onPointerCancel: (e) =>
          widget.onObservePointerTimeStamp?.call(e.timeStamp.inMilliseconds),
      child: Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 7),
              decoration: BoxDecoration(
                color: const Color(0xFF818CF8).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(12),
                border: Border.all(
                  color: const Color(0xFF818CF8).withValues(alpha: 0.38),
                ),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                widget.peerLabel,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ),
                            if (widget.recordingHere) ...[
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  '● REC ${formatCallDuration(widget.recordElapsedSec)}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w700,
                                    color: Color(0xFFFCA5A5),
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          bs.statusText,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 10.5, color: statusColor),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 4),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 68),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: widget.onOpenSettings,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 3),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(color: scheme.outlineVariant),
                        ),
                        child: Text(
                          bs.config.langPairLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 10.5),
                        ),
                      ),
                    ),
                  ),
                  if (bubbles.isNotEmpty)
                    IconButton(
                      key: const ValueKey('u30_bilingual_copy_summary_btn'),
                      tooltip: '复制双语纪要',
                      visualDensity: VisualDensity.compact,
                      style: IconButton.styleFrom(
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        minimumSize: const Size(24, 24),
                        padding: EdgeInsets.zero,
                      ),
                      onPressed: () async {
                        final text = formatBilingualTranscriptSummary(
                          peerLabel: widget.peerLabel,
                          bubbles: bubbles,
                        );
                        await Clipboard.setData(ClipboardData(text: text));
                        if (!context.mounted) return;
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已复制双语同传纪要')),
                        );
                      },
                      icon: const Icon(Icons.copy_all_rounded, size: 15),
                    ),
                  IconButton(
                    tooltip: '同传设置',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(26, 26),
                      padding: EdgeInsets.zero,
                    ),
                    onPressed: widget.onOpenSettings,
                    icon: const Icon(Icons.settings_outlined, size: 16),
                  ),
                  IconButton(
                    tooltip: '收起同传面板（保持后台运行）',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(26, 26),
                      padding: EdgeInsets.zero,
                    ),
                    onPressed: widget.onCollapse,
                    icon: const Icon(Icons.close_fullscreen_rounded, size: 16),
                  ),
                  IconButton(
                    key: const ValueKey('u30_bilingual_stop_btn'),
                    tooltip: '关闭同传并停止上传音频',
                    visualDensity: VisualDensity.compact,
                    style: IconButton.styleFrom(
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      minimumSize: const Size(26, 26),
                      padding: EdgeInsets.zero,
                      foregroundColor: const Color(0xFFFB7185),
                    ),
                    onPressed: widget.onStop,
                    icon: const Icon(Icons.power_settings_new_rounded, size: 16),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: BilingualModeChip(
                    key: const ValueKey('u30_bilingual_mode_subtitles'),
                    icon: Icons.subtitles_outlined,
                    label: '双语字幕',
                    selected: bs.receiveMode == BilingualReceiveMode.subtitlesOnly,
                    accent: const Color(0xFF818CF8),
                    onTap: () => widget.onSelectMode(
                      BilingualReceiveMode.subtitlesOnly,
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: BilingualModeChip(
                    key: const ValueKey('u30_bilingual_mode_whisper'),
                    icon: Icons.headphones_rounded,
                    label: isWhisper ? '耳语·$duckPct%' : '同传耳语',
                    selected: isWhisper,
                    accent: const Color(0xFF06B6D4),
                    onTap: () => widget.onSelectMode(
                      isWhisper
                          ? BilingualReceiveMode.subtitlesOnly
                          : BilingualReceiveMode.whisper,
                    ),
                  ),
                ),
                if (widget.onToggleSpeakArmed != null) ...[
                  const SizedBox(width: 5),
                  Expanded(
                    child: BilingualModeChip(
                      key: const ValueKey('u30_bilingual_mode_speak'),
                      icon: Icons.record_voice_over_rounded,
                      label: '传译发声',
                      selected: ss.isArmed,
                      accent: const Color(0xFF10B981),
                      onTap: widget.onToggleSpeakArmed,
                    ),
                  ),
                ],
              ],
            ),
            if (widget.routeError != null || bs.errorText != null) ...[
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
                decoration: BoxDecoration(
                  color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
                  ),
                ),
                child: Text(
                  widget.routeError ?? bs.errorText!,
                  style: const TextStyle(
                    fontSize: 11,
                    color: Color(0xFFF59E0B),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 8),
            Container(
              height: ss.isArmed ? 186 : 220,
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLowest,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: scheme.outlineVariant),
              ),
              child: bubbles.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Text(
                          bs.phase == BilingualConnectionPhase.connecting
                              ? '正在建立加密 Gemini Live 通道…'
                              : (bs.isActive
                                  ? '等待对方讲话，实时原文与译文将显示在此处'
                                  : '双语同传已暂停，可点击右上角设置或重新开启'),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: scheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    )
                  : ListView.separated(
                      controller: _scrollCtrl,
                      padding: const EdgeInsets.all(9),
                      itemCount: bubbles.length,
                      separatorBuilder: (_, __) => const SizedBox(height: 7),
                      itemBuilder: (context, index) =>
                          BilingualBubbleTile(bubble: bubbles[index]),
                    ),
            ),
            if (ss.isArmed) ...[
              const SizedBox(height: 7),
              BilingualPttBar(
                speakState: ss,
                nativeShortLabel: bs.config.nativeShortLabel,
                targetShortLabel: speakTargetShortLabel(
                  bs.config.speakTargetLanguage,
                ),
                muted: widget.muted,
                route: widget.route,
                onPress: (id, {eventTimeStampMs}) =>
                    widget.onPttPress?.call(id, eventTimeStampMs: eventTimeStampMs),
                onRelease: (id, {eventHeldMs, eventTimeStampMs}) =>
                    widget.onPttRelease?.call(
                      id,
                      eventHeldMs: eventHeldMs,
                      eventTimeStampMs: eventTimeStampMs,
                    ),
                onObservePointerTimeStamp: widget.onObservePointerTimeStamp,
                onCancel: widget.onPttCancel ?? () {},
                onCancelPointer: widget.onPttCancelPointer,
                onInterrupt: widget.onInterruptSpeak ?? () {},
                onRetryConnect: widget.onRetrySpeakConnect ?? () {},
                onDisarm: widget.onToggleSpeakArmed ?? () {},
              ),
            ],
            const SizedBox(height: 8),
            Divider(height: 1, color: scheme.outlineVariant),
            const SizedBox(height: 8),
            Row(
              children: [
                Expanded(
                  child: BilingualDockButton(
                    icon: widget.muted ? Icons.mic_off_rounded : Icons.mic_rounded,
                    label: widget.muted ? '已静音' : '静音',
                    active: widget.muted,
                    onTap: widget.onToggleMute,
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: BilingualDockButton(
                    icon: widget.recordingHere
                        ? Icons.stop_rounded
                        : Icons.fiber_manual_record_rounded,
                    label: widget.recordingHere
                        ? formatCallDuration(widget.recordElapsedSec)
                        : '录音',
                    active: widget.recordingHere,
                    accent: const Color(0xFFEF4444),
                    onTap: widget.recordBusy ? null : widget.onToggleRecord,
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: SizedBox(
                    height: 44,
                    child: FilledButton(
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xFFEF4444),
                        foregroundColor: Colors.white,
                        padding: EdgeInsets.zero,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(11),
                        ),
                      ),
                      onPressed: widget.onHangup,
                      child: const Icon(Icons.call_end_rounded, size: 20),
                    ),
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: BilingualDockButton(
                    icon: Icons.dialpad_rounded,
                    label: '键盘',
                    onTap: widget.onOpenDtmf,
                  ),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: BilingualDockButton(
                    icon: widget.route == AudioRoute.speaker
                        ? Icons.volume_up_rounded
                        : (widget.route == AudioRoute.bluetooth
                            ? Icons.bluetooth_audio_rounded
                            : Icons.phone_in_talk_rounded),
                    label: widget.route == AudioRoute.speaker
                        ? '免提'
                        : (widget.route == AudioRoute.bluetooth ? '蓝牙' : '听筒'),
                    active: widget.route == AudioRoute.speaker,
                    onTap: widget.onToggleSpeaker,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
      ),
    );
  }
}
