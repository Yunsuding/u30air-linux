#!/usr/bin/env bash
# Build an unsigned iOS .ipa (for AltStore / SideStore / TrollStore self-signing) on macOS.
# Usage (from repo root or mobile-app/): bash mobile-app/tool/build_ios_unsigned_ipa.sh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$APP_DIR"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: iOS IPA build requires macOS (Darwin)." >&2
  exit 1
fi

for cmd in flutter xcodebuild python3 zip unzip shasum; do
  command -v "$cmd" >/dev/null 2>&1 || {
    echo "ERROR: Missing required command: $cmd" >&2
    exit 1
  }
done

if [[ -e ios && ! -d ios/Runner.xcodeproj ]]; then
  echo "ERROR: Existing ios/ directory is incomplete (missing ios/Runner.xcodeproj). Remove or repair ios/ first." >&2
  exit 1
fi

if [[ ! -d ios/Runner.xcodeproj ]]; then
  TMP_SCAFFOLD="$(mktemp -d "${TMPDIR:-/tmp}/u30_ios_scaffold.XXXXXX")"
  trap 'rm -rf "$TMP_SCAFFOLD"' EXIT
  flutter create --platforms=ios --org io.u30air --project-name u30air_app "$TMP_SCAFFOLD/proj"
  cp -R "$TMP_SCAFFOLD/proj/ios" ./ios
  rm -rf "$TMP_SCAFFOLD"
  trap - EXIT
fi

python3 tool/patch_platforms.py --ios --root .
python3 tool/patch_branding.py --ios --root .

flutter pub get
BUILD_ARGS=(build ios --release --no-codesign)
if [[ -n "${U30_UPDATE_MANIFEST_URL:-}" ]]; then
  BUILD_ARGS+=("--dart-define=U30_UPDATE_MANIFEST_URL=${U30_UPDATE_MANIFEST_URL}")
fi
if [[ -n "${U30_UPDATE_MANIFEST_PUBKEY:-}" ]]; then
  BUILD_ARGS+=("--dart-define=U30_UPDATE_MANIFEST_PUBKEY=${U30_UPDATE_MANIFEST_PUBKEY}")
fi
flutter "${BUILD_ARGS[@]}"

STAGE_DIR="build/ios/ipa_stage"
OUT_IPA="build/ios/u30air-ios-unsigned.ipa"
rm -rf "$STAGE_DIR" "$OUT_IPA"
mkdir -p "$STAGE_DIR/Payload"
cp -R build/ios/iphoneos/Runner.app "$STAGE_DIR/Payload/"

EXE_NAME="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$STAGE_DIR/Payload/Runner.app/Info.plist")"
test -x "$STAGE_DIR/Payload/Runner.app/$EXE_NAME"

(cd "$STAGE_DIR" && zip -qry ../u30air-ios-unsigned.ipa Payload)
IPA_ENTRIES="$(unzip -Z1 "$OUT_IPA")"
grep -Fxq 'Payload/Runner.app/Info.plist' <<< "$IPA_ENTRIES"
grep -Fxq "Payload/Runner.app/$EXE_NAME" <<< "$IPA_ENTRIES"

BYTES="$(wc -c < "$OUT_IPA" | tr -d ' ')"
SHA256="$(shasum -a 256 "$OUT_IPA" | awk '{print $1}')"
echo "IPA_PATH=$APP_DIR/$OUT_IPA"
echo "IPA_BYTES=$BYTES"
echo "IPA_SHA256=$SHA256"
