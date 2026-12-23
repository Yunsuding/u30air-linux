# U30Air Linux Mobile App (`mobile-app/`)

Cross-platform Flutter companion client (current version **`v1.2.9+12`**, with Ed25519-signed update manifest verification) targeting **Android** (ready-to-install APK), **iOS** (unsigned IPA for self-signing), and **HarmonyOS NEXT** (unsigned HAP for self-signing via `-t lib/main_ohos.dart`).

Zero personal domains, IP addresses, Wi-Fi SSIDs, proxy node names, or signing keys are hardcoded or published in this directory.

## GitHub Release Package Signing Status

| Platform | GitHub Release Asset | Signing Status & Install Method |
|---|---|---|
| **Android** | `u30air-v*-arm64-v8a.apk` / `armeabi-v7a.apk` / `x86_64.apk` | Ready-to-install APK (choose `arm64-v8a` for modern phones). |
| **HarmonyOS NEXT** | `u30air-v*-ohos-unsigned.hap` | **Unsigned — self-signing required.** Sign with your own Huawei developer debug or enterprise internal-testing certificate (`.p12` + `.cer` + `.p7b`) before installing; no private or enterprise signature is uploaded to GitHub. See [HarmonyOS self-signing guide](docs/HARMONYOS_NEXT_ADAPTATION.md). |
| **iOS** | `u30air-v*-ios-unsigned.ipa` | **Unsigned — self-signing required.** Install via AltStore, SideStore, Sideloadly, or TrollStore using your own Apple ID / certificate. |

## Key Capabilities

- **Multi-device & offline-first UX**: Multi-endpoint probing/failover with `sessionEpoch` isolation, device-scoped SWR local snapshots (Overview, VPN, eSIM), compact unified VPN dashboard header (single-row action strip & integrated group tabs), and persistent 3-way theme (`system` / `light` / `dark`).
- **Network, power & operations**: Overview dashboard, VPN node switching & service restart, Tailscale status, dual-SIM / cellular controls, eUICC QR provisioning, SMS inbox with local keyword filtering, mark-all-read, and push retry/diagnostics.
- **VoWiFi voice, recording & bilingual translation**: Full-duplex VoWiFi calls resilient to transient `AppLifecycleState.inactive` focus loss (permission dialogs, notification shade), keep-screen-on during voice sessions (Android/iOS), Android/iOS audio interruption auto-disconnect & cleanup, local WAV recording/playback/re-transcribe/share, and real-time bilingual translation with PTT speaking & summary copy.
- **Links, migration & updates**: `u30air://` deep-link routing (`flutter_deeplinking_enabled="false"` / `FlutterDeepLinkingEnabled=False` so Flutter does not push duplicate shells), `U30CFG1` encrypted cross-phone config backup (PBKDF2-HMAC-SHA256 + HMAC-CTR + Encrypt-then-MAC, excluding passwords/tokens), and an optional self-hosted HTTPS update center & SideStore source configured at build time via `--dart-define=U30_UPDATE_MANIFEST_URL=...`.

## Connecting Without Installing Tailscale on Phones

1. **Remote (Recommended): Own-Domain HTTPS**
   - Point your domain (reverse proxy / Tunnel / ACME cert) to the device's `u30air-panel` listener.
   - Add the domain to `U30_ALLOWED_HOSTS` on the device so the `Host` guard permits requests.
   - Mobile devices connect over standard OS-trusted HTTPS — works identically on Android, iOS, and HarmonyOS NEXT **without Tailscale installed**.
2. **Local / Offline: Built-in Native HTTPS (`:8443`)**
   - `u30air-panel` listens on `:8443` by default (keeping `:8080` for local management/health checks).
   - If `/etc/mu300/tls/cert.pem` and `/etc/mu300/tls/key.pem` exist, they are loaded and hot-reloaded automatically.
   - Otherwise, `u30air-panel` generates a persistent ECDSA P-256 self-signed certificate. Retrieve its SHA-256 fingerprint out-of-band via SSH:
     ```bash
     /opt/mu300/bin/u30air-panel tls-fingerprint
     ```
   - Enter that 64-hex fingerprint in the App's endpoint config to enable strict certificate pinning.
