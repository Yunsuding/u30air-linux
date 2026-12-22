const List<({String value, String label})> kWifiCountryOptions = [
  (value: 'CN', label: 'CN 中国大陆 (149-165)'),
  (value: 'US', label: 'US 美国 (全频段)'),
  (value: 'SG', label: 'SG 新加坡 (全频段)'),
  (value: 'JP', label: 'JP 日本 (室内 36-48)'),
  (value: 'DE', label: 'DE 欧洲/德国'),
  (value: 'TR', label: 'TR 默认兼容 (36-48)'),
];

/// Matches `u30air-webui/web/modules/lan_wifi.js:442-482` channel rules.
List<({String value, String label})> wifiChannelOptions(
  String band,
  String country,
) {
  final cc = country.trim().toUpperCase();
  if (band == '2.4') {
    return const [
      (value: 'auto', label: 'auto (自动选择信道)'),
      (value: '1', label: '1 (2412 MHz · 推荐)'),
      (value: '6', label: '6 (2437 MHz · 推荐)'),
      (value: '11', label: '11 (2462 MHz · 推荐)'),
      (value: '2', label: '2'),
      (value: '3', label: '3'),
      (value: '4', label: '4'),
      (value: '5', label: '5'),
      (value: '7', label: '7'),
      (value: '8', label: '8'),
      (value: '9', label: '9'),
      (value: '10', label: '10'),
      (value: '12', label: '12'),
      (value: '13', label: '13'),
    ];
  }
  if (cc == 'JP' || cc == 'TR') {
    return const [
      (value: 'auto', label: 'auto (自动选择 36-48)'),
      (value: '36', label: '36 (5180 MHz)'),
      (value: '40', label: '40 (5200 MHz)'),
      (value: '44', label: '44 (5220 MHz)'),
      (value: '48', label: '48 (5240 MHz)'),
    ];
  }
  return const [
    (value: 'auto', label: 'auto (自动选择信道)'),
    (value: '149', label: '149 · 5745 MHz'),
    (value: '153', label: '153 · 5765 MHz'),
    (value: '157', label: '157 · 5785 MHz'),
    (value: '161', label: '161 · 5805 MHz'),
    (value: '165', label: '165 · 5825 MHz (20MHz)'),
    (value: '36', label: '36 · 5180 MHz (室内)'),
    (value: '40', label: '40 (5200 MHz)'),
    (value: '44', label: '44 (5220 MHz)'),
    (value: '48', label: '48 (5240 MHz)'),
  ];
}

class WifiHotspotState {
  const WifiHotspotState({
    this.loading = false,
    this.busy = false,
    this.wifiKnown = false,
    this.enabled,
    this.ssid = '',
    this.band = '5',
    this.country = 'CN',
    this.channel = 'auto',
    this.channelLive = '',
    this.configVersion = 0,
    this.powerOutcomeUnknown = false,
    this.error,
    this.notice,
  });

  final bool loading;
  final bool busy;
  final bool wifiKnown;
  final bool? enabled;
  final String ssid;
  final String band;
  final String country;
  final String channel;
  final String channelLive;
  final int configVersion;
  final bool powerOutcomeUnknown;
  final String? error;
  final String? notice;

  WifiHotspotState copyWith({
    bool? loading,
    bool? busy,
    bool? wifiKnown,
    bool? enabled,
    bool clearEnabled = false,
    String? ssid,
    String? band,
    String? country,
    String? channel,
    String? channelLive,
    int? configVersion,
    bool? powerOutcomeUnknown,
    String? error,
    bool clearError = false,
    String? notice,
    bool clearNotice = false,
  }) {
    return WifiHotspotState(
      loading: loading ?? this.loading,
      busy: busy ?? this.busy,
      wifiKnown: wifiKnown ?? this.wifiKnown,
      enabled: clearEnabled ? null : (enabled ?? this.enabled),
      ssid: ssid ?? this.ssid,
      band: band ?? this.band,
      country: country ?? this.country,
      channel: channel ?? this.channel,
      channelLive: channelLive ?? this.channelLive,
      configVersion: configVersion ?? this.configVersion,
      powerOutcomeUnknown: powerOutcomeUnknown ?? this.powerOutcomeUnknown,
      error: clearError ? null : (error ?? this.error),
      notice: clearNotice ? null : (notice ?? this.notice),
    );
  }
}
