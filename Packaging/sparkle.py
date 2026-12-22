"""Pinned Sparkle distribution layout and content hashes."""
from __future__ import annotations
import fcntl
import hashlib
import os
from pathlib import Path
import stat
import subprocess
import tempfile

LOCK = Path(__file__).resolve().with_name('sparkle-checksums.txt')
FRAMEWORK = 'Sparkle.framework/'
NOTICE = 'Resources/Notices/Sparkle-LICENSE.txt'
VERSION = '2.11.0'
ARCHIVE = f'Sparkle-{VERSION}.tar.xz'
ARCHIVE_SHA = '34940e60a4f8a0b1c3bcbb8a6ecc15a0708b55d0b667e9a3bfc732df354bb89e'
TOOLS = ('BinaryDelta', 'generate_appcast', 'generate_keys', 'sign_update')


def locked() -> dict[str, tuple[str, str]]:
    entries = {}
    for line in LOCK.read_text().splitlines():
        if line and not line.startswith('#'):
            kind, value, name = line.split()
            entries[name] = (kind, value)
    return entries


def layout(app: str, signed: bool = False) -> tuple[dict[str, str | None], dict[str, str], set[str]]:
    files: dict[str, str | None] = {}
    links: dict[str, str] = {}
    executables: set[str] = set()
    for name, (kind, value) in locked().items():
        if name == 'LICENSE':
            path = app+NOTICE
        elif name.startswith(FRAMEWORK):
            path = app+'Frameworks/'+name
        else:
            continue
        if kind == 'L':
            links[path] = value
            continue
        if kind == 'X':
            executables.add(path)
        files[path] = None if signed and (kind == 'X' or name.endswith('/_CodeSignature/CodeResources')) else value
    return files, links, executables


def verify_cache(root: Path) -> None:
    entries = locked()
    if root.is_symlink() or not root.is_dir():
        raise ValueError('unsafe Sparkle cache')
    dirs = {parent.as_posix() for name in entries for parent in Path(name).parents}
    seen = set()
    for name in ('Sparkle.framework', 'bin', 'LICENSE'):
        top = root/name
        for path in (top, *top.rglob('*')):
            rel = path.relative_to(root).as_posix()
            info = path.lstat()
            if stat.S_ISDIR(info.st_mode) and rel in dirs:
                continue
            kind, expected = entries[rel]
            if kind == 'L':
                if not stat.S_ISLNK(info.st_mode) or os.readlink(path) != expected:
                    raise ValueError('unexpected Sparkle symlink')
            elif (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or
                  bool(info.st_mode & 0o111) != (kind == 'X') or
                  info.st_mode & 0o6022 or
                  hashlib.sha256(path.read_bytes()).hexdigest() != expected):
                raise ValueError('unexpected Sparkle cache entry')
            seen.add(rel)
    if seen != set(entries):
        raise ValueError('incomplete Sparkle cache')


def verify_archive(path: Path) -> None:
    if path.is_symlink() or not path.is_file() or hashlib.sha256(path.read_bytes()).hexdigest() != ARCHIVE_SHA:
        raise ValueError('Sparkle archive integrity mismatch')


def fetch(root: Path) -> None:
    # Serialize cache preparation. A partial, interrupted extraction is resumed
    # from the verified archive, and the full cache is checked on every build.
    if root.is_symlink() or not root.is_dir():
        raise ValueError('unsafe Sparkle cache')
    lock = os.open(root/'.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(lock, 'rb') as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        archive = root/ARCHIVE
        if archive.is_symlink():
            raise ValueError('unsafe Sparkle archive')
        with tempfile.TemporaryDirectory(prefix='.fetch.', dir=root) as directory:
            stage = Path(directory)
            if not archive.exists():
                if os.environ.get('NL_OFFLINE') == '1':
                    raise ValueError('Sparkle archive unavailable in offline cache')
                download = stage/ARCHIVE
                subprocess.run(['curl', '--fail', '--location', '--proto', '=https', '--tlsv1.2',
                                '--retry', '2', '-o', str(download),
                                f'https://github.com/sparkle-project/Sparkle/releases/download/{VERSION}/{ARCHIVE}'],
                               check=True)
                verify_archive(download)
                download.rename(archive)
            verify_archive(archive)
            selected = ('Sparkle.framework', 'bin', 'LICENSE')
            missing = [name for name in selected if not os.path.lexists(root/name)]
            if missing:
                subprocess.run(['tar', '-xf', str(archive), '-C', str(stage), './Sparkle.framework',
                                './LICENSE', *(f'./bin/{name}' for name in TOOLS)], check=True)
                verify_cache(stage)
                for name in missing:
                    (stage/name).rename(root/name)
            verify_cache(root)
    print(f'PASS pinned Sparkle {VERSION} archive and cache')


if __name__ == '__main__':
    import sys
    if sys.argv[1] == '--fetch':
        fetch(Path(sys.argv[2]))
    else:
        verify_cache(Path(sys.argv[1]))
