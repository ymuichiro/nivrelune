#!/bin/bash
# Check the signing key before release signing, then export the notarized update set.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 022
[[ ( $# == 1 || ( $# == 2 && "$2" == --check-key ) ) && "$1" == "$PWD"/build/*/root && -d "$1" && ! -L "$1" ]] || {
  echo "Usage: $0 <absolute-release-root> [--check-key]" >&2; exit 2;
}
root="$1"
[[ "$(cd "$root" && pwd -P)" == "$root" ]] || exit 2
out="$(dirname "$root")"
version=$(cat VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
app="$root/Applications/Nivrelune.app"
driver="$root/Library/Audio/Plug-Ins/HAL/Nivrelune.driver"
app_plist="$app/Contents/Info.plist"
driver_plist="$driver/Contents/Info.plist"
# Recheck the pinned signer, including when a candidate was built elsewhere.
bash Packaging/fetch-sparkle.sh
key=()
if [[ -n ${SPARKLE_PRIVATE_KEY_FILE:-} ]]; then
  key=(--private-key-file "$SPARKLE_PRIVATE_KEY_FILE")
fi
if [[ ${2:-} == --check-key ]]; then
  /usr/bin/python3 -IB Updates/appcast.py --check-key --app-plist "$app_plist" \
    --sparkle-bin "$PWD/build/sparkle/bin" ${key[@]+"${key[@]}"}
  exit 0
fi
driver_version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$driver_plist")
[[ $driver_version =~ ^[1-9][0-9]*$ ]] || exit 2
source_pkg="Nivrelune-$version-release.pkg"
pkg="Nivrelune-$version-driver-$driver_version-release.pkg"
zip="Nivrelune-$version-driver-$driver_version-release.zip"
[[ -f "$out/$source_pkg" && ! -L "$out/$source_pkg" && ! -e "$out/publishing" && ! -L "$out/publishing" ]] || exit 2
work=$(mktemp -d "$out/.publishing.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
cp -p "$out/$source_pkg" "$work/$pkg"
bash Updates/archive-app.sh "$app" "$work/$zip"
/usr/bin/python3 -IB Updates/appcast.py --repo ymuichiro/nivrelune --tag "v$version" \
  --app-plist "$app_plist" --driver-plist "$driver_plist" \
  --pkg "$work/$pkg" --zip "$work/$zip" --output-dir "$work" \
  --sparkle-bin "$PWD/build/sparkle/bin" ${key[@]+"${key[@]}"}
(cd "$work" && export LC_ALL=C && shasum -a 256 "$pkg" "$zip" appcast*.xml > SHA256SUMS && shasum -a 256 -c SHA256SUMS)
# Export the complete set in one rename; release upload consumes only this directory.
/usr/bin/python3 -IB -c 'import os,sys; os.rename(sys.argv[1],sys.argv[2]) if not os.path.lexists(sys.argv[2]) else sys.exit("Publishing directory already exists")' "$work" "$out/publishing"
