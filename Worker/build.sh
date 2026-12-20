#!/bin/bash
# Called before codesigning. Fetch missing assets only before packaging.
set -euo pipefail
if [[ $# != 1 || "$1" != *.app ]]; then
  echo "usage: Worker/build.sh /path/to/Nivrelune.app" >&2
  exit 2
fi
NL_BATCH="${NL_BATCH:-3}"
case "$NL_BATCH" in
  1|3) ;;
  *) echo "NL_BATCH must be 1 or 3" >&2; exit 2 ;;
esac
mkdir -p "$1/Contents"
contents="$(cd "$1/Contents" && pwd -P)"
cd "$(dirname "$0")"
if [[ -z "${NL_CORE_LIB:-}" ]]; then
  core_dir="$(mktemp -d)"
  trap 'rm -rf "$core_dir"' EXIT
  bash ../Core/build.sh "$core_dir"
  NL_CORE_LIB="$core_dir/libnivrelune_core.a"
fi
bash prepare.sh --fetch --build-only
mkdir -p "$contents/MacOS" "$contents/Frameworks" "$contents/Resources/Models" "$contents/Resources/Notices"
dylib="libonnxruntime.1.dylib"
install -m 755 "Assets/Runtime/$dylib" "$contents/Frameworks/$dylib"
install -m 644 Assets/Models/{voxlock_enroll,voxlock_chunk_int8}.onnx "$contents/Resources/Models/"
install -m 644 Notices/{Apache-2.0.txt,Components.txt,ONNX-Runtime-MIT.txt,ONNX-Runtime-Privacy.md,ONNX-Runtime-ThirdPartyNotices.txt,VoxLock-NOTICE.txt} "$contents/Resources/Notices/"
flags=()
[[ "$NL_BATCH" == 3 ]] || flags=(-D NL_BATCH_ONE)
xcrun --sdk macosx swiftc -target arm64-apple-macos15.0 -swift-version 5 \
  -O -whole-module-optimization -Xlinker -dead_strip -framework AudioToolbox -framework Security -parse-as-library "${flags[@]+${flags[@]}}" \
  -I Assets/Runtime/include -import-objc-header ORT.h Protocol.swift ORT.swift \
  "$NL_CORE_LIB" "$contents/Frameworks/$dylib" \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  -o "$contents/MacOS/NivreluneWorker"
otool -L "$contents/MacOS/NivreluneWorker" | grep -F "@rpath/$dylib" >/dev/null
