"""Validate the exact pre-signing payload. No input executable is run by the signer."""
from __future__ import annotations
import argparse
import base64
import binascii
import hashlib
import os
import plistlib
from pathlib import Path
import stat
import sys

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO/'Packaging'))
import sparkle
APP = 'Applications/Nivrelune.app/Contents/'
DRIVER = 'Library/Audio/Plug-Ins/HAL/Nivrelune.driver/Contents/'
BIN = {APP+'MacOS/Nivrelune', APP+'MacOS/NivreluneWorker',
       APP+'Frameworks/libonnxruntime.1.dylib', DRIVER+'MacOS/Nivrelune'}
MODEL = ('voxlock_enroll.onnx', 'voxlock_chunk_int8.onnx')
MLX_BIN = {APP+'MacOS/NivreluneWorkerMLX', APP+'Frameworks/libmlx.dylib', APP+'Frameworks/libjaccl.dylib'}


def mlx_locked():
    entries = {}
    for line in (REPO/'Worker/mlx-checksums.txt').read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            digest, name = line.split(maxsplit=1)
            entries[APP+name] = digest
    return entries


def fail():
    raise ValueError("payload differs from the expected release layout or lock")


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def locked():
    entries = {}
    for line in (REPO/'Worker/Assets/checksums.txt').read_text().splitlines():
        if line.strip() and not line.startswith('#'):
            digest, name = line.split(maxsplit=1)
            entries[name] = digest
    return entries


def valid_public_key(key: object) -> bool:
    if not isinstance(key, str):
        return False
    try:
        raw = base64.b64decode(key, validate=True)
        return len(raw) == 32 and any(raw) and base64.b64encode(raw).decode() == key
    except (ValueError, binascii.Error):
        return False


def configure_plist(path: Path, require_key: bool) -> None:
    key = os.environ.get('SPARKLE_PUBLIC_KEY')
    if key is None or key == '':
        if require_key:
            raise ValueError('SPARKLE_PUBLIC_KEY is required for release')
        return
    if not valid_public_key(key):
        raise ValueError('invalid SPARKLE_PUBLIC_KEY')
    data = plistlib.loads(path.read_bytes())
    data['SUPublicEDKey'] = key
    path.write_bytes(plistlib.dumps(data, sort_keys=False))


def verify_plist(path: Path, require_key: bool) -> None:
    actual = plistlib.loads(path.read_bytes())
    key = actual.pop('SUPublicEDKey', None)
    if actual != plistlib.loads((REPO/'App/Info.plist').read_bytes()):
        fail()
    if (key is not None and not valid_public_key(key)) or (require_key and key is None):
        fail()
    if os.environ.get('SPARKLE_PUBLIC_KEY') and key != os.environ['SPARKLE_PUBLIC_KEY']:
        fail()


def validate(root: Path, expected: str | None = None, normalize: bool = False,
             local: bool = False, signed: bool = False, require_key: bool = False) -> str:
    if not root.is_dir() or root.is_symlink():
        fail()
    lock = locked()
    files = {p: None for p in BIN}
    if not signed:
        files[APP+'Frameworks/libonnxruntime.1.dylib'] = lock['Assets/Runtime/libonnxruntime.1.dylib']
    files[APP+'Resources/Nivrelune.icns'] = None
    files[APP+'Info.plist'] = None
    files[DRIVER+'Info.plist'] = sha(REPO/'Driver/Info.plist')
    if signed:
        for bundle in (APP, DRIVER):
            files[bundle+'_CodeSignature/CodeResources'] = None
    for model in MODEL:
        files[APP+'Resources/Models/'+model] = lock['Assets/Models/'+model]
    for notice in (REPO/'Worker/Notices').iterdir():
        if notice.is_symlink() or not notice.is_file() or notice.suffix not in ('.txt', '.md'):
            fail()
        files[APP+'Resources/Notices/'+notice.name] = sha(notice)
    files[APP+'Resources/Notices/Nivrelune-MIT.txt'] = sha(REPO/'LICENSE')
    executables = BIN.copy()
    mlx_files = mlx_locked().copy()
    mlx_files[APP+'MacOS/NivreluneWorkerMLX'] = None
    if not local or any((root/name).exists() or (root/name).is_symlink() for name in mlx_files):
        if signed:
            for name in MLX_BIN:
                mlx_files[name] = None
        files.update(mlx_files)
        executables.update(MLX_BIN)
    spark_files, links, spark_exec = sparkle.layout(APP, signed)
    files.update(spark_files)
    executables.update(spark_exec)
    dirs = {parent.as_posix() for name in (*files, *links) for parent in Path(name).parents}
    seen = set()
    digest = hashlib.sha256()
    for path in sorted(root.rglob('*')):
        info = path.lstat()
        name = path.relative_to(root).as_posix()
        if stat.S_ISLNK(info.st_mode) and name in links and os.readlink(path) == links[name]:
            digest.update(f'{name}\0symlink\0{links[name]}\n'.encode())
            seen.add(name)
            continue
        if info.st_mode & 0o6022:
            fail()
        if stat.S_ISDIR(info.st_mode) and name in dirs:
            continue
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or name not in files
                or not 0 < info.st_size < 160_000_000):
            fail()
        if signed and bool(info.st_mode & 0o111) != (name in executables):
            fail()
        content_hash = sha(path)
        if files[name] is not None and content_hash != files[name]:
            fail()
        digest.update(f'{name}\0{content_hash}\n'.encode())
        seen.add(name)
    value = digest.hexdigest()
    if seen != set(files) | set(links) or (expected is not None and expected != value):
        fail()
    verify_plist(root/APP/'Info.plist', require_key)
    if normalize:
        for name in sorted(dirs):
            os.chmod(root/name, 0o755)
        for name in files:
            os.chmod(root/name, 0o755 if name in executables else 0o644)
    return value


if __name__ == '__main__':
    parser = argparse.ArgumentParser()
    parser.add_argument('root', type=Path)
    parser.add_argument('digest', nargs='?')
    parser.add_argument('--local', action='store_true')
    parser.add_argument('--require-key', action='store_true')
    parser.add_argument('--configure-plist', action='store_true')
    args = parser.parse_args()
    if args.configure_plist:
        configure_plist(args.root, args.require_key)
    else:
        print(validate(args.root, args.digest, normalize=True, local=args.local,
                       require_key=args.require_key))
