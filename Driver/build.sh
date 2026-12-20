#!/bin/bash
set -euo pipefail
[[ $# == 2 || $# == 3 ]] || { echo "Usage: $0 <absolute core archive> <absolute output> [--object]" >&2; exit 2; }
core="$1"
output="$2"
mode="${3:-}"
[[ "$core" == /* && "$output" == /* && -f "$core" ]] || exit 2
[[ -z "$mode" || "$mode" == --object ]] || exit 2
cd "$(dirname "$0")"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
object="$work/driver.o"
[[ "$mode" != --object ]] || object="$output"
xcrun --sdk macosx swiftc -target arm64-apple-macos15.0 -swift-version 5 \
    -O -whole-module-optimization -parse-as-library -module-name NivreluneHAL \
    -import-objc-header Bridge.h -emit-object Nivrelune.swift -o "$object"
if [[ "$mode" != --object ]]; then
    toolchain="$(dirname "$(xcrun --find swiftc)")/../lib/swift/macosx"
    xcrun --sdk macosx clang -target arm64-apple-macos15.0 -bundle -Wl,-dead_strip -framework AudioToolbox -framework Security "$object" "$core" \
        -framework CoreAudio -framework CoreFoundation -framework Foundation -L "$toolchain" -o "$output"
fi
