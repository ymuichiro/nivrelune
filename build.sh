#!/bin/bash
# Run at repository root. candidate compiles the release code without access to keys.
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)/$(uname -m)" == Darwin/arm64 ]] || { echo "Apple Silicon Mac が必要です。" >&2; exit 1; }
mode="${1:-local}"
export NL_BATCH="${NL_BATCH:-3}" MACOSX_DEPLOYMENT_TARGET=15.0 ORT_DISABLE_TELEMETRY=1
[[ "$NL_BATCH" == 1 || "$NL_BATCH" == 3 ]] || exit 2
unset NL_SIGNING_TEAM
case "$mode" in
  local) ;;
  candidate|release)
    [[ ${APPLE_TEAM_ID:-} =~ ^[A-Z0-9]{10}$ && "$NL_BATCH" == 3 ]] || { echo "Set APPLE_TEAM_ID and NL_BATCH=3." >&2; exit 2; }
    export NL_SIGNING_TEAM="$APPLE_TEAM_ID"
    ;;
  *) echo "usage: bash build.sh [local|candidate|release]" >&2; exit 2 ;;
esac
umask 022
mkdir -p build
[[ ! -L build ]] || exit 1
out="$(mktemp -d build/run.XXXXXXXX)"
root="$PWD/$out/root"
app="$root/Applications/Nivrelune.app"
driver="$root/Library/Audio/Plug-Ins/HAL/Nivrelune.driver"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$driver/Contents/MacOS"
install -m 644 App/Info.plist "$app/Contents/Info.plist"
install -m 644 Driver/Info.plist "$driver/Contents/Info.plist"
case "$mode" in
  release) python3 -IB Packaging/payload.py "$app/Contents/Info.plist" --configure-plist --require-key ;;
  *) python3 -IB Packaging/payload.py "$app/Contents/Info.plist" --configure-plist ;;
esac
plutil -lint "$app/Contents/Info.plist" "$driver/Contents/Info.plist" Packaging/App.entitlements
xcrun swift Packaging/Icon.swift "$out/Nivrelune.iconset"
xcrun iconutil -c icns -o "$app/Contents/Resources/Nivrelune.icns" "$out/Nivrelune.iconset"
if [[ ${NL_OFFLINE:-0} != 1 ]]; then cargo fetch --manifest-path Core/Cargo.toml --locked; fi
bash Core/build.sh "$PWD/$out"
export NL_CORE_LIB="$PWD/$out/libnivrelune_core.a"
bash Worker/build.sh "$app"
bash Worker/build-mlx.sh "$app"
bash Packaging/fetch-sparkle.sh
ditto --norsrc "$PWD/build/sparkle/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
install -m 644 build/sparkle/LICENSE "$app/Contents/Resources/Notices/Sparkle-LICENSE.txt"
install -m 644 LICENSE "$app/Contents/Resources/Notices/Nivrelune-MIT.txt"
bash Driver/build.sh "$NL_CORE_LIB" "$driver/Contents/MacOS/Nivrelune"
bash Scripts/build-ui.sh "$PWD/$out"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -target arm64-apple-macos15.0 \
  -O -whole-module-optimization -module-name Nivrelune -import-objc-header Audio/Bridge.h \
  -D NL_MAC_APP -Xcc -DNL_MAC_APP App/*.swift Updates/*.swift \
  -I "$out/ui-link" "$out/ui-link/libNivreluneUI.a" \
  "$NL_CORE_LIB" -framework AudioToolbox -framework AudioUnit \
  -framework CoreAudio -framework CoreFoundation -framework AVFoundation -framework SwiftUI \
  -F "$app/Contents/Frameworks" -framework Sparkle -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -framework Combine -framework AppKit -framework Security -framework CryptoKit -o "$app/Contents/MacOS/Nivrelune"
if [[ "$mode" == candidate ]]; then
  digest=$(python3 -IB Packaging/payload.py "$root")
  printf 'root=%s\ndigest=%s\n' "$out/root" "$digest" >> "${GITHUB_OUTPUT:-/dev/stdout}"
else
  bash Packaging/package.sh "$mode" "$root"
  if [[ "$mode" == release ]]; then bash Scripts/update-release.sh "$root"; fi
fi
