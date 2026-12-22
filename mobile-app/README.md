# U30Air Linux Mobile App (`mobile-app/`)

Cross-platform Flutter companion client targeting **Android**, **iOS (unsigned IPA for self-signing)**, and **HarmonyOS NEXT 7.0 (`ohos/` adapter architecture)**.

Zero personal domains, IP addresses, Wi-Fi SSIDs, or proxy node names are hardcoded in this directory.

## Connecting Without Installing Tailscale on Phones

1. **Remote (Recommended): Own-Domain HTTPS**
   - Point your domain (reverse proxy / Tunnel / ACME cert) to the device's `u30air-panel` listener.
   - Add the domain to `U30_ALLOWED_HOSTS` on the device so the `Host` guard permits requests.
   - Mobile devices connect over standard OS-trusted HTTPS — works identically on Android, iOS, and HarmonyOS NEXT 7.0 **without Tailscale installed**.
2. **Local / Offline: Built-in Native HTTPS (`:8443`)**
   - `u30air-panel` now listens on `:8443` by default (keeping `:8080` for local health checks).
   - If `/etc/mu300/tls/cert.pem` and `/etc/mu300/tls/key.pem` exist, they are loaded and hot-reloaded automatically.
   - Otherwise, `u30air-panel` generates a persistent ECDSA P-256 self-signed certificate. Retrieve its SHA-256 fingerprint out-of-band via SSH:
     ```bash
     /opt/mu300/bin/u30air-panel tls-fingerprint
     ```
   - Enter that 64-hex fingerprint in the App's endpoint config to enable strict certificate pinning.
3. **Optional Reverse-Proxy Header**
   - `ServerEndpoint.customHeaders` supports adding a custom access header when fronting your own domain behind a gateway.

## Build Workflows

### Android Release APK (Android & HarmonyOS 4.x)
Automated via `.github/workflows/mobile-app.yml` (`android-and-tests`). Locally (with Flutter `>=3.27.0`, JDK 17, Android SDK):
```bash
cd mobile-app
flutter create --platforms=android --org io.u30air --project-name u30air_app /tmp/u30_scaffold
cp -R /tmp/u30_scaffold/android ./android
python3 tool/patch_platforms.py --android
flutter pub get && flutter analyze && flutter test && flutter build apk --release
```

### iOS Unsigned IPA (Self-Signing)
Automated via `.github/workflows/mobile-app.yml` (`ios-unsigned-ipa` on `macos-latest`):
- Builds `build/ios/iphoneos/Runner.app` with `flutter build ios --release --no-codesign`
- Wraps into `Payload/Runner.app` and zips to `u30air-ios-unsigned.ipa`
- Install with AltStore, SideStore, Sideloadly, or TrollStore (note: `NSAllowsLocalNetworking` allows local LAN traffic; prefer HTTPS for remote access).

### HarmonyOS NEXT 7.0 (`ohos/`)
All platform-specific capabilities are isolated behind abstract Dart interfaces in `lib/core/platform/platform_adapters.dart`:
- `SecureVault` → bind ArkTS HUKS `MethodChannel` on `ohos/`
- `QrScannerBridge` → bind HarmonyOS ScanKit on `ohos/`
- `VoiceAudioEngine` → bind `OHAudio` low-latency PCM engine on `ohos/`
- `ExternalBrowserBridge` → bind `Want` / system browser launcher on `ohos/`
- `TransportTunnelAdapter` → optional extension seam if a userspace tunnel is ever added

Build on a HarmonyOS NEXT machine using the OpenHarmony SIG Flutter SDK after attaching the `ohos/` platform directory.
