#!/bin/bash
set -euo pipefail
export MACOSX_DEPLOYMENT_TARGET=15.0
unset NL_SIGNING_TEAM
cargo build --manifest-path Core/Cargo.toml --target-dir "$1/core-cargo" --features testing --release --offline --locked
cp "$1/core-cargo/release/libnivrelune_core.a" "$1/libnivrelune_core.a"
