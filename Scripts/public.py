#!/usr/bin/env python3
"""Public tree guard and deterministic ZIP exporter. Only approved paths are exported."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import zipfile

ROOT = Path(__file__).resolve().parents[1]
LIST = 'Scripts/source-files.txt'
EXT = {'.c', '.rs', '.swift', '.m', '.h', '.py', '.sh', '.command', '.yml', '.md',
       '.plist', '.entitlements', '.xml', '.txt'}
SPECIAL = {'Core/Cargo.lock', 'Core/Cargo.toml', 'Package.resolved', '.gitignore', '.gitattributes', 'LICENSE', 'VERSION'}
EXCLUDE = ('Core/target/', 'build/', '.build/', '.swiftpm/', 'dist/', 'Worker/Assets/Runtime/', 'Worker/Assets/Models/', 'Worker/.fetch-')
RULES = {
    'email': r'(?i)\b[a-z0-9._%+-]+@[a-z0-9-]+\.[a-z0-9.-]*[a-z]{2,}\b',
    'user path': r'(?i)(?:/(?:users|home|workspace/scratch)/|[A-Z]:\\users\\)[^/\\\s]+',
    'private key': r'-----BEGIN (?:[A-Z0-9 ]+ )?PRIVATE KEY-----',
    'known credential': r'(?:\b(?:gh[pousr]_|github_pat_|AKIA|ASIA)[A-Za-z0-9_]{16,}|'
                        r'\bsk-(?:proj-)?[a-zA-Z0-9_-]{28,}|xox[baprs]-[0-9A-Za-z-]{20,})',
    'phone': r'(?<!\d)(?:0[789]0[- ][0-9]{4}[- ][0-9]{4}|0[36]-[0-9]{4}-[0-9]{4})(?!\d)',
    'postal address': r'(?:〒\s*\d{3}-\d{4}|(?:東京都|大阪府|京都府|北海道|[一-龠]{2,3}県)[一-龠]{1,10}[市区郡])',
    'credential URL': r'https?://[^/\s:@]+:[^/@\s]+@',
    'cloud signature': r'(?i)[?&](?:sig|X-Amz-Signature|access_token|private_token)=[A-Za-z0-9%/+_-]{10,}',
    'private signing identity': r'Developer ID (?:Application|Installer): [^"\n]{2,100}\([A-Z0-9]{10}\)',
    'editor control': r'[\u202a-\u202e\u2066-\u2069]',
}
NOTICE = re.compile(r'Worker/Notices/(?:Apache-2\.0|Components|VoxLock-NOTICE|ONNX-Runtime-(?:MIT|ThirdPartyNotices|Privacy))\.(?:txt|md)$')


def findings(name, raw):
    if (not re.fullmatch(r'[A-Za-z0-9_./-]+', name) or
            any(s in ('', '.', '..') for s in name.split('/')) or
            name.startswith(EXCLUDE) or
            (name not in SPECIAL and Path(name).suffix not in EXT) or
            name.startswith('Worker/Notices/') and not NOTICE.fullmatch(name)):
        return ['file type or name']
    if len(raw) > 3_000_000 or b'\0' in raw:
        return ['oversize or binary']
    try:
        data = raw.decode('utf-8-sig')
    except UnicodeError:
        return ['non-UTF8']
    # Verbatim copyright / attribution records may contain author addresses.
    return [label for label, rule in RULES.items()
            if not (NOTICE.fullmatch(name) and label in ('email', 'user path', 'phone', 'postal address'))
            and re.search(rule, data)]


def git(*args):
    return subprocess.check_output(['git', *args], cwd=ROOT)


def inventory():
    if (ROOT/'.git').exists():
        tracked = set(s.decode() for s in git('ls-files', '-z', '--cached', '--others',
                                              '--exclude-standard').split(b'\0') if s)
        deleted = set(s.decode() for s in git('ls-files', '-z', '--deleted').split(b'\0') if s)
        return tracked - deleted
    names = set()
    for base, dirs, files in os.walk(ROOT):
        top = Path(base)
        for d in list(dirs):
            p = top/d
            if p.is_symlink():
                raise ValueError('symlinked directory')
            if (p.relative_to(ROOT).as_posix()+'/').startswith(EXCLUDE) or d == '__pycache__':
                dirs.remove(d)
        for f in files:
            name = (top/f).relative_to(ROOT).as_posix()
            if f in ('.DS_Store',) or name in ('Worker/Tests/voxlock_test_call.wav',
                                               'Worker/Tests/voxlock_test_voice_sample.wav'):
                continue
            names.add(name)
    return names


def verify():
    allowed = (ROOT/LIST).read_text('ascii').splitlines()
    names = inventory()
    if sorted(set(allowed)) != allowed or set(allowed) != names:
        raise ValueError('public inventory mismatch, inspect git status and '+LIST+' locally')
    files = {}
    for name in allowed:
        path = ROOT/name
        if (not path.is_file() or path.is_symlink() or path.resolve() != path
                or path.stat().st_nlink != 1 or path.stat().st_size > 3_000_000):
            raise ValueError('unsafe file, link or size')
        raw = path.read_bytes()
        errors = findings(name, raw)
        if errors:
            raise ValueError(f'{name} flagged ({", ".join(errors)}), contents withheld')
        files[name] = raw
    if (ROOT/'.git').exists():
        # Inspect staged blobs too, including a credential removed only from the work tree.
        for rec in git('ls-files', '--stage', '-z').split(b'\0'):
            if not rec:
                continue
            attrs, name = rec.split(b'\t', 1)
            mode, obj, stage = attrs.decode().split()
            if mode not in ('100644', '100755') or stage != '0':
                raise ValueError('unresolved or unsafe index entry')
            if findings(name.decode(), git('cat-file', 'blob', obj)):
                raise ValueError('unsafe staged content, inspect git diff --cached locally')
    print(f'PASS public inventory and text checks ({len(files)} files)')
    return files


def export(files, dest):
    # Fixed timestamps, empty comments, no user ID, extra metadata, parent Git history or local paths.
    with zipfile.ZipFile(dest, 'x', compression=zipfile.ZIP_DEFLATED, compresslevel=9) as out:
        for name, content in files.items():
            entry = zipfile.ZipInfo('Nivrelune/'+name, (2026, 1, 1, 0, 0, 0))
            entry.create_system = 3
            entry.external_attr = (stat.S_IFREG | (0o755 if name.endswith(('.sh', '.command')) else 0o644)) << 16
            out.writestr(entry, content, compress_type=zipfile.ZIP_DEFLATED, compresslevel=9)
    with zipfile.ZipFile(dest) as z:
        if z.testzip() or len(z.namelist()) != len(files):
            raise ValueError('zip integrity error')
    print(hashlib.sha256(dest.read_bytes()).hexdigest(), dest.name)


if __name__ == '__main__':
    ap = argparse.ArgumentParser()
    ap.add_argument('--zip', type=Path, help='create a new source ZIP outside this tree')
    options = ap.parse_args()
    try:
        result = verify()
        if options.zip:
            export(result, options.zip)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f'Publication check failed. {exc}')
