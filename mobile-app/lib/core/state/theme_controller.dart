import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'connection_controller.dart';

const String kThemeModeVaultKey = 'u30_theme_mode';

final appThemeModeProvider =
    NotifierProvider<AppThemeModeController, ThemeMode>(
  AppThemeModeController.new,
);

String encodeThemeMode(ThemeMode mode) {
  switch (mode) {
    case ThemeMode.light:
      return 'light';
    case ThemeMode.system:
      return 'system';
    case ThemeMode.dark:
      return 'dark';
  }
}

ThemeMode decodeThemeMode(String? raw) {
  switch ((raw ?? '').trim().toLowerCase()) {
    case 'light':
      return ThemeMode.light;
    case 'system':
      return ThemeMode.system;
    default:
      return ThemeMode.dark;
  }
}

class AppThemeModeController extends Notifier<ThemeMode> {
  bool _loaded = false;

  @override
  ThemeMode build() => ThemeMode.dark;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final raw = await ref
          .read(secureVaultProvider)
          .readMetadata(kThemeModeVaultKey);
      if (raw != null && raw.trim().isNotEmpty) {
        state = decodeThemeMode(raw);
      }
    } catch (_) {
      // Fall back to dark mode if vault is unavailable.
    }
  }

  Future<void> setMode(ThemeMode mode) async {
    state = mode;
    _loaded = true;
    try {
      await ref
          .read(secureVaultProvider)
          .writeMetadata(kThemeModeVaultKey, encodeThemeMode(mode));
    } catch (_) {
      // Keep in-memory selection if persistence fails.
    }
  }

  Future<void> toggleDarkLight() =>
      setMode(state == ThemeMode.dark ? ThemeMode.light : ThemeMode.dark);
}
