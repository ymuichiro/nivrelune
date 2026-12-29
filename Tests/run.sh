#!/bin/bash
set -euo pipefail
export ORT_DISABLE_TELEMETRY=1 MACOSX_DEPLOYMENT_TARGET=15.0
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library -swift-version 5 Updates/UpdatePolicy.swift App/NivreluneUpdatePolicy.swift Tests/UpdatePolicyTests.swift -o "$out/UpdatePolicy"
"$out/UpdatePolicy"
swiftc -parse-as-library -swift-version 5 Updates/ManagedInstallation.swift Tests/ManagedInstallationTests.swift -o "$out/ManagedInstallation"
"$out/ManagedInstallation"
bash Tests/update-handoff.sh
CARGO_TARGET_DIR="$out/cargo" cargo test --release --manifest-path Core/Cargo.toml --offline --locked
bash Tests/build-fixture.sh "$out"
swiftc -swift-version 5 -O -whole-module-optimization -parse-as-library -import-objc-header Audio/Bridge.h \
    App/Storage.swift App/ClipAnalysis.swift Tests/storage.swift -o "$out/storage"
"$out/storage"
bash Scripts/build-ui.sh "$out"
GIT_ALLOW_PROTOCOL=file xcrun --sdk macosx swift test --scratch-path "$PWD/build/ui-swiftpm" \
    --disable-automatic-resolution --jobs "${NL_UI_JOBS:-2}"
clang -std=c17 -O3 -c Tests/ControllerLifecycleBridge.c -o "$out/controller-fixture.o"
swiftc -swift-version 5 -O -whole-module-optimization -parse-as-library \
    -import-objc-header Tests/ControllerLifecycleBridge.h App/Controller.swift App/Storage.swift \
    App/ComparisonAudio.swift App/ClipAnalysis.swift App/StreamingProjection.swift Tests/ControllerLifecycle.swift \
    -I "$out/ui-link" "$out/ui-link/libNivreluneUI.a" "$out/controller-fixture.o" -o "$out/controller-fixture"
"$out/controller-fixture"
bash Driver/build.sh "$out/libnivrelune_core.a" "$out/Nivrelune"
clang -std=c17 -O3 Driver/test_hal.c -framework CoreAudio -framework CoreFoundation -o "$out/hal"
"$out/hal" "$out/Nivrelune"
clang -std=c17 -O3 Driver/test_loopback.c "$out/libnivrelune_core.a" -framework CoreAudio -framework AudioUnit -framework Security -o "$out/ring"
"$out/ring"
if [[ $# -gt 0 ]]; then
  /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' python3 -B Worker/Tests/verify.py "$1"
  python3 -B Tests/MLX/quality.py "$1" "${1}MLX"
  python3 -B Tests/MLX/integrity.py "${1}MLX"
  CPU_WORKER="$1" bash Tests/MLX/recovery.sh
fi
