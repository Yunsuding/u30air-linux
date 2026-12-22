import 'package:flutter/widgets.dart';

/// Shared navigator key used by platform adapters (such as native camera QR scanning)
/// without coupling Riverpod state controllers to BuildContext.
final GlobalKey<NavigatorState> appNavigatorKey = GlobalKey<NavigatorState>();
