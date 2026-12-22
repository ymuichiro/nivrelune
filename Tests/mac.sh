#!/bin/bash
# Safe on hosted runners. Does not install software, access microphones or open the UI.
set -euo pipefail
cd "$(dirname "$0")/.."
[[ "$(uname -s)/$(uname -m)" == Darwin/arm64 ]] || { echo 'Apple Silicon Mac が必要です。' >&2; exit 1; }
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ]] || exit 1
export ORT_DISABLE_TELEMETRY=1 NL_BATCH=3
xcrun --find swiftc >/dev/null
xcrun --find clang >/dev/null
python3 -IB Scripts/public.py
bash Packaging/fetch-sparkle.sh
python3 -IB Tests/update-feed.py
python3 -IB Tests/policy.py
if [[ ${NL_OFFLINE:-0} != 1 ]]; then cargo fetch --locked --manifest-path Core/Cargo.toml; fi
bash Worker/prepare.sh --fetch
bash Worker/prepare.sh --check
bash Tests/analyze.sh
python3 -IB Worker/Tests/assets.py
bash build.sh local
pkg="$(cat build/latest-local.txt)"
worker="$(dirname "$pkg")/root/Applications/Nivrelune.app/Contents/MacOS/NivreluneWorker"
bash Tests/run.sh "$worker"
bash Tests/e2e.sh compile
bash Tests/e2e.sh latency "$worker"
bash Tests/e2e.sh file "$worker"
echo "PASS macOS 自動試験。実機試験には次のインストーラを使用します。"
echo "$pkg"
