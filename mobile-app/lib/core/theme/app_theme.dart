import 'package:flutter/material.dart';

/// Shared design tokens matching Overview and VPN Scheme A dashboard language.
abstract final class U30Colors {
  // Dark surface & border tokens
  static const Color darkScaffoldBg = Color(0xFF0B0F19);
  static const Color darkNavBg = Color(0xFF0E1525);
  static const Color darkNavBorder = Color(0xFF1A253B);
  static const Color darkCardBg = Color(0xFF131B2B);
  static const Color darkCardBorder = Color(0xFF1F2B44);
  static const Color darkInsetBg = Color(0xFF0C1322);
  static const Color darkInsetBorder = Color(0xFF23314C);
  static const Color darkNeutralBtnBg = Color(0xFF182235);
  static const Color darkNeutralBtnBorder = Color(0xFF263552);
  static const Color darkSegTrackBg = Color(0xFF111928);
  static const Color darkSegActiveBg = Color(0xFF1D3447);
  static const Color darkSegActiveFg = Color(0xFF67E8F9);
  static const Color darkDivider = Color(0xFF1E2A42);
  static const Color darkTextPrimary = Color(0xFFF1F5F9);
  static const Color darkTextBody = Color(0xFFCBD5E1);
  static const Color darkTextSecondary = Color(0xFF94A3B8);
  static const Color darkTextMuted = Color(0xFF64748B);
  static const Color darkSheetBg = Color(0xFF111827);
  static const Color darkPopupBg = Color(0xFF151E30);
  static const Color darkSnackBg = Color(0xFF1A2438);

  // Light surface & border tokens
  static const Color lightScaffoldBg = Color(0xFFF3F6FA);
  static const Color lightCardBg = Color(0xFFFFFFFF);
  static const Color lightCardBorder = Color(0xFFE2E8F0);
  static const Color lightInsetBg = Color(0xFFF8FAFC);
  static const Color lightInsetBorder = Color(0xFFCBD5E1);
  static const Color lightNeutralBtnBg = Color(0xFFF1F5F9);
  static const Color lightNeutralBtnBorder = Color(0xFFCBD5E1);
  static const Color lightSegTrackBg = Color(0xFFE9EFF6);
  static const Color lightSegActiveBg = Color(0xFFFFFFFF);
  static const Color lightSegActiveFg = Color(0xFF0E7490);
  static const Color lightDivider = Color(0xFFE2E8F0);
  static const Color lightTextPrimary = Color(0xFF0F172A);
  static const Color lightTextBody = Color(0xFF334155);
  static const Color lightTextSecondary = Color(0xFF64748B);

  // Shared semantic accents
  static const Color primarySolid = Color(0xFF0E7490);
  static const Color accentCyan = Color(0xFF22D3EE);
  static const Color indigo = Color(0xFF818CF8);
  static const Color emerald = Color(0xFF34D399);
  static const Color emeraldDeep = Color(0xFF10B981);
  static const Color teal = Color(0xFF2DD4BF);
  static const Color amber = Color(0xFFFBBF24);
  static const Color amberDeep = Color(0xFFF59E0B);
  static const Color rose = Color(0xFFFB7185);
}

/// Unified dark and light Material 3 theme definitions for U30Air Linux.
abstract final class U30AppTheme {
  static ThemeData dark() => _build(Brightness.dark);

  static ThemeData light() => _build(Brightness.light);

