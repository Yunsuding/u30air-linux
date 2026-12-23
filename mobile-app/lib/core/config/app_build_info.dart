/// Build-time app version constants and optional update feed override.
///
/// The repository never hardcodes any private update domain; release builds
/// inject `--dart-define=U30_UPDATE_MANIFEST_URL=https://.../manifest.json`.
class AppBuildInfo {
  const AppBuildInfo._();

  static const String version = '1.2.10';
  static const int buildNumber = 13;
  static const String displayVersion = 'v$version';
  static const String defaultUpdateManifestUrl = String.fromEnvironment(
    'U30_UPDATE_MANIFEST_URL',
    defaultValue: '',
  );
  static const String defaultUpdateManifestPubKey = String.fromEnvironment(
    'U30_UPDATE_MANIFEST_PUBKEY',
    defaultValue: '',
  );
}
