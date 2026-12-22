import 'package:flutter/material.dart';

import '../../../core/platform/platform_adapters.dart';
import 'bilingual_speak_models.dart';

/// Pointer-level anti-sticky PTT bar for Phase 5B (Codex P1-4).
/// Binds strictly to one `pointerId` and cancels immediately on pointer cancel,
/// widget dispose, route obstruction, mute, or disarm.
class BilingualPttBar extends StatefulWidget {
  const BilingualPttBar({
    super.key,
    required this.speakState,
    required this.nativeShortLabel,
    required this.targetShortLabel,
    required this.muted,
    required this.route,
    required this.onPress,
    required this.onRelease,
    this.onObservePointerTimeStamp,
    required this.onCancel,
    this.onCancelPointer,
    required this.onInterrupt,
    required this.onRetryConnect,
    required this.onDisarm,
  });

  final BilingualSpeakState speakState;
  final String nativeShortLabel;
  final String targetShortLabel;
  final bool muted;
  final AudioRoute route;
  final void Function(int pointerId, {int? eventTimeStampMs}) onPress;
  final void Function(
    int pointerId, {
    int? eventHeldMs,
    int? eventTimeStampMs,
  }) onRelease;
  final ValueChanged<int>? onObservePointerTimeStamp;
  final VoidCallback onCancel;
  final ValueChanged<int>? onCancelPointer;
  final VoidCallback onInterrupt;
  final VoidCallback onRetryConnect;
  final VoidCallback onDisarm;

  @override
  State<BilingualPttBar> createState() => _BilingualPttBarState();
}

class _BilingualPttBarState extends State<BilingualPttBar> {
  int? _activePointerId;
  Duration? _pressEventTimeStamp;
  int? _autoReleasedPointerId;
  Duration? _autoReleasedPressTs;

  bool get _routeIsCurrent => ModalRoute.of(context)?.isCurrent ?? true;

  bool get _canPress =>
      !widget.muted &&
      widget.speakState.phase == BilingualSpeakPhase.idle &&
      _routeIsCurrent;

  void _cancelIfHolding() {
    if (_activePointerId != null) {
      _activePointerId = null;
      _pressEventTimeStamp = null;
      _clearAutoPointer();
      widget.onCancel();
      return;
    }
    if (_autoReleasedPointerId != null) {
      final id = _autoReleasedPointerId!;
      _clearAutoPointer();
      if (widget.onCancelPointer != null) {
        widget.onCancelPointer!(id);
      } else {
        widget.onCancel();
      }
    }
  }

  void _clearAutoPointer() {
    _autoReleasedPointerId = null;
    _autoReleasedPressTs = null;
  }

  int? _validHeldMs(Duration? pressTs, Duration releaseTs) {
    if (pressTs == null) return null;
    final raw = (releaseTs - pressTs).inMilliseconds;
    return (raw >= 0 && raw <= 60000) ? raw : null;
  }

  @override
  void didUpdateWidget(covariant BilingualPttBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    final phase = widget.speakState.phase;
    // Preserve pointer meta across auto-release so a delayed PointerUp still reconciles.
    if (phase != BilingualSpeakPhase.capturing &&
        oldWidget.speakState.phase == BilingualSpeakPhase.capturing) {
      if (phase == BilingualSpeakPhase.translating ||
          phase == BilingualSpeakPhase.injecting) {
        _autoReleasedPointerId = _activePointerId;
        _autoReleasedPressTs = _pressEventTimeStamp;
      } else {
        _clearAutoPointer();
      }
      _activePointerId = null;
      _pressEventTimeStamp = null;
    }
    if (phase != BilingualSpeakPhase.translating &&
        phase != BilingualSpeakPhase.injecting) {
      _clearAutoPointer();
    }
    if (widget.muted ||
        !widget.speakState.isArmed ||
        !_routeIsCurrent ||
        phase == BilingualSpeakPhase.error ||
        phase == BilingualSpeakPhase.off) {
      _cancelIfHolding();
    }
  }