  static ThemeData _build(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    final scaffoldBg =
        isDark ? U30Colors.darkScaffoldBg : U30Colors.lightScaffoldBg;
    final cardBg = isDark ? U30Colors.darkCardBg : U30Colors.lightCardBg;
    final cardBorder =
        isDark ? U30Colors.darkCardBorder : U30Colors.lightCardBorder;
    final insetBg = isDark ? U30Colors.darkInsetBg : U30Colors.lightInsetBg;
    final insetBorder =
        isDark ? U30Colors.darkInsetBorder : U30Colors.lightInsetBorder;
    final dividerColor =
        isDark ? U30Colors.darkDivider : U30Colors.lightDivider;
    final textPrimary =
        isDark ? U30Colors.darkTextPrimary : U30Colors.lightTextPrimary;
    final textBody = isDark ? U30Colors.darkTextBody : U30Colors.lightTextBody;
    final textSecondary =
        isDark ? U30Colors.darkTextSecondary : U30Colors.lightTextSecondary;
    final textMuted = isDark ? U30Colors.darkTextMuted : U30Colors.lightTextSecondary;
    final accent = isDark ? U30Colors.accentCyan : U30Colors.primarySolid;
    final segActiveBg =
        isDark ? U30Colors.darkSegActiveBg : U30Colors.lightSegActiveBg;
    final segActiveFg =
        isDark ? U30Colors.darkSegActiveFg : U30Colors.lightSegActiveFg;

    final baseScheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF06B6D4),
      secondary: const Color(0xFF4F46E5),
      brightness: brightness,
    );

    final colorScheme = isDark
        ? baseScheme.copyWith(
            primary: U30Colors.primarySolid,
            onPrimary: Colors.white,
            primaryContainer: const Color(0xFF143447),
            onPrimaryContainer: const Color(0xFF67E8F9),
            secondary: U30Colors.indigo,
            onSecondary: Colors.white,
            secondaryContainer: const Color(0xFF182438),
            onSecondaryContainer: const Color(0xFFDCE7F7),
            error: U30Colors.rose,
            onError: const Color(0xFF1E1016),
            surface: U30Colors.darkCardBg,
            onSurface: U30Colors.darkTextPrimary,
            onSurfaceVariant: U30Colors.darkTextSecondary,
            surfaceContainerLowest: U30Colors.darkScaffoldBg,
            surfaceContainerLow: const Color(0xFF111827),
            surfaceContainer: U30Colors.darkCardBg,
            surfaceContainerHigh: U30Colors.darkNeutralBtnBg,
            surfaceContainerHighest: U30Colors.darkDivider,
            outline: const Color(0xFF2B3B59),
            outlineVariant: U30Colors.darkCardBorder,
          )
        : baseScheme.copyWith(
            primary: U30Colors.primarySolid,
            onPrimary: Colors.white,
            primaryContainer: const Color(0xFFE0F2FE),
            onPrimaryContainer: const Color(0xFF0E7490),
            secondary: const Color(0xFF4F46E5),
            onSecondary: Colors.white,
            secondaryContainer: const Color(0xFFEFF4FA),
            onSecondaryContainer: const Color(0xFF1E293B),
            error: const Color(0xFFE11D48),
            onError: Colors.white,
            surface: U30Colors.lightCardBg,
            onSurface: U30Colors.lightTextPrimary,
            onSurfaceVariant: U30Colors.lightTextSecondary,
            surfaceContainerLowest: U30Colors.lightCardBg,
            surfaceContainerLow: const Color(0xFFF8FAFC),
            surfaceContainer: const Color(0xFFF1F5F9),
            surfaceContainerHigh: const Color(0xFFE9EFF6),
            surfaceContainerHighest: const Color(0xFFE2E8F0),
            outline: const Color(0xFFCBD5E1),
            outlineVariant: U30Colors.lightCardBorder,
          );

    OutlineInputBorder inputBorder(Color color, {double width = 1}) {
      return OutlineInputBorder(
        borderRadius: BorderRadius.circular(10),
        borderSide: BorderSide(color: color, width: width),
      );
    }

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: scaffoldBg,
      dividerColor: dividerColor,
      textTheme: TextTheme(
        titleLarge: TextStyle(
          fontSize: 17,
          fontWeight: FontWeight.w700,
          color: textPrimary,
          letterSpacing: -0.2,
        ),
        titleMedium: TextStyle(
          fontSize: 14.5,
          fontWeight: FontWeight.w700,
          color: textPrimary,
        ),
        titleSmall: TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          color: textPrimary,
        ),
        bodyLarge: TextStyle(
          fontSize: 13.5,
          fontWeight: FontWeight.w400,
          color: textPrimary,
          height: 1.4,
        ),
        bodyMedium: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w400,
          color: textBody,
          height: 1.4,
        ),
        bodySmall: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w400,
          color: textSecondary,
          height: 1.35,
        ),
        labelLarge: TextStyle(
          fontSize: 12.5,
          fontWeight: FontWeight.w600,
          color: textPrimary,
        ),
        labelMedium: TextStyle(
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
          color: textSecondary,
        ),
        labelSmall: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: textMuted,
        ),
      ),
      appBarTheme: AppBarTheme(
        backgroundColor: scaffoldBg,
        foregroundColor: textPrimary,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w700,
          color: textPrimary,
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor:
            isDark ? U30Colors.darkNavBg : U30Colors.lightCardBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        height: 64,
        indicatorColor:
            isDark ? const Color(0xFF143245) : const Color(0xFFE0F2FE),
        indicatorShape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
        ),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return IconThemeData(
            size: 22,
            color: selected ? accent : textMuted,
          );
        }),
        labelTextStyle: WidgetStateProperty.resolveWith((states) {
          final selected = states.contains(WidgetState.selected);
          return TextStyle(
            fontSize: 11,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: selected ? segActiveFg : textMuted,
          );
        }),
      ),
      cardTheme: CardThemeData(
        color: cardBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        margin: EdgeInsets.zero,
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: cardBorder, width: 1),
        ),
      ),
      // Note: Do NOT override backgroundColor here so FilledButton.tonal retains
      // its secondaryContainer surface from colorScheme.
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          elevation: 0,
          minimumSize: const Size(0, 40),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
          ),
          textStyle: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: ButtonStyle(
          elevation: const WidgetStatePropertyAll(0),
          minimumSize: const WidgetStatePropertyAll(Size(0, 38)),
          padding: const WidgetStatePropertyAll(
            EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          ),
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return Colors.transparent;
            }
            return isDark ? const Color(0xFF162033) : U30Colors.lightCardBg;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.disabled)) {
              return textMuted.withValues(alpha: 0.6);
            }
            return isDark ? const Color(0xFFDCE7F7) : const Color(0xFF1E293B);
          }),
          side: WidgetStateProperty.resolveWith((states) {
            final border = states.contains(WidgetState.disabled)
                ? cardBorder.withValues(alpha: 0.5)
                : (isDark
                    ? U30Colors.darkNeutralBtnBorder
                    : U30Colors.lightNeutralBtnBorder);
            return BorderSide(color: border, width: 1);
          }),
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: accent,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
          ),
          textStyle: const TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: insetBg,
        isDense: true,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        border: inputBorder(insetBorder),
        enabledBorder: inputBorder(insetBorder),
        focusedBorder: inputBorder(accent, width: 1.4),
        disabledBorder: inputBorder(cardBorder.withValues(alpha: 0.65)),
        errorBorder: inputBorder(U30Colors.rose),
        focusedErrorBorder: inputBorder(U30Colors.rose, width: 1.4),
        labelStyle: TextStyle(fontSize: 12.5, color: textSecondary),
        floatingLabelStyle: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: accent,
        ),
        hintStyle: TextStyle(fontSize: 12.5, color: textMuted),
        helperStyle: TextStyle(fontSize: 11, color: textMuted),
        errorStyle: const TextStyle(fontSize: 11, color: U30Colors.rose),
      ),
      chipTheme: ChipThemeData(
        showCheckmark: false,
        backgroundColor:
            isDark ? const Color(0xFF131C2E) : U30Colors.lightNeutralBtnBg,
        selectedColor:
            isDark ? const Color(0xFF143245) : const Color(0xFFE0F2FE),
        disabledColor:
            isDark ? const Color(0xFF101726) : const Color(0xFFF1F5F9),
        surfaceTintColor: Colors.transparent,
        side: WidgetStateBorderSide.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return BorderSide(
              color: accent.withValues(alpha: 0.55),
              width: 1,
            );
          }
          return BorderSide(
            color: isDark
                ? const Color(0xFF24324D)
                : U30Colors.lightCardBorder,
            width: 1,
          );
        }),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(9),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        labelPadding: const EdgeInsets.symmetric(horizontal: 4),
        labelStyle: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: WidgetStateColor.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return segActiveFg;
            }
            if (states.contains(WidgetState.disabled)) {
              return textMuted;
            }
            return textBody;
          }),
        ),
        secondaryLabelStyle: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: segActiveFg,
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: ButtonStyle(
          elevation: const WidgetStatePropertyAll(0),
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          shape: WidgetStatePropertyAll(
            RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          side: WidgetStatePropertyAll(BorderSide(color: cardBorder, width: 1)),
          backgroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return segActiveBg;
            }
            return isDark ? U30Colors.darkSegTrackBg : U30Colors.lightSegTrackBg;
          }),
          foregroundColor: WidgetStateProperty.resolveWith((states) {
            if (states.contains(WidgetState.selected)) {
              return segActiveFg;
            }
            return textSecondary;
          }),
          textStyle: const WidgetStatePropertyAll(
            TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600),
          ),
        ),
      ),
      switchTheme: SwitchThemeData(
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return states.contains(WidgetState.disabled)
                ? U30Colors.primarySolid.withValues(alpha: 0.45)
                : U30Colors.primarySolid;
          }
          return isDark ? const Color(0xFF1E293B) : const Color(0xFFCBD5E1);
        }),
        thumbColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.white;
          }
          return isDark ? const Color(0xFF94A3B8) : Colors.white;
        }),
        trackOutlineColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) {
            return Colors.transparent;
          }
          return isDark ? const Color(0xFF334155) : const Color(0xFFCBD5E1);
        }),
        trackOutlineWidth: const WidgetStatePropertyAll(1),
      ),
      floatingActionButtonTheme: FloatingActionButtonThemeData(
        backgroundColor: U30Colors.primarySolid,
        foregroundColor: Colors.white,
        elevation: 2,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
        ),
        extendedTextStyle: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor:
            isDark ? U30Colors.darkSheetBg : U30Colors.lightCardBg,
        surfaceTintColor: Colors.transparent,
        dragHandleColor:
            isDark ? const Color(0xFF334155) : const Color(0xFFCBD5E1),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: cardBg,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: cardBorder, width: 1),
        ),
        titleTextStyle: TextStyle(
          fontSize: 16,
          fontWeight: FontWeight.w700,
          color: textPrimary,
        ),
        contentTextStyle: TextStyle(
          fontSize: 13,
          color: textBody,
          height: 1.45,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: isDark ? U30Colors.darkPopupBg : U30Colors.lightCardBg,
        surfaceTintColor: Colors.transparent,
        elevation: 4,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(
            color: isDark
                ? const Color(0xFF24324D)
                : U30Colors.lightCardBorder,
            width: 1,
          ),
        ),
      ),
      dividerTheme: DividerThemeData(
        color: dividerColor,
        thickness: 1,
        space: 1,
      ),
      listTileTheme: ListTileThemeData(
        titleTextStyle: TextStyle(
          fontSize: 14,
          fontWeight: FontWeight.w600,
          color: textPrimary,
        ),
        subtitleTextStyle: TextStyle(
          fontSize: 11.5,
          color: textSecondary,
        ),
        iconColor: textSecondary,
      ),
      expansionTileTheme: const ExpansionTileThemeData(
        shape: Border(),
        collapsedShape: Border(),
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: accent,
        linearTrackColor:
            isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
        borderRadius: BorderRadius.circular(999),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor:
            isDark ? U30Colors.darkSnackBg : const Color(0xFF0F172A),
        contentTextStyle: const TextStyle(
          fontSize: 12.5,
          color: U30Colors.darkTextPrimary,
        ),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
        ),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: accent,
        inactiveTrackColor:
            isDark ? const Color(0xFF1E293B) : const Color(0xFFE2E8F0),
        thumbColor: Colors.white,
        overlayColor: accent.withValues(alpha: 0.16),
      ),
    );
  }
}
