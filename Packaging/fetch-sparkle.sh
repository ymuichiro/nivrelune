#!/bin/bash
# Fetch only the pinned official release and confirm the exact extracted files.
set -euo pipefail
cd "$(dirname "$0")/.."
umask 022
mkdir -p build
[[ ! -L build ]] || exit 1
cache="$PWD/build/sparkle"
mkdir -p "$cache"
[[ ! -L "$cache" ]] || exit 1
python3 -IB Packaging/sparkle.py --fetch "$cache"
