#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
umask 022
mode=$1
root=$2
[[ -d "$root" && "$root" == "$PWD"/build/*/root ]] || exit 2
out="$(dirname "$root")"
version=$(cat VERSION)
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || exit 2
app="$root/Applications/Nivrelune.app"
driver="$root/Library/Audio/Plug-Ins/HAL/Nivrelune.driver"
case "$mode" in
  local) python3 -IB Packaging/payload.py "$root" --local >/dev/null ;;
  release)
    : "${APP_SIGN_ID:?}" "${INSTALLER_SIGN_ID:?}" "${APPLE_TEAM_ID:?}"
    [[ "$APPLE_TEAM_ID" =~ ^[A-Z0-9]{10}$ ]] || exit 2
    if [[ -n "${NOTARY_KEY:-}" ]]; then
      auth=(--key "$NOTARY_KEY" --key-id "${NOTARY_KEY_ID:?}" --issuer "${NOTARY_ISSUER_ID:?}")
    else
      auth=(--keychain-profile "${NOTARY_PROFILE:?}")
    fi
    if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
      python3 -IB Packaging/payload.py "$root" "${PAYLOAD_SHA256:?}" --require-key >/dev/null
    else
      python3 -IB Packaging/payload.py "$root" --require-key >/dev/null
    fi
    bash Scripts/update-release.sh "$root" --check-key
    ;;
  *) exit 2 ;;
esac
sign_item() {
  if [[ "$mode" == release ]]; then
    codesign --force --sign "$APP_SIGN_ID" --timestamp --options runtime "$@"
  else
    codesign --force --sign - "$@"
  fi
}
sign_item "$app/Contents/Frameworks/libonnxruntime.1.dylib"
sign_item --identifier jp.nivrelune.worker "$app/Contents/MacOS/NivreluneWorker"
if [[ -f "$app/Contents/MacOS/NivreluneWorkerMLX" ]]; then
  sign_item "$app/Contents/Frameworks/libjaccl.dylib"
  sign_item "$app/Contents/Frameworks/libmlx.dylib"
  sign_item --identifier jp.nivrelune.worker.mlx "$app/Contents/MacOS/NivreluneWorkerMLX"
fi
sparkle="$app/Contents/Frameworks/Sparkle.framework"
sign_item "$sparkle/Versions/B/XPCServices/Installer.xpc"
sign_item --preserve-metadata=entitlements "$sparkle/Versions/B/XPCServices/Downloader.xpc"
sign_item "$sparkle/Versions/B/Autoupdate"
sign_item "$sparkle/Versions/B/Updater.app"
sign_item "$sparkle"
sign_item "$driver"
sign_item --entitlements Packaging/App.entitlements "$app"
codesign --verify --strict --deep "$app"
codesign --verify --strict "$driver"
components="$out/components.plist"
pkgbuild --analyze --root "$root" "$components"
i=0
while /usr/libexec/PlistBuddy -c "Print :$i" "$components" >/dev/null 2>&1; do
  /usr/bin/plutil -replace "$i.BundleIsRelocatable" -bool false "$components"
  i=$((i+1))
done
[[ "$i" -ge 1 ]] || { echo "pkgbuild did not detect app bundles" >&2; exit 1; }
pkgbuild --root "$root" --identifier jp.nivrelune.pkg --version "$version" --install-location / \
  --component-plist "$components" --ownership recommended "$out/NivreluneCore.pkg"
pkg="$out/Nivrelune-$version-$mode.pkg"
if [[ "$mode" == release ]]; then
  productbuild --distribution Packaging/Distribution.xml --package-path "$out" \
    --sign "$INSTALLER_SIGN_ID" --timestamp "$pkg"
  xcrun notarytool submit "$pkg" "${auth[@]}" --wait --timeout 35m --output-format json > "$out/notary.json"
  python3 -IB -c 'import json,sys; sys.exit(json.load(open(sys.argv[1]))["status"] != "Accepted")' "$out/notary.json"
  xcrun stapler staple "$pkg"
else
  productbuild --distribution Packaging/Distribution.xml --package-path "$out" "$pkg"
fi
bash Tests/check-mac.sh "$pkg" "$mode"
(cd "$out" && shasum -a 256 "$(basename "$pkg")" > SHA256SUMS)
printf '%s\n' "${pkg#"$PWD"/}" > "$out/last-path"
mv -f "$out/last-path" "build/latest-$mode.txt"
cat "$out/SHA256SUMS"
echo "Installer = $pkg"
