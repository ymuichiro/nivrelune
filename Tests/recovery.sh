#!/bin/bash
# Isolated macOS worker fault injection. No devices, personal profile or Keychain.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 077
ulimit -c 0
[[ $# -ge 1 && $# -le 2 && -f "$1" && -x "$1" ]] || { echo 'Usage: bash Tests/recovery.sh WORKER [mlx|off|broken]' >&2; exit 2; }
bash Worker/prepare.sh --check
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
app="$out/Recovery.app/Contents/MacOS"
mkdir -p "$app"
mode="${2:-cpu}"
source_dir="$(cd "$(dirname "$1")" && pwd)"
case "$mode" in
  cpu) ln -s "$source_dir/$(basename "$1")" "$app/NivreluneWorker" ;;
  mlx|off|broken)
    cp "$1" "$source_dir/NivreluneWorkerMLX" "$app/"
    cp -R "$source_dir/../Frameworks" "$source_dir/../Resources" "$app/../"
    if [[ "$mode" == broken ]]; then
      # Only damage the fixture's private copy.
      : > "$app/../Resources/Models/voxlock_chunk_int8.nlmlx"
    fi ;;
  *) exit 2 ;;
esac
bash Tests/build-fixture.sh "$out"
xcrun clang -std=c17 -O2 -Wall -c Tests/Mac/recovery.c -o "$out/recovery.o"
xcrun swiftc -O -whole-module-optimization -parse-as-library -swift-version 5 \
  -import-objc-header Tests/Mac/recovery.h App/Controller.swift App/Storage.swift App/ComparisonAudio.swift App/ClipAnalysis.swift Tests/Mac/RecoveryTest.swift \
  "$out/recovery.o" "$out/libnivrelune_core.a" -framework Security -framework AudioUnit -framework CoreAudio -o "$app/Recovery"
"$app/Recovery" Worker/Tests/voxlock_test_voice_sample.wav Worker/Tests/voxlock_test_call.wav "$out/data" "$mode"
