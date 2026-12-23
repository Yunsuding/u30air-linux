import 'package:flutter/material.dart';

import '../theme/app_theme.dart';

/// Descriptor for a single segment inside [U30SegmentedBar].
class U30SegmentItem<T> {
  const U30SegmentItem({
    required this.value,
    required this.label,
    this.badgeText,
  });

  final T value;
  final String label;
  final String? badgeText;
}

/// Sleek Scheme A segmented tab control without Material 3 checkmarks.
class U30SegmentedBar<T> extends StatelessWidget {
  const U30SegmentedBar({
    super.key,
    required this.items,
    required this.selected,
    required this.onChanged,
    this.dense = false,
  });

  final List<U30SegmentItem<T>> items;
  final T selected;
  final ValueChanged<T>? onChanged;
  final bool dense;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final trackBg =
        isDark ? U30Colors.darkSegTrackBg : U30Colors.lightSegTrackBg;
    final trackBorder =
        isDark ? U30Colors.darkCardBorder : U30Colors.lightCardBorder;
    final activeBg =
        isDark ? U30Colors.darkSegActiveBg : U30Colors.lightSegActiveBg;
    final activeFg =
        isDark ? U30Colors.darkSegActiveFg : U30Colors.lightSegActiveFg;
    final inactiveFg = scheme.onSurfaceVariant;
    final pad = dense ? 3.0 : 4.0;
    final vPad = dense ? 6.0 : 8.0;
    final fontSize = dense ? 12.0 : 12.5;

    return Container(
      padding: EdgeInsets.all(pad),
      decoration: BoxDecoration(
        color: trackBg,
        borderRadius: BorderRadius.circular(dense ? 10 : 12),
        border: Border.all(color: trackBorder),
      ),
      child: Row(
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) SizedBox(width: pad),
            Expanded(
              child: Builder(
                builder: (_) {
                  final tapHandler = onChanged == null
                      ? null
                      : () {
                          if (items[i].value != selected) {
                            onChanged!(items[i].value);
                          }
                        };
                  return Semantics(
                    button: true,
                    selected: items[i].value == selected,
                    enabled: tapHandler != null,
                    onTap: tapHandler,
                    label: items[i].badgeText != null &&
                            items[i].badgeText!.isNotEmpty
                        ? '${items[i].label} (${items[i].badgeText})'
                        : items[i].label,
                    excludeSemantics: true,
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(dense ? 7 : 8),
                        onTap: tapHandler,
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 160),
                      padding: EdgeInsets.symmetric(horizontal: 6, vertical: vPad),
                      decoration: BoxDecoration(
                        color: items[i].value == selected
                            ? activeBg
                            : Colors.transparent,
                        borderRadius: BorderRadius.circular(dense ? 7 : 8),
                        border: items[i].value == selected && !isDark
                            ? Border.all(color: trackBorder)
                            : null,
                      ),
                      child: Center(
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Text(
                                items[i].label,
                                maxLines: 1,
                                style: TextStyle(
                                  fontSize: fontSize,
                                  fontWeight: items[i].value == selected
                                      ? FontWeight.w600
                                      : FontWeight.w500,
                                  color: onChanged == null
                                      ? inactiveFg.withValues(alpha: 0.5)
                                      : (items[i].value == selected
                                          ? activeFg
                                          : inactiveFg),
                                ),
                              ),
                              if (items[i].badgeText != null &&
                                  items[i].badgeText!.isNotEmpty) ...[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 5,
                                    vertical: 1,
                                  ),
                                  decoration: BoxDecoration(
                                    color: (items[i].value == selected
                                            ? activeFg
                                            : U30Colors.accentCyan)
                                        .withValues(alpha: isDark ? 0.2 : 0.14),
                                    borderRadius: BorderRadius.circular(999),
                                  ),
                                  child: Text(
                                    items[i].badgeText!,
                                    style: TextStyle(
                                      fontSize: 10,
                                      fontWeight: FontWeight.w700,
                                      color: activeFg,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  ),
                );
                },
              ),
            ),
          ],
        ],
      ),
    );
  }
}

enum U30ActionTone { neutral, accent, emerald, danger }

/// Compact tactile rounded-9 action button matching Scheme A action rows.
class U30CompactActionButton extends StatelessWidget {
  const U30CompactActionButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.leading,
    this.tone = U30ActionTone.neutral,
    this.height = 34,
    this.minTouchHeight,
    this.horizontalPadding = 8,
    this.fontSize = 12,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final Widget? leading;
  final U30ActionTone tone;
  final double height;
  final double? minTouchHeight;
  final double horizontalPadding;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final disabled = onTap == null;

