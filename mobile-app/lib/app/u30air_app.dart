import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/state/theme_controller.dart';
import '../core/theme/app_theme.dart';
import 'navigator_key.dart';
import 'shell_page.dart';

/// Shared plugin-free app root imported by both Android/iOS (`lib/main.dart`)
/// and HarmonyOS NEXT (`lib/main_ohos.dart`) entrypoints.
class U30AirApp extends ConsumerStatefulWidget {
  const U30AirApp({super.key});

  @override
  ConsumerState<U30AirApp> createState() => _U30AirAppState();
}

class _U30AirAppState extends ConsumerState<U30AirApp> {
  @override
  void initState() {
    super.initState();
    Future.microtask(() {
      if (mounted) {
        ref.read(appThemeModeProvider.notifier).load();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final themeMode = ref.watch(appThemeModeProvider);
    final platformBrightness =
        WidgetsBinding.instance.platformDispatcher.platformBrightness;
    final isDark = themeMode == ThemeMode.dark ||
        (themeMode == ThemeMode.system &&
            platformBrightness == Brightness.dark);

    return MaterialApp(
      title: 'U30Air Linux',
      navigatorKey: appNavigatorKey,
      debugShowCheckedModeBanner: false,
      themeMode: themeMode,
      theme: U30AppTheme.light(),
      darkTheme: U30AppTheme.dark(),
      home: AppShellPage(
        isDark: isDark,
        themeMode: themeMode,
        onToggleTheme: () =>
            ref.read(appThemeModeProvider.notifier).toggleDarkLight(),
        onSelectThemeMode: (mode) =>
            ref.read(appThemeModeProvider.notifier).setMode(mode),
      ),
    );
  }
}
