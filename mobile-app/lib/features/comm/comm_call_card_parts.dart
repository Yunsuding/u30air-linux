import 'package:flutter/material.dart';

import '../../core/models/vowifi_models.dart';
import '../../core/platform/platform_adapters.dart';
import 'local_call_recorder_models.dart';
import 'vowifi_audio_session.dart';

/// Hero section showing active VoWiFi call peer, state, line label, and REC badge.
class CallHeroHeader extends StatelessWidget {
  const CallHeroHeader({
    super.key,
    required this.call,
    required this.lineLabel,
    required this.audioBoundHere,
    required this.recordingHere,
    required this.elapsedSec,
  });

  final VoWifiCallSnapshot call;
  final String lineLabel;
  final bool audioBoundHere;
  final bool recordingHere;
  final int elapsedSec;

  @override
  Widget build(BuildContext context) {
    final accent =
        call.isRinging ? const Color(0xFF10B981) : const Color(0xFF22D3EE);
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 16, 12, 14),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: accent.withValues(alpha: 0.14),
              border: Border.all(color: accent.withValues(alpha: 0.45)),
            ),
            child: Icon(
              call.isRinging ? Icons.ring_volume_rounded : Icons.call_rounded,
              size: 28,
              color: accent,
            ),
          ),
          const SizedBox(height: 10),
          Text(
            call.peer.isNotEmpty ? call.peer : '未知号码',
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 22,
              fontWeight: FontWeight.bold,
              letterSpacing: 0.5,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            call.stateLabel,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              color: accent,
            ),
          ),
          Text(
            [lineLabel, if (audioBoundHere) '双向语音已连接'].join(' · '),
            style: Theme.of(context).textTheme.bodySmall,
          ),
          if (recordingHere) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
              decoration: BoxDecoration(
                color: const Color(0xFFEF4444).withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(
                  color: const Color(0xFFEF4444).withValues(alpha: 0.5),
                ),
              ),
              child: Text(
                '● REC ${formatCallDuration(elapsedSec)}',
                style: const TextStyle(
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  color: Color(0xFFFCA5A5),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Header row inside the active call control card with Interpret, Record, and Mute.
/// Switches cleanly to a two-row layout on narrow widths (e.g. 320/360dp or large text scale).
class CallRecordMuteHeader extends StatelessWidget {
  const CallRecordMuteHeader({
    super.key,
    required this.recordingHere,
    required this.recordBusy,
    required this.elapsedSec,
    required this.audioBoundHere,
    required this.muted,
    required this.onToggleRecord,
    required this.onToggleMute,
    this.bilingualActive = false,
    this.onToggleBilingual,
  });

  final bool recordingHere;
  final bool recordBusy;
  final int elapsedSec;
  final bool audioBoundHere;
  final bool muted;
  final VoidCallback? onToggleRecord;
  final VoidCallback? onToggleMute;
  final bool bilingualActive;
  final VoidCallback? onToggleBilingual;

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    Widget buildCompactBtn({
      Key? key,
      required VoidCallback? onPressed,
      required IconData icon,
      required String label,
      Color? iconColor,
      Color? foregroundColor,
      Color? borderColor,
      Color? backgroundColor,
    }) {
      return OutlinedButton(
        key: key,
        style: OutlinedButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
          minimumSize: const Size(0, 32),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
          foregroundColor: foregroundColor,
          side: borderColor != null ? BorderSide(color: borderColor) : null,
          backgroundColor: backgroundColor,
        ),
        onPressed: onPressed,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 14, color: iconColor),
            const SizedBox(width: 3),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
      );
    }

    final bilingualBtn = buildCompactBtn(
      key: const ValueKey('u30_call_bilingual_btn'),
      onPressed: onToggleBilingual,
      icon: Icons.translate_rounded,
      label: bilingualActive ? '同传中' : '同传',
      iconColor: bilingualActive ? const Color(0xFF818CF8) : null,
      foregroundColor: bilingualActive ? const Color(0xFFC7D2FE) : null,
      borderColor: bilingualActive ? const Color(0xFF818CF8) : null,
      backgroundColor: bilingualActive
          ? const Color(0xFF818CF8).withValues(alpha: 0.16)
          : null,
    );

    final recordBtn = buildCompactBtn(
      key: const ValueKey('u30_call_record_btn'),
      onPressed: recordBusy ? null : onToggleRecord,
      icon: recordingHere
          ? Icons.stop_rounded
          : Icons.fiber_manual_record_rounded,
      label: recordingHere ? formatCallDuration(elapsedSec) : '录音',
      iconColor:
          recordingHere ? const Color(0xFFEF4444) : const Color(0xFFFB7185),
      foregroundColor: recordingHere ? const Color(0xFFFCA5A5) : null,
      borderColor: recordingHere ? const Color(0xFFEF4444) : null,
      backgroundColor: recordingHere
          ? const Color(0xFFEF4444).withValues(alpha: 0.14)
          : null,
    );

    final muteBtn = buildCompactBtn(
      onPressed: audioBoundHere ? onToggleMute : null,
      icon: muted ? Icons.mic_off_rounded : Icons.mic_rounded,
      label: muted ? '已静音' : '静音',
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = (onToggleBilingual != null &&
                (constraints.maxWidth < 330 || textScale > 1.1)) ||
            textScale > 1.25;
        if (compact) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                '手机语音路由',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: 6),
              Row(
                children: [
                  if (onToggleBilingual != null) ...[
                    Expanded(child: bilingualBtn),
                    const SizedBox(width: 6),
                  ],
                  Expanded(child: recordBtn),
                  const SizedBox(width: 6),
                  Expanded(child: muteBtn),
                ],
              ),
            ],
          );
        }
        return Row(
          children: [
            const Expanded(
              child: Text(
                '手机语音路由',
                style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (onToggleBilingual != null) ...[
              const SizedBox(width: 6),
              bilingualBtn,
            ],
            const SizedBox(width: 6),
            recordBtn,
            const SizedBox(width: 6),
            muteBtn,
          ],
        );
      },
    );
  }
}

