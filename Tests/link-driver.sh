#!/bin/bash
# Link the exact Swift HAL implementation into an isolated test process.
set -euo pipefail
out="$1"
target="$2"
xcrun swiftc -module-name NivreluneHAL -target arm64-apple-macos15.0 -swift-version 5 -O -whole-module-optimization \
    -parse-as-library -import-objc-header Driver/Bridge.h Driver/*.swift \
    "$out/$target.o" "$out/libnivrelune_core.a" -framework CoreAudio -framework AudioUnit \
    -framework CoreFoundation -framework Security -o "$out/$target"