  @override
  void dispose() {
    _cancelIfHolding();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.speakState;
    if (!s.isArmed) return const SizedBox.shrink();
    if (!_routeIsCurrent && _activePointerId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _cancelIfHolding();
      });
    }
    final isSpeaker = widget.route == AudioRoute.speaker;
    final isBusyAudio = s.phase == BilingualSpeakPhase.translating ||
        s.phase == BilingualSpeakPhase.injecting;
    final isCapturing = s.phase == BilingualSpeakPhase.capturing;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (isSpeaker) ...[
          Container(
            margin: const EdgeInsets.only(bottom: 6),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
            decoration: BoxDecoration(
              color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
              ),
            ),
            child: const Text(
              '免提提醒：按住说话期间已强暂停并清空本地外放防回声，建议改用听筒或蓝牙耳机。',
              style: TextStyle(fontSize: 10.5, color: Color(0xFFF59E0B)),
            ),
          ),
        ],
        Container(
          padding: const EdgeInsets.all(7),
          decoration: BoxDecoration(
            color: const Color(0xFF10B981).withValues(alpha: 0.10),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: const Color(0xFF10B981).withValues(alpha: 0.38),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Listener(
                  key: const ValueKey('u30_bilingual_ptt_btn'),
                  behavior: HitTestBehavior.opaque,
                  onPointerDown: (e) {
                    widget.onObservePointerTimeStamp
                        ?.call(e.timeStamp.inMilliseconds);
                    if (isBusyAudio || !_canPress || _activePointerId != null) {
                      return;
                    }
                    _activePointerId = e.pointer;
                    _pressEventTimeStamp = e.timeStamp;
                    _clearAutoPointer();
                    widget.onPress(
                      e.pointer,
                      eventTimeStampMs: e.timeStamp.inMilliseconds,
                    );
                  },
                  onPointerMove: (e) => widget.onObservePointerTimeStamp
                      ?.call(e.timeStamp.inMilliseconds),
                  onPointerUp: (e) {
                    widget.onObservePointerTimeStamp
                        ?.call(e.timeStamp.inMilliseconds);
                    final isNormal = _activePointerId == e.pointer;
                    final isLateAuto =
                        !isNormal && _autoReleasedPointerId == e.pointer;
                    if (!isNormal && !isLateAuto) return;
                    final pressTs = isNormal
                        ? _pressEventTimeStamp
                        : _autoReleasedPressTs;
                    _activePointerId = null;
                    _pressEventTimeStamp = null;
                    _clearAutoPointer();
                    if (isNormal && !_routeIsCurrent) {
                      widget.onCancel();
                      return;
                    }
                    widget.onRelease(
                      e.pointer,
                      eventHeldMs: _validHeldMs(pressTs, e.timeStamp),
                      eventTimeStampMs: e.timeStamp.inMilliseconds,
                    );
                  },
                  onPointerCancel: (e) {
                    widget.onObservePointerTimeStamp
                        ?.call(e.timeStamp.inMilliseconds);
                    if (_activePointerId == e.pointer) {
                      _activePointerId = null;
                      _pressEventTimeStamp = null;
                      _clearAutoPointer();
                      widget.onCancel();
                      return;
                    }
                    if (_autoReleasedPointerId == e.pointer) {
                      _clearAutoPointer();
                      if (widget.onCancelPointer != null) {
                        widget.onCancelPointer!(e.pointer);
                      } else {
                        widget.onCancel();
                      }
                    }
                  },
                  child: isBusyAudio
                      ? Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              s.statusText.contains('松手确认')
                                  ? s.statusText
                                  : (s.phase == BilingualSpeakPhase.injecting
                                      ? '正在发出译音 · ${(s.injectedMs / 1000).toStringAsFixed(1)}s（原声抑制）'
                                      : '正在翻译并等待发出…（原声抑制）'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 11,
                                fontWeight: FontWeight.w600,
                                color: Color(0xFF67E8F9),
                              ),
                            ),
                            const SizedBox(height: 4),
                            const LinearProgressIndicator(minHeight: 3),
                          ],
                        )
                      : Container(
                          height: 38,
                          alignment: Alignment.center,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(19),
                            color: isCapturing
                                ? const Color(0xFF06B6D4)
                                : (_canPress
                                    ? const Color(0xFF10B981)
                                    : const Color(0xFF334155)),
                          ),
                          child: FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              _buttonLabel(s),
                              maxLines: 1,
                              softWrap: false,
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: (isCapturing || _canPress)
                                    ? const Color(0xFF052E16)
                                    : Colors.white70,
                              ),
                            ),
                          ),
                        ),
                ),
              ),
              const SizedBox(width: 6),
              if (isBusyAudio)
                FilledButton(
                  key: const ValueKey('u30_bilingual_interrupt_btn'),
                  style: FilledButton.styleFrom(
                    backgroundColor: const Color(0xFFEF4444),
                    foregroundColor: Colors.white,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    minimumSize: const Size(0, 34),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: widget.onInterrupt,
                  child: const Text('打断', style: TextStyle(fontSize: 11.5)),
                )
              else if (s.phase == BilingualSpeakPhase.error)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 34),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: widget.onRetryConnect,
                  child: const Text('重连', style: TextStyle(fontSize: 11)),
                )
              else
                IconButton(
                  tooltip: '恢复原声麦克风',
                  visualDensity: VisualDensity.compact,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(30, 30),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: EdgeInsets.zero,
                  ),
                  onPressed: widget.onDisarm,
                  icon: const Icon(Icons.mic_rounded, size: 17),
                ),
            ],
          ),
        ),
      ],
    );
  }

  String _buttonLabel(BilingualSpeakState s) {
    if (widget.muted) return '通话已静音（PTT 已锁定）';
    switch (s.phase) {
      case BilingualSpeakPhase.connecting:
        return '正在连接发声通道…（原声已抑制）';
      case BilingualSpeakPhase.capturing:
        final sec = (s.holdElapsedMs / 1000).toStringAsFixed(1);
        return s.capturingPreRoll
            ? '按住保持…（满 0.25s 生效）'
            : '松开翻译发出 · ${sec}s';
      case BilingualSpeakPhase.error:
        return s.statusText;
      case BilingualSpeakPhase.idle:
        return '按住说${widget.nativeShortLabel} → 译 ${widget.targetShortLabel} 发出';
      case BilingualSpeakPhase.translating:
      case BilingualSpeakPhase.injecting:
      case BilingualSpeakPhase.off:
        return s.statusText;
    }
  }
}
