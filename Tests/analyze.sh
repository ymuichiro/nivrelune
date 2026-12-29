#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
export CARGO_TARGET_DIR="$out/cargo" MACOSX_DEPLOYMENT_TARGET=15.0
cargo fmt --manifest-path Core/Cargo.toml --all -- --check
cargo clippy --manifest-path Core/Cargo.toml --all-features --all-targets --locked --offline -- -D warnings
for file in Tests/Mac/recovery.c Tests/ControllerLifecycleBridge.c; do
  xcrun clang --analyze -Xanalyzer -analyzer-output=plist -o "$out/check.plist" "$file"
  python3 -IB -c 'import plistlib,sys; sys.exit(bool(plistlib.load(open(sys.argv[1],"rb"))["diagnostics"]))' "$out/check.plist"
done
bash Packaging/fetch-sparkle.sh
bash Scripts/build-ui.sh "$out"
xcrun swiftc -swift-version 5 -target arm64-apple-macos15.0 -parse-as-library -typecheck \
  -D NL_MAC_APP -Xcc -DNL_MAC_APP -import-objc-header Audio/Bridge.h -I "$out/ui-link" -F "$PWD/build/sparkle" Updates/*.swift App/*.swift
