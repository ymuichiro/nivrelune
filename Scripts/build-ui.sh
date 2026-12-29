#!/bin/bash
# Build the pinned static Swift package, retaining the application's swiftc link step.
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: bash Scripts/build-ui.sh OUTPUT_DIR' >&2; exit 2; }
mkdir -p "$1"
out="$(cd "$1" && pwd -P)/ui-link"
cd "$(dirname "$0")/.."
mkdir -p build "$out"
[[ ! -L build ]] || exit 1
if [[ ${NL_OFFLINE:-0} == 1 ]]; then export GIT_ALLOW_PROTOCOL=file; fi
args=(--scratch-path "$PWD/build/ui-swiftpm" --configuration release --product NivreluneUI
      --disable-automatic-resolution --jobs "${NL_UI_JOBS:-2}")
xcrun --sdk macosx swift build "${args[@]}"
bin="$(xcrun --sdk macosx swift build "${args[@]}" --show-bin-path)"
# SwiftPM uses different module directories with its two build engines.
# Copy only the named module files and the public static library product.
for module in NivreluneUI NotelligentUI; do
  source="$bin/$module.swiftmodule"
  [[ -e "$source" ]] || source="$bin/Modules/$module.swiftmodule"
  [[ -e "$source" ]] || exit 1
  cp -R "$source" "$out/"
done
install -m 644 "$bin/libNivreluneUI.a" "$out/libNivreluneUI.a"