3. **Optional Reverse-Proxy Header**
   - `ServerEndpoint.customHeaders` supports adding a custom access header when fronting your own domain behind a gateway.

## Build & Release Workflows

### Android Release APK (Split-ABI)
Locally (with Flutter `>=3.27.0`, JDK 17, Android SDK & NDK `27.0.12077973`):
```bash
cd mobile-app
flutter create --platforms=android --org io.u30air --project-name u30air_app /tmp/u30_scaffold
cp -R /tmp/u30_scaffold/android ./android
python3 tool/patch_platforms.py --android --root .
python3 tool/patch_branding.py --android --root .
flutter pub get && flutter analyze && flutter test -j 4
flutter build apk --release --split-per-abi
```
- `tool/patch_platforms.py --android` injects native Kotlin bridges (`tool/native/android/*.kt`), `FileProvider`, `REQUEST_INSTALL_PACKAGES`, pinned `ndkVersion`, and `flutter_deeplinking_enabled="false"`.
- Keep signing credentials in a local gitignored `android/key.properties` referencing a keystore outside the repository; clean checkouts fall back to debug signing.

### iOS Unsigned IPA (Self-Signing)
On macOS with Xcode & Flutter installed:
```bash
bash mobile-app/tool/build_ios_unsigned_ipa.sh
```
- Runs `tool/patch_platforms.py --ios` (sets `FlutterDeepLinkingEnabled=False`, injects `tool/native/ios/VoiceAudioBridge.swift`, updates `Info.plist`/`AppDelegate.swift`/`project.pbxproj`) and `tool/patch_branding.py --ios`.
- Builds `flutter build ios --release --no-codesign`, wraps `Payload/Runner.app`, and outputs `build/ios/u30air-ios-unsigned.ipa`.
- Install with AltStore, SideStore, Sideloadly, or TrollStore (`NSAllowsLocalNetworking` permits LAN traffic; prefer HTTPS for remote access).

### HarmonyOS NEXT (`-t lib/main_ohos.dart`)
Platform capabilities are isolated behind abstract Dart interfaces in `lib/core/platform/platform_adapters.dart`, with ArkTS bridge implementations under `tool/native/ohos/`:
- `EntryAbility.ets` (engine attach & `u30air://` `want.uri` routing)
- `VoiceAudioBridgePlugin.ets` (`@kit.AudioKit` voice bridge & deep-link channel)
- `QrScannerBridgePlugin.ets` (ScanKit QR scanner)
- `RecordingPlayerBridgePlugin.ets` (local recording playback)

Keep a dedicated OHOS staging directory with `flutter_secure_storage_ohos` (and without `mobile_scanner`), and build with the OpenHarmony SIG Flutter SDK using `-t lib/main_ohos.dart`.

### Multi-Platform Release & Update Feed Helpers
- `tool/release_all.py`: Orchestrates version updates (`pubspec.yaml` + `lib/core/config/app_build_info.dart`), tests, `patch_platforms.py --android`, Android/OHOS (emitting both `*-ohos-unsigned.hap` and optional local enterprise-signed HAP)/remote-macOS-iOS builds, and optional private OTA upload.
- `tool/publish_app_release.py`: Generates `manifest.json`, SideStore `source.json`, and optional HarmonyOS enterprise `ohos-manifest.json5` + `ohos-install.html` with SHA-256 digests and uploads atomically to your private HTTPS server.
- `tool/publish_github_app_release.py`: Publishes public GitHub Release assets containing **Android APKs, unsigned `*-ohos-unsigned.hap`, and unsigned `*-ios-unsigned.ipa` only** (explicitly refusing any signed HAP). All hosts, paths, and URLs are supplied exclusively via CLI flags, environment variables, or a local gitignored `.env`.

## Verification

```bash
# In mobile-app/
flutter analyze && flutter test -j 4

# From repository root
python3 -m unittest discover -s mobile-app/tool -p "test_*.py" -v
```
