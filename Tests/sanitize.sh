#!/bin/bash
# Exercise the native C/Swift boundaries on macOS with sanitizer instrumentation.
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
export ASAN_OPTIONS=detect_leaks=0:abort_on_error=1 MACOSX_DEPLOYMENT_TARGET=15.0
bash Core/build.sh "$out"
clang -O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=all \
    Driver/test_loopback.c "$out/libnivrelune_core.a" -framework AudioUnit -framework Security -framework CoreAudio -o "$out/loopback"
"$out/loopback"
clang -O1 -g -fsanitize=address Driver/test_hal.c -framework CoreAudio -framework CoreFoundation -o "$out/hal"
swiftc -parse-as-library -sanitize=address -emit-library -import-objc-header Driver/Bridge.h Driver/*.swift \
    "$out/libnivrelune_core.a" -framework CoreAudio -framework Security -framework AudioUnit -o "$out/Nivrelune"
"$out/hal" "$out/Nivrelune"
