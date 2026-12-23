import 'package:flutter/material.dart';

import 'local_call_recorder_models.dart';

export 'comm_dialer_line_picker.dart';

const List<(String, String)> kDialpadKeys = [
  ('1', ''),
  ('2', 'ABC'),
  ('3', 'DEF'),
  ('4', 'GHI'),
  ('5', 'JKL'),
  ('6', 'MNO'),
  ('7', 'PQRS'),
  ('8', 'TUV'),
  ('9', 'WXYZ'),
  ('*', ''),
  ('0', '+'),
  ('#', ''),
];

/// Sticky top bar displayed during active-call DTMF mode.
class InCallDtmfHeaderBar extends StatelessWidget {
  const InCallDtmfHeaderBar({
    super.key,
    required this.peerLabel,
    required this.targetLabel,
    required this.recordingSec,
    required this.onHangup,
    required this.onClose,
  });

  final String peerLabel;
  final String targetLabel;
  final int? recordingSec;
  final VoidCallback? onHangup;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: const Color(0xFF06B6D4).withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: const Color(0xFF06B6D4).withValues(alpha: 0.35),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        peerLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                    if (recordingSec != null) ...[
                      const SizedBox(width: 6),
                      Text(
                        '● REC ${formatCallDuration(recordingSec!)}',
                        style: const TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w700,
                          color: Color(0xFFFCA5A5),
                        ),
                      ),
                    ],
                  ],
                ),
                Text(
                  'DTMF 目标：$targetLabel',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 10.5,
                    color: Color(0xFF22D3EE),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 6),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFEF4444),
              foregroundColor: Colors.white,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 32),
              visualDensity: VisualDensity.compact,
            ),
            onPressed: onHangup,
            child: const Text('挂断', style: TextStyle(fontSize: 11.5)),
          ),
          const SizedBox(width: 6),
          OutlinedButton(
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              minimumSize: const Size(0, 32),
              visualDensity: VisualDensity.compact,
            ),
            onPressed: onClose,
            child: const Text('收起', style: TextStyle(fontSize: 11.5)),
          ),
        ],
      ),
    );
  }
}

/// Viewport-locked single-screen dialpad layout for both Idle and DTMF modes.
/// Falls back to scrollable layout only on split-screen (<430dp) or large font (>1.35x).
class AdaptiveDialpadLayout extends StatelessWidget {
  const AdaptiveDialpadLayout({
    super.key,
    required this.isDtmfMode,
    required this.bannerCount,
    required this.topArea,
    required this.displayText,
    required this.emptyPlaceholder,
    required this.subtitleText,
    required this.onDigitTap,
    this.onZeroLongPress,
    required this.leftActionLabel,
    required this.onLeftAction,
    required this.centerButton,
    required this.rightWidget,
  });

  final bool isDtmfMode;
  final int bannerCount;
  final Widget topArea;
  final String displayText;
  final String emptyPlaceholder;
  final String subtitleText;
  final ValueChanged<String> onDigitTap;
  final VoidCallback? onZeroLongPress;
  final String leftActionLabel;
  final VoidCallback? onLeftAction;
  final Widget centerButton;
  final Widget rightWidget;

  Widget _buildKeypad({required double keyH, required double gapY}) {
    final showLetters = keyH >= 48;
    const gapX = 14.0;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 312),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var row = 0; row < 4; row++) ...[
            if (row > 0) SizedBox(height: gapY),
            Row(
              children: [
                for (var col = 0; col < 3; col++) ...[
                  if (col > 0) const SizedBox(width: gapX),
                  Expanded(
                    child: _AdaptiveKeyButton(
                      digit: kDialpadKeys[row * 3 + col].$1,
                      letters:
                          showLetters ? kDialpadKeys[row * 3 + col].$2 : '',
                      height: keyH,
                      onTap: () => onDigitTap(kDialpadKeys[row * 3 + col].$1),
                      onLongPress: kDialpadKeys[row * 3 + col].$1 == '0'
                          ? onZeroLongPress
                          : null,
                    ),
                  ),
                ],
              ],
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildDisplay(BuildContext context, {required bool compact}) {
    final len = displayText.length;
    final fontSize = len == 0
        ? (compact ? 18.0 : 20.0)
        : (len > 16 ? 20.0 : (len > 11 ? 24.0 : (compact ? 26.0 : 30.0)));
    return Column(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            len == 0 ? emptyPlaceholder : displayText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: fontSize,
              fontWeight: len == 0 ? FontWeight.w500 : FontWeight.bold,
              letterSpacing: len == 0 ? 0.4 : 1.4,
              color: len == 0
                  ? Theme.of(context).colorScheme.onSurfaceVariant
                  : null,
            ),
          ),
        ),
        if (subtitleText.isNotEmpty) ...[
          const SizedBox(height: 2),
          Text(
            subtitleText,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 10.5,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildBottomRow() {
    return SizedBox(
      height: 68,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 312),
        child: Row(
          children: [
            Expanded(
              child: Center(
                child: TextButton(
                  onPressed: onLeftAction,
                  child: Text(
                    leftActionLabel,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
            centerButton,
            Expanded(child: Center(child: rightWidget)),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);
    return LayoutBuilder(
      builder: (ctx, constraints) {
        final maxH = constraints.maxHeight;
        final topReserve = isDtmfMode
            ? 58.0
            : (bannerCount > 0 ? 50.0 + bannerCount * 54.0 : 48.0);
        const bottomH = 68.0;
        const minDisplayH = 50.0;
        final availForPad = maxH - topReserve - bottomH - minDisplayH - 16.0;
        final mustScroll = maxH < 430 ||
            textScale > 1.35 ||
            bannerCount >= 2 ||
            availForPad < 194.0;

        if (mustScroll) {
          return SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
            child: Column(
              children: [
                topArea,
                const SizedBox(height: 12),
                _buildDisplay(ctx, compact: true),
                const SizedBox(height: 12),
                _buildKeypad(keyH: 52, gapY: 8),
                const SizedBox(height: 10),
                _buildBottomRow(),
              ],
            ),
          );
        }

        final gapY = (availForPad * 0.032).clamp(6.0, 11.0);
        final keyH = ((availForPad - 3 * gapY) / 4).clamp(44.0, 66.0);
        return Padding(
          padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
          child: Column(
            children: [
              topArea,
              Expanded(
                child: Center(
                  child: _buildDisplay(ctx, compact: keyH < 52),
                ),
              ),
              _buildKeypad(keyH: keyH, gapY: gapY),
              const SizedBox(height: 8),
              _buildBottomRow(),
            ],
          ),
        );
      },
    );
  }
}

class _AdaptiveKeyButton extends StatelessWidget {
  const _AdaptiveKeyButton({
    required this.digit,
    required this.letters,
    required this.height,
    required this.onTap,
    this.onLongPress,
  });

  final String digit;
  final String letters;
  final double height;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return SizedBox(
      height: height,
      child: Material(
        color: isDark ? const Color(0xFF131B2B) : const Color(0xFFFFFFFF),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(
            color: isDark ? const Color(0xFF1F2B44) : const Color(0xFFE2E8F0),
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: ValueKey('u30_dial_key_$digit'),
          onTap: onTap,
          onLongPress: onLongPress,
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                digit,
                style: TextStyle(
                  fontSize: height < 50 ? 20 : 23,
                  fontWeight: FontWeight.w600,
                  height: 1.0,
                ),
              ),
              if (letters.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  letters,
                  style: TextStyle(
                    fontSize: 9.5,
                    letterSpacing: 1.1,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