/// 4 explicit audio route buttons with fail-closed unknown/error warnings.
class AudioRouteRow extends StatelessWidget {
  const AudioRouteRow({
    super.key,
    required this.audioState,
    required this.onSelectRoute,
  });

  final VoWifiAudioState audioState;
  final ValueChanged<AudioRoute> onSelectRoute;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            for (final opt in const [
              (AudioRoute.earpiece, '听筒', Icons.phone_in_talk_rounded),
              (AudioRoute.speaker, '免提', Icons.volume_up_rounded),
              (AudioRoute.bluetooth, '蓝牙', Icons.bluetooth_audio_rounded),
              (AudioRoute.systemDefault, '跟随系统', Icons.settings_voice_outlined),
            ]) ...[
              if (opt.$1 != AudioRoute.earpiece) const SizedBox(width: 6),
              Expanded(
                child: _RouteTile(
                  icon: opt.$3,
                  label: opt.$2,
                  selected: opt.$1 != AudioRoute.systemDefault &&
                      audioState.error == null &&
                      audioState.route == opt.$1,
                  scheme: scheme,
                  onTap: () => onSelectRoute(opt.$1),
                ),
              ),
            ],
          ],
        ),
        if (audioState.error != null && audioState.error!.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              audioState.error!,
              style: const TextStyle(fontSize: 11, color: Color(0xFFFB7185)),
            ),
          )
        else if (audioState.route == AudioRoute.unknown)
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              '当前音频输出未知，已按 fail-closed 暂停下行，请在系统音频面板确认耳机/蓝牙连接后重试。',
              style: TextStyle(fontSize: 11, color: Color(0xFFFB7185)),
            ),
          ),
      ],
    );
  }
}

class _RouteTile extends StatelessWidget {
  const _RouteTile({
    required this.icon,
    required this.label,
    required this.selected,
    required this.scheme,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final ColorScheme scheme;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: selected
          ? const Color(0xFF10B981).withValues(alpha: 0.16)
          : scheme.surfaceContainerHighest.withValues(alpha: 0.55),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(
          color: selected
              ? const Color(0xFF10B981)
              : scheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? const Color(0xFF10B981) : null,
              ),
              const SizedBox(height: 3),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 10.5,
                  fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                  color: selected ? const Color(0xFF6EE7B7) : null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
