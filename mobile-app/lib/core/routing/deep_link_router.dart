class U30DeepLinkTarget {
  const U30DeepLinkTarget({required this.tabIndex, this.commSubTab});

  final int tabIndex;
  final int? commSubTab;
}

/// Parses `u30air://` notification and shortcut URLs into in-app navigation targets.
U30DeepLinkTarget? parseU30DeepLink(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final uri = Uri.tryParse(trimmed);
  if (uri == null || uri.scheme.toLowerCase() != 'u30air') return null;

  final host = uri.host.toLowerCase();
  final segs = uri.pathSegments
      .map((s) => s.trim().toLowerCase())
      .where((s) => s.isNotEmpty)
      .toList();

  if (host == 'call' || host == 'dialer') {
    return const U30DeepLinkTarget(tabIndex: 2, commSubTab: 1);
  }
  if (host == 'sms' || host == 'inbox') {
    return const U30DeepLinkTarget(tabIndex: 2, commSubTab: 0);
  }
  if (host == 'vowifi') {
    return const U30DeepLinkTarget(tabIndex: 2, commSubTab: 2);
  }
  if (host == 'comm') {
    final first = segs.isNotEmpty ? segs.first : '';
    switch (first) {
      case 'dialer':
      case 'call':
        return const U30DeepLinkTarget(tabIndex: 2, commSubTab: 1);
      case 'vowifi':
        return const U30DeepLinkTarget(tabIndex: 2, commSubTab: 2);
      case 'sms':
      case 'inbox':
      case '':
        return const U30DeepLinkTarget(tabIndex: 2, commSubTab: 0);
      default:
        return const U30DeepLinkTarget(tabIndex: 2);
    }
  }
  switch (host) {
    case 'overview':
    case 'home':
      return const U30DeepLinkTarget(tabIndex: 0);
    case 'vpn':
      return const U30DeepLinkTarget(tabIndex: 1);
    case 'esim':
      return const U30DeepLinkTarget(tabIndex: 3);
    case 'more':
    case 'settings':
      return const U30DeepLinkTarget(tabIndex: 4);
    default:
      return null;
  }
}
