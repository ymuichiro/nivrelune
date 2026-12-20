"""Validate the exact pre-signing payload. No input executable is run by the signer."""
import hashlib
import os
from pathlib import Path
import stat
import sys

REPO = Path(__file__).resolve().parents[1]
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


def validate(root, expected=None, normalize=False, local=False):
    if not root.is_dir() or root.is_symlink():
        fail()
    lock = locked()
    files = {p: None for p in BIN}
    files[APP+'Frameworks/libonnxruntime.1.dylib'] = lock['Assets/Runtime/libonnxruntime.1.dylib']
    files[APP+'Resources/Nivrelune.icns'] = None
    for dest, source in ((APP, 'App'), (DRIVER, 'Driver')):
        files[dest+'Info.plist'] = sha(REPO/source/'Info.plist')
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
        files.update(mlx_files)
        executables.update(MLX_BIN)
    dirs = {parent.as_posix() for name in files for parent in Path(name).parents}
    seen = set()
    digest = hashlib.sha256()
    for path in sorted(root.rglob('*')):
        info = path.lstat()
        name = path.relative_to(root).as_posix()
        if stat.S_ISDIR(info.st_mode) and name in dirs:
            continue
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or name not in files
                or not 0 < info.st_size < 160_000_000):
            fail()
        content_hash = sha(path)
        if files[name] is not None and content_hash != files[name]:
            fail()
        digest.update(f'{name}\0{content_hash}\n'.encode())
        seen.add(name)
    value = digest.hexdigest()
    if seen != set(files) or (expected is not None and expected != value):
        fail()
    if normalize:
        for name in sorted(dirs):
            os.chmod(root/name, 0o755)
        for name in files:
            os.chmod(root/name, 0o755 if name in executables else 0o644)
    return value


if __name__ == '__main__':
    local = sys.argv[2:] == ['--local']
    print(validate(Path(sys.argv[1]), sys.argv[2] if len(sys.argv) == 3 and not local else None,
                   normalize=True, local=local))
