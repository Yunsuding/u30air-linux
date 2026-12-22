import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'bilingual_models.dart';
import 'bilingual_speak_controller.dart';

class BilingualModeChip extends StatelessWidget {
  const BilingualModeChip({
    super.key,
    required this.icon,
    required this.label,
    required this.selected,
    required this.accent,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool selected;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 7),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(10),
          color: selected ? accent.withValues(alpha: 0.16) : scheme.surfaceContainer,
          border: Border.all(
            color: selected ? accent : scheme.outlineVariant,
          ),
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 13, color: selected ? accent : scheme.onSurfaceVariant),
            const SizedBox(width: 3),
            Flexible(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  label,
                  maxLines: 1,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class BilingualBubbleTile extends StatelessWidget {
  const BilingualBubbleTile({super.key, required this.bubble});
  final BilingualBubble bubble;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isMe = !bubble.isPeer;
    final bgColor = isMe
        ? const Color(0xFF10B981).withValues(alpha: 0.14)
        : scheme.surfaceContainer;
    final borderColor = isMe
        ? const Color(0xFF10B981).withValues(alpha: 0.45)
        : scheme.outlineVariant;

    return Align(
      alignment: isMe ? Alignment.centerRight : Alignment.centerLeft,
      child: FractionallySizedBox(
        widthFactor: 0.90,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
          decoration: BoxDecoration(
            color: bgColor,
            borderRadius: BorderRadius.only(
              topLeft: Radius.circular(isMe ? 10 : 4),
              topRight: Radius.circular(isMe ? 4 : 10),
              bottomLeft: const Radius.circular(10),
              bottomRight: const Radius.circular(10),
            ),
            border: Border.all(color: borderColor),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '${isMe ? '我方' : '对方'} · ${bubble.langPair}',
                style: TextStyle(fontSize: 9.5, color: scheme.onSurfaceVariant),
              ),
              if (bubble.originalText.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  bubble.originalText,
                  style: TextStyle(fontSize: 11, color: scheme.onSurfaceVariant),
                ),
              ],
              if (bubble.translatedText.isNotEmpty) ...[
                const SizedBox(height: 3),
                Text(
                  bubble.translatedText,
                  style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class BilingualDockButton extends StatelessWidget {
  const BilingualDockButton({
    super.key,
    required this.icon,
    required this.label,
    this.active = false,
    this.accent = const Color(0xFF10B981),
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final bool active;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return InkWell(
      borderRadius: BorderRadius.circular(11),
      onTap: onTap,
      child: Container(
        height: 48,
        padding: const EdgeInsets.symmetric(horizontal: 2),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(11),
          color: active ? accent.withValues(alpha: 0.14) : scheme.surfaceContainer,
          border: Border.all(color: active ? accent : scheme.outlineVariant),
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(icon, size: 16, color: active ? accent : null),
            FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                softWrap: false,
                style: const TextStyle(fontSize: 10, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class SpeakLockedBannerSlot extends ConsumerWidget {
  const SpeakLockedBannerSlot({super.key, required this.callId});
  final String callId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final bound = ref.watch(
      bilingualSpeakProvider.select((s) => s.isBoundTo(callId)),
    );
    if (!bound) return const SizedBox.shrink();
    return SpeakLockedBanner(
      onRestoreMic: () {
        if (ref.read(bilingualSpeakProvider).isBoundTo(callId)) {
          ref.read(bilingualSpeakProvider.notifier).disarmSpeak();
        }
      },
    );
  }
}

class SpeakLockedBanner extends StatelessWidget {
  const SpeakLockedBanner({super.key, required this.onRestoreMic});
  final VoidCallback onRestoreMic;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFFF59E0B).withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: const Color(0xFFF59E0B).withValues(alpha: 0.45),
        ),
      ),
      child: Row(
        children: [
          const Expanded(
            child: Text(
              '传译发声已锁定原声抑制（麦克风未直通对方）',
              style: TextStyle(fontSize: 11.5, color: Color(0xFFF59E0B)),
            ),
          ),
          TextButton(onPressed: onRestoreMic, child: const Text('恢复原声')),
        ],
      ),
    );
  }
}
