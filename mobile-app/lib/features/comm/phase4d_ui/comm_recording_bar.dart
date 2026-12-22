import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/models/sms_models.dart';
import '../phase4d_backend/recording_player_controller.dart';
import '../phase4d_models.dart';

class CommRecordingBar extends ConsumerWidget {
  const CommRecordingBar({
    super.key,
    required this.message,
    required this.expectedDeviceId,
    required this.expectedEpoch,
  });

  final SmsMessageItem message;
  final String expectedDeviceId;
  final int expectedEpoch;

  static String _fmtMs(int ms) {
    final safe = ms < 0 ? 0 : ms;
    final totalSec = safe ~/ 1000;
    final m = totalSec ~/ 60;
    final s = totalSec % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final audioId = message.audioId.trim();
    if (audioId.isEmpty) return const SizedBox.shrink();

    final st = ref.watch(recordingPlayerProvider);
    final ctrl = ref.read(recordingPlayerProvider.notifier);
    final validId = isValidRecordingId(audioId);
    final isBusyVoice = isBusyVoiceRecording(audioId);
    final activeHere = st.isActiveFor(message.id);
    final isDownloading =
        activeHere && st.phase == RecordingPlaybackPhase.downloading;
    final isPlaying = activeHere && st.phase == RecordingPlaybackPhase.playing;
    final isPaused = activeHere && st.phase == RecordingPlaybackPhase.paused;
    final isError = activeHere && st.phase == RecordingPlaybackPhase.error;
    final isRetranscribingHere = st.retranscribingMessageId == message.id;
    final anotherRetranscribing =
        st.retranscribingMessageId.isNotEmpty && !isRetranscribingHere;

    final durationMs = activeHere && st.durationMs > 0
        ? st.durationMs
        : (message.durationSec > 0 ? (message.durationSec * 1000).round() : 0);
    final posMs = activeHere
        ? (durationMs > 0 ? st.positionMs.clamp(0, durationMs) : st.positionMs)
        : 0;
    final ext = audioId.contains('.')
        ? audioId.split('.').last.toLowerCase()
        : '';
    final unsupportedFmt = ext.isNotEmpty &&
        st.capabilities != null &&
        !st.capabilities!.supportsExtension(ext);

    return Container(
      margin: const EdgeInsets.only(top: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surface.withValues(alpha: 0.55),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: const Color(0xFF06B6D4).withValues(alpha: 0.25),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              SizedBox(
                width: 32,
                height: 32,
                child: IconButton(
                  padding: EdgeInsets.zero,
                  tooltip: isPlaying ? '暂停录音' : '播放录音',
                  onPressed: (!validId || st.blockedByCall || isDownloading)
                      ? null
                      : () async {
                          final r = await ctrl.togglePlay(
                            messageId: message.id,
                            audioId: audioId,
                            expectedDeviceId: expectedDeviceId,
                            expectedEpoch: expectedEpoch,
                          );
                          if (!context.mounted || r.ok) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(r.message)),
                          );
                        },
                  icon: isDownloading
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          isPlaying
                              ? Icons.pause_circle_filled_rounded
                              : Icons.play_circle_fill_rounded,
                          size: 26,
                          color: (!validId || st.blockedByCall)
                              ? const Color(0xFF64748B)
                              : const Color(0xFF06B6D4),
                        ),
                ),
              ),
              const SizedBox(width: 4),
              Expanded(
                child: (isPlaying || isPaused) && durationMs > 0
                    ? SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 2.5,
                          thumbShape: const RoundSliderThumbShape(
                            enabledThumbRadius: 5,
                          ),
                          overlayShape: const RoundSliderOverlayShape(
                            overlayRadius: 10,
                          ),
                        ),
                        child: Slider(
                          value: posMs.toDouble(),
                          max: durationMs.toDouble(),
                          onChanged: (v) => ctrl.seekTo(v.round()),
                        ),
                      )
                    : Text(
                        !validId
                            ? '录音标识无效'
                            : (isDownloading
                                ? '流式加载中…'
                                : (st.blockedByCall
                                    ? '通话中，暂禁播放'
                                    : (unsupportedFmt
                                        ? '.$ext 格式当前端可能不支持'
                                        : '语音录音（${ext.toUpperCase()}）'))),
                        style: const TextStyle(fontSize: 11),
                        overflow: TextOverflow.ellipsis,
                      ),
              ),
              if (durationMs > 0) ...[
                const SizedBox(width: 4),
                Text(
                  isPlaying || isPaused
                      ? '${_fmtMs(posMs)}/${_fmtMs(durationMs)}'
                      : _fmtMs(durationMs),
                  style: const TextStyle(
                    fontSize: 10,
                    color: Color(0xFF94A3B8),
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
              if (!isBusyVoice && validId) ...[
                const SizedBox(width: 2),
                TextButton.icon(
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                    minimumSize: const Size(0, 28),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: (isRetranscribingHere || anotherRetranscribing)
                      ? null
                      : () async {
                          final r = await ctrl.retranscribe(
                            messageId: message.id,
                            audioId: audioId,
                            expectedDeviceId: expectedDeviceId,
                            expectedEpoch: expectedEpoch,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text(r.message)),
                          );
                        },
                  icon: isRetranscribingHere
                      ? const SizedBox(
                          width: 12,
                          height: 12,
                          child: CircularProgressIndicator(strokeWidth: 1.8),
                        )
                      : const Icon(Icons.auto_awesome_outlined, size: 13),
                  label: Text(
                    isRetranscribingHere ? '识别中' : '重新识别',
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              ],
            ],
          ),
          if (activeHere && st.error != null && st.error!.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 2, left: 4),
              child: Text(
                st.error!,
                style: TextStyle(
                  fontSize: 10,
                  color: isError
                      ? const Color(0xFFFB7185)
                      : const Color(0xFFF59E0B),
                ),
              ),
            ),
        ],
      ),
    );
  }
}
