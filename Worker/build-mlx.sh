#!/bin/bash
# Compile the native MLX worker from authenticated local or fetched assets.
set -euo pipefail
[[ $# == 1 && "$1" == *.app ]] || exit 2
contents="$(cd "$1/Contents" && pwd -P)"
cd "$(dirname "$0")/.."
[[ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 && "$(uname -m)" == arm64 ]] || exit 2
if [[ "${NL_BATCH:-3}" == 1 ]]; then
  echo 'MLX uses batch 3; using CPU for batch 1.'
  exit 0
fi
[[ "${NL_BATCH:-3}" == 3 ]] || exit 2
work=$(mktemp -d "$PWD/build/mlx-work.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
python3 -IB Worker/prepare-mlx.py "$work"
mlx="$work/mlx"
license="$work/mlx_metal-0.33.0.dist-info/licenses/LICENSE"
while read -r expected target; do
  [[ "$expected" =~ ^[a-f0-9]{64}$ ]] || continue
  case "$target" in
    Frameworks/*|Resources/mlx.metallib) source="$mlx/lib/${target##*/}" ;;
    Resources/Models/*) source="$work/${target##*/}" ;;
    Resources/Notices/MLX-MIT.txt) source="$license" ;;
    Resources/Notices/MLX-C-MIT.txt) source="$work/mlx-c/LICENSE" ;;
    *) exit 1 ;;
  esac
  actual=$(shasum -a 256 "$source" | cut -d ' ' -f 1)
  [[ "$actual" == "$expected" ]] || { echo "MLX asset integrity mismatch: $target" >&2; exit 1; }
  permissions=644
  [[ "$target" != *.dylib ]] || permissions=755
  install -m "$permissions" "$source" "$contents/$target"
  [[ "$(shasum -a 256 "$contents/$target" | cut -d ' ' -f 1)" == "$expected" ]] || exit 1
done < Worker/mlx-checksums.txt
core="${NL_CORE_LIB:-}"
if [[ -z "$core" ]]; then
  bash Core/build.sh "$work"
  core="$work/libnivrelune_core.a"
fi
[[ "$core" == /* && -f "$core" ]] || { echo 'Rust DSP library missing' >&2; exit 1; }
# MLX-C is upstream third-party code extracted from the verified archive.
# Compile the C API wrapper locally and link it statically into the Swift worker.
mlxc="$work/mlx-c"
mkdir "$work/objects"
objects=()
for unit in array closure compile device distributed_group error io_types map metal ops stream string transforms transforms_impl vector; do
  xcrun --sdk macosx clang++ -target arm64-apple-macos15.0 -std=c++20 -O2 \
    -I "$mlxc" -isystem "$mlx/include" -c "$mlxc/mlx/c/$unit.cpp" -o "$work/objects/$unit.o"
  objects+=("$work/objects/$unit.o")
done
xcrun --sdk macosx swiftc -target arm64-apple-macos15.0 -swift-version 5 \
  -O -whole-module-optimization -Xlinker -dead_strip -framework AudioToolbox -framework Security -parse-as-library -I "$mlxc" -import-objc-header Worker/MLX.h \
  Worker/Protocol.swift Worker/MLXArray.swift Worker/MLXGraph.swift "$core" "${objects[@]}" \
  -lc++ "$contents/Frameworks/libmlx.dylib" -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$contents/MacOS/NivreluneWorkerMLX"
otool -L "$contents/MacOS/NivreluneWorkerMLX" | grep -F '@rpath/libmlx.dylib' >/dev/null
echo 'Built native Swift MLX worker for macOS 15 and later.'