    final (Color bg, Color border, Color fg) = switch (tone) {
      U30ActionTone.neutral => (
          isDark ? U30Colors.darkNeutralBtnBg : U30Colors.lightNeutralBtnBg,
          isDark
              ? U30Colors.darkNeutralBtnBorder
              : U30Colors.lightNeutralBtnBorder,
          isDark ? const Color(0xFFE2E8F0) : const Color(0xFF1E293B),
        ),
      U30ActionTone.accent => (
          isDark ? const Color(0xFF143447) : const Color(0xFFE0F2FE),
          U30Colors.accentCyan.withValues(alpha: isDark ? 0.45 : 0.6),
          isDark ? const Color(0xFF67E8F9) : const Color(0xFF0E7490),
        ),
      U30ActionTone.emerald => (
          isDark ? const Color(0xFF0C3A40) : const Color(0xFFCCFBF1),
          const Color(0xFF14B8A6).withValues(alpha: 0.45),
          isDark ? const Color(0xFF5EEAD4) : const Color(0xFF0F766E),
        ),
      U30ActionTone.danger => (
          isDark
              ? U30Colors.rose.withValues(alpha: 0.1)
              : const Color(0xFFFFF1F2),
          U30Colors.rose.withValues(alpha: isDark ? 0.38 : 0.45),
          isDark ? U30Colors.rose : const Color(0xFFE11D48),
        ),
    };

    final touchHeight =
        minTouchHeight != null && minTouchHeight! > height ? minTouchHeight! : height;
    final visualBox = Container(
      height: height,
      padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: border),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (leading != null) ...[
            leading!,
            const SizedBox(width: 4),
          ] else if (icon != null) ...[
            Icon(icon, size: 14, color: fg),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: FittedBox(
              fit: BoxFit.scaleDown,
              child: Text(
                label,
                maxLines: 1,
                style: TextStyle(
                  fontSize: fontSize,
                  fontWeight: FontWeight.w600,
                  color: fg,
                ),
              ),
            ),
          ),
        ],
      ),
    );

    return Semantics(
      button: true,
      enabled: !disabled,
      onTap: onTap,
      label: label,
      excludeSemantics: true,
      child: Opacity(
        opacity: disabled ? 0.48 : 1.0,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            borderRadius: BorderRadius.circular(9),
            onTap: onTap,
            child: touchHeight > height
                ? SizedBox(
                    height: touchHeight,
                    child: Center(child: visualBox),
                  )
                : visualBox,
          ),
        ),
      ),
    );
  }
}

/// Bordered square icon button aligned next to [U30SegmentedBar] or search inputs.
class U30IconBoxButton extends StatelessWidget {
  const U30IconBoxButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.onPressed,
    this.size = 38,
    this.iconSize = 18,
    this.badgeCount,
    this.color,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;
  final double size;
  final double iconSize;
  final int? badgeCount;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final bg = isDark ? U30Colors.darkCardBg : U30Colors.lightCardBg;
    final border =
        isDark ? U30Colors.darkNeutralBtnBorder : U30Colors.lightCardBorder;
    final fg = color ?? scheme.onSurfaceVariant;
    final iconWidget = Icon(icon, size: iconSize, color: fg);

