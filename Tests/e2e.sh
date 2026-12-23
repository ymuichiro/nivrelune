#!/bin/bash
# Public CI may use compile/latency/file. Installed HAL and live tests are opt-in.
set -euo pipefail
umask 077
export MACOSX_DEPLOYMENT_TARGET=15.0
cd "$(dirname "$0")/.."
usage() {
  echo 'Usage: bash Tests/e2e.sh prepare | compile | latency WORKER | file WORKER | performance WORKER [SECONDS] | soak WORKER [cpu|mlx] | file-hal | file-hal-worker WORKER | file-split WORKER | quick --live | full --live | check-uninstalled' >&2
  echo "soak: 30分。WORKERはCPUワーカーのパス。mlxは同じディレクトリのNivreluneWorkerMLXを使用します（既定: cpu）。" >&2
  exit 2
}
mode="${1:-}"
case "$mode" in
  prepare|compile|file-hal|check-uninstalled) [[ $# == 1 ]] || usage ;;
  latency|file|file-hal-worker|file-split) [[ $# == 2 && -f "$2" && -x "$2" ]] || usage ;;
  soak)
    backend="${3-cpu}"
    [[ $# -ge 2 && $# -le 3 && -f "$2" && -x "$2" && ( "$backend" == cpu || "$backend" == mlx ) ]] || usage
    ;;
  performance)
    seconds="${3-30}"
    [[ $# -ge 2 && $# -le 3 && -f "$2" && -x "$2" && "$seconds" =~ ^[1-9][0-9]{0,2}$ ]] || usage
    (( seconds <= 300 )) || usage
    ;;
  quick|full) [[ $# == 2 && "$2" == --live ]] || usage ;;
  *) usage ;;
esac
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 || "$EUID" == 0 ]]; then
  echo "Apple Silicon Mac の一般ユーザーとしてネイティブのターミナルから実行してください。" >&2
  exit 2
fi
[[ "$(/usr/bin/sw_vers -productVersion | cut -d. -f1)" -ge 15 ]] || exit 2
if [[ "$mode" == prepare ]]; then
  bash Tests/mac.sh
  [[ -s build/latest-local.txt ]] || { echo 'FAIL local installer path missing' >&2; exit 1; }
  echo 'インストール用 pkg の場所は build/latest-local.txt にあります。'
  echo '実機試験には登録データのないテスト用アカウントが必要です。'
  exit 0
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
bash Tests/build-fixture.sh "$work"
batch="${NL_BATCH:-3}"
[[ "$batch" == 1 || "$batch" == 3 ]] || usage
CC_TEST=(xcrun --sdk macosx clang -arch arm64 -mmacosx-version-min=15.0 -std=gnu17 -fblocks
     -Wall -Wextra -O2 -DNL_BATCH="$batch")
if [[ "$mode" == file-hal || "$mode" == file-hal-worker || "$mode" == file-split ]]; then
  # This test only connects to the idle, non-default Nivrelune virtual device.
  # It requires existing microphone authorization and never requests it.
  driver=/Library/Audio/Plug-Ins/HAL/Nivrelune.driver
  [[ -d "$driver" && ! -L "$driver" ]] || { echo 'FAIL installed driver missing' >&2; exit 1; }
  /usr/bin/codesign --verify --strict "$driver"
  [[ "$(plutil -extract CFBundleIdentifier raw "$driver/Contents/Info.plist")" == jp.nivrelune.driver ]] || {
    echo 'FAIL installed driver identity mismatch' >&2; exit 1;
  }
  bundle="$work/FileHAL.app"
  mkdir -p "$bundle/Contents/MacOS"
  python3 -IB - "$bundle/Contents/Info.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], 'wb') as output:
    plistlib.dump({'CFBundleIdentifier': 'jp.nivrelune.app',
                   'CFBundleExecutable': 'FileHAL',
                   'CFBundleName': 'Nivrelune File HAL Test',
                   'CFBundlePackageType': 'APPL',
                   'NSMicrophoneUsageDescription': 'Verify the Nivrelune virtual input only.',
                   'LSBackgroundOnly': True}, output)
PY
  "${CC_TEST[@]}" -fobjc-arc -DNL_FILE_HAL_WORKER Tests/Mac/file-hal.m -framework Security "$work/libnivrelune_core.a" \
    -framework AVFoundation -framework Foundation -framework AudioUnit \
    -framework CoreAudio -framework CoreFoundation -o "$bundle/Contents/MacOS/FileHAL"
  /usr/bin/codesign --force --sign - "$bundle" >/dev/null 2>&1
  "$bundle/Contents/MacOS/FileHAL" --self-test Worker/Tests/voxlock_test_voice_sample.wav
  if [[ "$mode" == file-split ]]; then
    reader="$work/FileReader.app"
    /bin/cp -R "$bundle" "$reader"
    /usr/bin/plutil -replace CFBundleIdentifier -string jp.nivrelune.test.reader "$reader/Contents/Info.plist"
    /usr/bin/plutil -replace CFBundleName -string 'Nivrelune File Reader' "$reader/Contents/Info.plist"
    /usr/bin/codesign --force --sign - "$reader" >/dev/null 2>&1
    python3 -IB Tests/Mac/file-split.py "$reader/Contents/MacOS/FileHAL" \
      "$bundle/Contents/MacOS/FileHAL" "$2" Worker/Tests/voxlock_test_voice_sample.wav
  elif [[ "$mode" == file-hal-worker ]]; then
    "$bundle/Contents/MacOS/FileHAL" --with-worker "$2" Worker/Tests/voxlock_test_voice_sample.wav
  else
    "$bundle/Contents/MacOS/FileHAL" Worker/Tests/voxlock_test_voice_sample.wav
  fi
  exit 0
fi
if [[ "$mode" != latency && "$mode" != file && "$mode" != performance && "$mode" != soak ]]; then
  plutil -lint Tests/Mac/Info.plist
  "${CC_TEST[@]}" -fobjc-arc Tests/Mac/live.m \
    -Wl,-sectcreate,__TEXT,__info_plist,Tests/Mac/Info.plist \
    -framework AppKit -framework Foundation -framework ApplicationServices \
    -framework AudioToolbox -framework AudioUnit -framework CoreAudio \
    -framework CoreFoundation -framework Security -framework AVFoundation -o "$work/live"
fi
app=/Applications/Nivrelune.app
driver=/Library/Audio/Plug-Ins/HAL/Nivrelune.driver
if [[ "$mode" == check-uninstalled ]]; then
  [[ ! -e "$app" && ! -L "$app" && ! -e "$driver" && ! -L "$driver" ]] || {
    echo 'FAIL application or HAL driver remains' >&2
    exit 1
  }
  data="$HOME/Library/Application Support/jp.nivrelune.app"
  [[ ! -e "$data" && ! -L "$data" ]] || { echo 'FAIL user data remains' >&2; exit 1; }
  if /usr/sbin/pkgutil --pkg-info jp.nivrelune.pkg >/dev/null 2>&1; then
    echo 'FAIL package receipt remains' >&2
    exit 1
  fi
  "$work/live" check-uninstalled
  exit 0
fi

xcrun clang -std=c17 -O3 -Wall -DNL_BATCH="$batch" -c Tests/Mac/latency.c -o "$work/latency.o"
bash Tests/link-driver.sh "$work" latency
if [[ "$mode" == compile ]]; then
  "$work/latency" --self-test
  echo 'PASS compiled both macOS harnesses. No microphone or registration used.'
  exit 0
fi

voice="$PWD/Worker/Tests/voxlock_test_voice_sample.wav"
if [[ "$mode" == file ]]; then
  bash Worker/prepare.sh --check
  "$work/latency" "$2" "$voice" --file-mix "$PWD/Worker/Tests/voxlock_test_call.wav"
  exit 0
fi
if [[ "$mode" == soak ]]; then
  bash Worker/prepare.sh --check
  "$work/latency" "$2" "$voice" --performance-separate "$PWD/Worker/Tests/voxlock_test_call.wav" 1800 "$backend"
  exit 0
fi
if [[ "$mode" == performance ]]; then
  bash Worker/prepare.sh --check
  mix="$PWD/Worker/Tests/voxlock_test_call.wav"
  printf 'macOS=%s cpu="%s" logical_cpus=%s batch=%s warmup_s=2 sample_interval_s=1\n' \
    "$(/usr/bin/sw_vers -productVersion)" "$(/usr/sbin/sysctl -n machdep.cpu.brand_string)" \
    "$(/usr/sbin/sysctl -n hw.logicalcpu)" "$batch"
  "$work/latency" "$2" "$voice" --performance-bypass "$mix" "$seconds"
  "$work/latency" "$2" "$voice" --performance-separate "$mix" "$seconds"
  exit 0
fi

bash Worker/prepare.sh --fetch
measure() {
  local code=0
  if [[ "$mode" == latency ]]; then
    "$work/latency" "$1" "$voice" --sample-clock || code=$?
  else
    "$work/latency" "$1" "$voice" || code=$?
  fi
  if [[ "$code" == 3 && "$mode" != full ]]; then
    echo 'WARN p95 > 50 ms. Only full mode enforces the acceptance target.'
    return 0
  fi
  return "$code"
}
if [[ "$mode" == latency ]]; then
  measure "$2"
  exit 0
fi

[[ -d "$app" && ! -L "$app" && -d "$driver" && ! -L "$driver" ]] || {
  echo 'Nivrelune と仮想マイクをインストールしてから再試行してください。' >&2
  exit 2
}
for pair in "App|$app" "Driver|$driver"; do
  source_dir="${pair%%|*}"
  installed="${pair#*|}"
  codesign --verify --strict --deep "$installed"
  for key in CFBundleIdentifier CFBundleShortVersionString CFBundleVersion; do
    expected="$(plutil -extract "$key" raw "$source_dir/Info.plist")"
    actual="$(plutil -extract "$key" raw "$installed/Contents/Info.plist")"
    [[ -n "$expected" && "$expected" == "$actual" ]] || {
      echo "FAIL installed version mismatch" >&2
      exit 1
    }
  done
done
/usr/sbin/pkgutil --pkg-info jp.nivrelune.pkg >/dev/null
worker="$app/Contents/MacOS/NivreluneWorker"
mkdir -p build
report="$(mktemp -d build/e2e.XXXXXXXX)/results.txt"
echo "試験結果は $report に記録します。"
# Only aggregate markers are saved. OS and compiler output remains on stderr.
# Keep the two stages independent so a missed latency target cannot skip the soak.
set +e
/usr/bin/caffeinate -di "$work/live" "$mode" --live "$voice" | tee "$report"
live=$?
measure "$worker" | tee -a "$report"
latency=$?
set -e
echo "mode=$mode live_exit=$live latency_exit=$latency" | tee -a "$report"
[[ "$live" == 0 ]] || exit "$live"
exit "$latency"
