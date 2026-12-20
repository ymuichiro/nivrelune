#!/bin/bash
# Build the shared Rust DSP and wire core for the current host architecture.
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: bash Core/build.sh OUTPUT_DIR' >&2; exit 2; }
mkdir -p "$1"
out="$(cd "$1" && pwd -P)"
core="$(cd "$(dirname "$0")" && pwd -P)"
if [[ "$(uname -s)" == Darwin ]]; then
  export MACOSX_DEPLOYMENT_TARGET=15.0
fi
cargo rustc --manifest-path "$core/Cargo.toml" --target-dir "$out/core-cargo" \
  --release --locked --offline --lib -- --print=native-static-libs
cp "$out/core-cargo/release/libnivrelune_core.a" "$out/libnivrelune_core.a"
