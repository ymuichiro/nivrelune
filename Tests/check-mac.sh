#!/bin/bash
# Validate the actual expanded product. No execution of code from the package.
set -euo pipefail
[[ $# -ge 1 && $# -le 2 && -f "$1" ]] || { echo "Usage: $0 <generated.pkg> [local|release]" >&2; exit 2; }
pkg="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
mode="${2:-release}"
[[ "$mode" == local || "$mode" == release ]] || exit 2
cd "$(dirname "$0")/.."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [[ "$mode" == release ]]; then
  pkgutil --check-signature "$pkg" > "$work/identity"
  grep -Fq 'Developer ID Installer:' "$work/identity"
  xcrun stapler validate "$pkg"
  spctl -a -t install "$pkg"
fi
/usr/sbin/pkgutil --expand-full "$pkg" "$work/pkg"
root="$work/pkg/NivreluneCore.pkg/Payload"
app="$root/Applications/Nivrelune.app"
driver="$root/Library/Audio/Plug-Ins/HAL/Nivrelune.driver"
worker="$app/Contents/MacOS/NivreluneWorker"
lib="$app/Contents/Frameworks/libonnxruntime.1.dylib"
scripts="$work/pkg/NivreluneCore.pkg/Scripts"
if [[ -e "$scripts" || -L "$scripts" ]]; then
  [[ -d "$scripts" && ! -L "$scripts" ]] || { echo 'FAIL unsafe package scripts path' >&2; exit 1; }
  scripts_contents=$(ls -A "$scripts")
  [[ -z "$scripts_contents" ]] || { echo 'FAIL package contains scripts' >&2; exit 1; }
fi
python3 -IB Packaging/check-installed.py "$root" "$mode"
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sparkle_code=("$sparkle" "$sparkle/Versions/B/Autoupdate" "$sparkle/Versions/B/Updater.app"
  "$sparkle/Versions/B/XPCServices/Installer.xpc" "$sparkle/Versions/B/XPCServices/Downloader.xpc")
sparkle_bins=("$sparkle/Versions/B/Sparkle" "$sparkle/Versions/B/Autoupdate"
  "$sparkle/Versions/B/Updater.app/Contents/MacOS/Updater"
  "$sparkle/Versions/B/XPCServices/Installer.xpc/Contents/MacOS/Installer"
  "$sparkle/Versions/B/XPCServices/Downloader.xpc/Contents/MacOS/Downloader")
for bin in "${sparkle_bins[@]}"; do
  [[ -x "$bin" ]] || exit 1
  xcrun lipo "$bin" -verify_arch arm64
  xcrun lipo "$bin" -verify_arch x86_64
  xcrun vtool -show-build -arch arm64 "$bin" | grep -E 'minos 12\.0([[:space:]]|$)' >/dev/null
done
otool -L "$app/Contents/MacOS/Nivrelune" | grep -F '@rpath/Sparkle.framework/Versions/B/Sparkle' >/dev/null
otool -l "$app/Contents/MacOS/Nivrelune" | awk '/LC_RPATH/{getline; getline; print $2}' | grep -Fx '@executable_path/../Frameworks' >/dev/null
mlx_bins=()
if [[ -f "$app/Contents/MacOS/NivreluneWorkerMLX" ]]; then
  mlx_worker="$app/Contents/MacOS/NivreluneWorkerMLX"
  mlx_bins=("$mlx_worker" "$app/Contents/Frameworks/libmlx.dylib" "$app/Contents/Frameworks/libjaccl.dylib")
  codesign -dv "$mlx_worker" 2>&1 | grep -Fx 'Identifier=jp.nivrelune.worker.mlx' >/dev/null
  otool -l "$mlx_worker" | awk '/LC_RPATH/{getline; getline; print $2}' | grep -Fx '@executable_path/../Frameworks' >/dev/null
  for item in "${mlx_bins[@]}"; do
    allowed_rpath='^@executable_path/\.\./Frameworks$'
    if [[ "$item" == "$mlx_worker" ]]; then
      allowed_rpath='^(@executable_path/\.\./Frameworks|/usr/lib/swift)$'
    fi
    if otool -l "$item" | awk '/LC_RPATH/{getline; getline; print $2}' | grep -Ev "$allowed_rpath"; then
      echo 'FAIL unexpected MLX runpath' >&2; exit 1
    fi
    if otool -L "$item" | tail -n +2 | awk '{print $1}' | grep -Ev '^(@rpath/lib(mlx|jaccl)\.dylib|/usr/lib/|/System/Library/Frameworks/)'; then
      echo 'FAIL unexpected MLX dependency' >&2; exit 1
    fi
  done
fi
for bin in "$app/Contents/MacOS/Nivrelune" "$worker" "$lib" "$driver/Contents/MacOS/Nivrelune" ${mlx_bins[@]+"${mlx_bins[@]}"}; do
  [[ -x "$bin" ]] || { echo 'FAIL package binary is not executable' >&2; exit 1; }
  xcrun lipo "$bin" -verify_arch arm64
  minos='15\.0'
  [[ "$bin" != "$lib" ]] || minos='14\.0'
  xcrun vtool -show-build "$bin" | grep -E "minos $minos([[:space:]]|$)" >/dev/null
done
codesign --verify --deep --strict "$app"
for item in "$app" "$driver" "$worker" "$lib" "${sparkle_code[@]}" ${mlx_bins[@]+"${mlx_bins[@]}"}; do
  codesign --verify --strict "$item"
  if [[ "$mode" == release ]]; then
    codesign -dv --verbose=4 "$item" 2> "$work/signature"
    grep -q '^Authority=Developer ID Application:' "$work/signature"
    grep -Eq '^CodeDirectory .*flags=.*runtime' "$work/signature"
    grep -q '^Timestamp=' "$work/signature"
    team=$(sed -n 's/^TeamIdentifier=//p' "$work/signature")
    [[ $team =~ ^[A-Z0-9]{10}$ && "$team" == "${APPLE_TEAM_ID:-$team}" ]] || {
      echo 'FAIL application signature team mismatch' >&2
      exit 1
    }
    grep -F 'Developer ID Installer:' "$work/identity" | grep -F "($team)" >/dev/null
  fi
done
for item in "${sparkle_code[@]}"; do
  codesign -d --entitlements - --xml "$item" > "$work/sparkle-grants" 2>/dev/null
  python3 -IB -c 'import sys,plistlib; raw=open(sys.argv[1],"rb").read(); sys.exit(bool(raw and plistlib.loads(raw)))' "$work/sparkle-grants"
done
codesign -dv "$worker" 2>&1 | grep -Fx 'Identifier=jp.nivrelune.worker' >/dev/null
codesign -d --entitlements - --xml "$app" > "$work/grants" 2>/dev/null
python3 -IB -c 'import sys,plistlib; sys.exit(plistlib.load(open(sys.argv[1],"rb")) != {"com.apple.security.device.audio-input":True})' "$work/grants"
echo "PASS $mode installer payload, arm64, Sparkle framework, model hashes, entitlements and signatures"
