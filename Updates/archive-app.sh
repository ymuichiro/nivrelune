#!/bin/bash
# Create the Sparkle ZIP only after the Developer ID app has its notarization ticket.
set -euo pipefail
[[ $# == 2 && -d "$1" && "$1" == *.app && "$2" == *.zip ]] || {
  echo "Usage: $0 <signed.app> <final.zip>" >&2; exit 2;
}
app="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
output="$(cd "$(dirname "$2")" && pwd -P)/$(basename "$2")"
[[ ! -L "$app" && ! -e "$output" && ! -L "$output" ]] || exit 2
if [[ -n "${NOTARY_KEY:-}" ]]; then
  auth=(--key "$NOTARY_KEY" --key-id "${NOTARY_KEY_ID:?}" --issuer "${NOTARY_ISSUER_ID:?}")
else
  auth=(--keychain-profile "${NOTARY_PROFILE:?}")
fi
work="$(mktemp -d "$(dirname "$output")/.app-archive.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
codesign --verify --strict --deep "$app"
codesign -dv --verbose=4 "$app" 2> "$work/identity"
grep -q '^Authority=Developer ID Application:' "$work/identity"
grep -Eq '^CodeDirectory .*flags=.*runtime' "$work/identity"
if [[ -n "${APPLE_TEAM_ID:-}" ]]; then
  grep -Fxq "TeamIdentifier=$APPLE_TEAM_ID" "$work/identity"
fi
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/submission.zip"
xcrun notarytool submit "$work/submission.zip" "${auth[@]}" --wait --timeout 35m --output-format json > "$work/notary.json"
/usr/bin/python3 -IB -c 'import json, sys; sys.exit(json.load(open(sys.argv[1]))["status"] != "Accepted")' "$work/notary.json"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
codesign --verify --strict --deep "$app"
spctl -a -t execute "$app"
ditto -c -k --sequesterRsrc --keepParent "$app" "$work/final.zip"
# Verify the archived application, including the ticket and framework symlinks.
ditto -x -k "$work/final.zip" "$work/extracted"
archived="$work/extracted/$(basename "$app")"
codesign --verify --strict --deep "$archived"
xcrun stapler validate "$archived"
mv -n "$work/final.zip" "$output"
[[ ! -e "$work/final.zip" && -f "$output" ]] || exit 1