    return Tooltip(
      message: tooltip,
      child: Semantics(
        button: true,
        enabled: onPressed != null,
        onTap: onPressed,
        label: badgeCount != null ? '$tooltip ($badgeCount)' : tooltip,
        excludeSemantics: true,
        child: Opacity(
          opacity: onPressed == null ? 0.45 : 1.0,
          child: Material(
            color: bg,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(10),
              side: BorderSide(color: border),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(10),
              onTap: onPressed,
              child: SizedBox(
                width: size,
                height: size,
                child: Center(
                  child: badgeCount != null
                      ? Badge.count(
                          count: badgeCount!,
                          child: iconWidget,
                        )
                      : iconWidget,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Soft-tinted rounded icon container used in hero cards and settings rows.
class U30IconBadge extends StatelessWidget {
  const U30IconBadge({
    super.key,
    required this.icon,
    required this.color,
    this.size = 34,
    this.iconSize = 18,
    this.radius = 10,
  });

  final IconData icon;
  final Color color;
  final double size;
  final double iconSize;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.14 : 0.12),
        borderRadius: BorderRadius.circular(radius),
      ),
      child: Icon(icon, size: iconSize, color: color),
    );
  }
}

/// Compact semantic badge pill for statuses, protocols, cards, and counts.
class U30StatusPill extends StatelessWidget {
  const U30StatusPill({
    super.key,
    required this.text,
    this.color,
    this.monospace = false,
    this.fontSize = 10.5,
  });

  final String text;
  final Color? color;
  final bool monospace;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final tint = color;
    final bg = tint != null
        ? tint.withValues(alpha: isDark ? 0.14 : 0.11)
        : (isDark
            ? const Color(0xFF1A253A)
            : scheme.surfaceContainerHighest.withValues(alpha: 0.75));
    final border = tint != null
        ? tint.withValues(alpha: isDark ? 0.34 : 0.28)
        : (isDark ? const Color(0xFF263552) : U30Colors.lightCardBorder);
    final effectiveBg =
        isDark ? bg : Color.alphaBlend(bg, Colors.white);
    final fg = tint != null
        ? (isDark ? tint : darkenForLight(tint, background: effectiveBg))
        : (isDark
            ? scheme.onSurfaceVariant
            : darkenForLight(scheme.onSurfaceVariant, background: effectiveBg));

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w600,
          fontFamily: monospace ? 'monospace' : null,
          color: fg,
        ),
      ),
    );
  }

  static double contrastRatio(Color a, Color b) {
    final l1 = a.computeLuminance();
    final l2 = b.computeLuminance();
    final hi = l1 > l2 ? l1 : l2;
    final lo = l1 > l2 ? l2 : l1;
    return (hi + 0.05) / (lo + 0.05);
  }

  /// Iteratively darkens [c] while preserving hue until contrast against
  /// [background] (and pure white) meets at least [minRatio] (default 5.0:1).
  static Color darkenForLight(
    Color c, {
    Color background = Colors.white,
    double minRatio = 5.0,
  }) {
    var r = (c.r * 255.0).round().clamp(0, 255);
    var g = (c.g * 255.0).round().clamp(0, 255);
    var b = (c.b * 255.0).round().clamp(0, 255);
    var out = Color.fromARGB(255, r, g, b);
    for (var i = 0; i < 60; i++) {
      if (contrastRatio(out, background) >= minRatio &&
          contrastRatio(out, Colors.white) >= minRatio) {
        return out;
      }
      r = (r * 0.92).floor();
      g = (g * 0.92).floor();
      b = (b * 0.92).floor();
      out = Color.fromARGB(255, r, g, b);
    }
    return out;
  }
}

/// Consistent section heading with optional trailing action or badge.
class U30SectionHeader extends StatelessWidget {
  const U30SectionHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing,
    this.accentColor,
    this.padding = const EdgeInsets.fromLTRB(2, 6, 2, 8),
  });

  final String title;
  final String? subtitle;
  final Widget? trailing;
  final Color? accentColor;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    final effectiveColor = accentColor == null
        ? scheme.onSurface
        : (isDark ? accentColor! : U30StatusPill.darkenForLight(accentColor!));
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                      color: effectiveColor,
                    ),
                  ),
                ),
                if (subtitle != null && subtitle!.isNotEmpty) ...[
                  const SizedBox(width: 6),
                  Flexible(child: U30StatusPill(text: subtitle!)),
                ],
              ],
            ),
          ),
          if (trailing != null) ...[
            const SizedBox(width: 8),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// Unified tinted inline alert banner for info, warning, error, and success states.
class U30Banner extends StatelessWidget {
  const U30Banner({
    super.key,
    required this.color,
    required this.icon,
    required this.text,
    this.actionLabel,
    this.onAction,
    this.onDismiss,
    this.margin = const EdgeInsets.only(bottom: 10),
  });

  final Color color;
  final IconData icon;
  final String text;
  final String? actionLabel;
  final VoidCallback? onAction;
  final VoidCallback? onDismiss;
  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final scheme = Theme.of(context).colorScheme;
    return Container(
      margin: margin,
      padding: const EdgeInsets.fromLTRB(11, 8, 8, 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark ? 0.1 : 0.08),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Row(
        children: [
          Icon(icon, size: 17, color: color),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                fontSize: 12,
                color: isDark ? scheme.onSurface : const Color(0xFF1E293B),
              ),
            ),
          ),
          if (actionLabel != null && onAction != null)
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: color,
                minimumSize: const Size(0, 28),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              onPressed: onAction,
              child: Text(actionLabel!, style: const TextStyle(fontSize: 12)),
            ),
          if (onDismiss != null)
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: onDismiss,
              child: Padding(
                padding: const EdgeInsets.all(4),
                child: Icon(Icons.close_rounded, size: 15, color: color),
              ),
            ),
        ],
      ),
    );
  }
}
