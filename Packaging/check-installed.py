"""After signing, compare every resource and reject any extra paths in the installer."""
from pathlib import Path
import plistlib
import sys

root = Path(sys.argv[1])
local_mode = sys.argv[2:] == ['local']
repo = Path(__file__).resolve().parents[1]
app = 'Applications/Nivrelune.app/Contents/'
driver = 'Library/Audio/Plug-Ins/HAL/Nivrelune.driver/Contents/'
files = {app+'Resources/Nivrelune.icns', app+'MacOS/Nivrelune', app+'MacOS/NivreluneWorker',
         app+'Frameworks/libonnxruntime.1.dylib', driver+'MacOS/Nivrelune'}
import hashlib
checks = {name: digest for digest, name in (line.split(maxsplit=1) for line in
          (repo/'Worker/Assets/checksums.txt').read_text().splitlines() if line and not line.startswith('#'))}
for prefix, local in ((app, 'App'), (driver, 'Driver')):
    files.update((prefix+'Info.plist', prefix+'_CodeSignature/CodeResources'))
    actual = plistlib.loads((root/prefix/'Info.plist').read_bytes())
    if (actual != plistlib.loads((repo/local/'Info.plist').read_bytes()) or
            actual['CFBundleShortVersionString'] != (repo/'VERSION').read_text().strip()):
        sys.exit('incorrect bundle metadata')
for p in (repo/'Worker/Notices').iterdir():
    name = app+'Resources/Notices/'+p.name
    files.add(name)
    if (root/name).read_bytes() != p.read_bytes():
        sys.exit('notice mismatch')
mit = app+'Resources/Notices/Nivrelune-MIT.txt'
files.add(mit)
if (root/mit).read_bytes() != (repo/'LICENSE').read_bytes():
    sys.exit('missing license')
for base in ('voxlock_enroll.onnx', 'voxlock_chunk_int8.onnx'):
    name = app+'Resources/Models/'+base
    files.add(name)
    if hashlib.sha256((root/name).read_bytes()).hexdigest() != checks['Assets/Models/'+base]:
        sys.exit('model mismatch')
mlx = {app+name: digest for digest, name in (line.split(maxsplit=1) for line in
       (repo/'Worker/mlx-checksums.txt').read_text().splitlines() if line and not line.startswith('#'))}
mlx_worker = app+'MacOS/NivreluneWorkerMLX'
if not local_mode or any((root/name).exists() or (root/name).is_symlink() for name in (*mlx, mlx_worker)):
    files.update(mlx)
    files.add(mlx_worker)
    for name, digest in mlx.items():
        # Dylibs are verified against the source hash before signing. Their signed bytes differ.
        if not name.endswith('.dylib') and hashlib.sha256((root/name).read_bytes()).hexdigest() != digest:
            sys.exit('MLX asset mismatch')
dirs = {p.as_posix() for name in files for p in Path(name).parents}
for path in root.rglob('*'):
    rel = path.relative_to(root).as_posix()
    if path.is_symlink() or path.stat().st_mode & 0o6002:
        sys.exit('unsafe payload permissions or symlink')
    if path.is_dir() and rel in dirs:
        continue
    if not path.is_file() or rel not in files:
        sys.exit('unexpected file in pkg')
    files.remove(rel)
if files:
    sys.exit('incomplete installer')
