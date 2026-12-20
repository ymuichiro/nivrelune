#!/bin/bash
# Verify the application selector against real CPU and MLX child processes.
set -euo pipefail
cd "$(dirname "$0")/../.."
cpu="${CPU_WORKER:-$PWD/$(dirname "$(cat build/latest-local.txt)")/root/Applications/Nivrelune.app/Contents/MacOS/NivreluneWorker}"
[[ -x "$cpu" && -x "${cpu}MLX" ]] || { echo 'Requires a local build with MLX.' >&2; exit 2; }
for mode in mlx off broken; do
    bash Tests/recovery.sh "$cpu" "$mode"
done
