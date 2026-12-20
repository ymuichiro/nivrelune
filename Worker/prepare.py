#!/usr/bin/env python3
"""Fetch exact build/test inputs. No downloads during app startup."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import stat
import sys
import tarfile
import tempfile
import time
from urllib.error import URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, build_opener


ROOT = Path(__file__).resolve().parent
MODELS = ("Assets/Models/voxlock_enroll.onnx", "Assets/Models/voxlock_chunk_int8.onnx")
FIXTURES = ("Tests/voxlock_test_voice_sample.wav", "Tests/voxlock_test_call.wav")
DYL = "Assets/Runtime/libonnxruntime.1.dylib"
SO = ".fetch-linux/libonnxruntime.so.1"
NOTICES = ("Apache-2.0.txt", "Components.txt", "ONNX-Runtime-MIT.txt",
           "ONNX-Runtime-Privacy.md", "ONNX-Runtime-ThirdPartyNotices.txt", "VoxLock-NOTICE.txt")
SOURCE = "https://github.com/arbazsiddiqui/voxlock/releases/download/sherpa-onnx-models-v2/"
VERSION = "1.32.0"
ORT = f"https://github.com/microsoft/onnxruntime/releases/download/v{VERSION}/"
ARCHIVES = {
    "osx-arm64": "8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043",
    "linux-x64": "bb169b7e374731730d2ae406fb39de7be4b315f413a9132efe896261c31bb503",
}
LINUX_HASH = "4213d6d8c42ac4754865849cb139d31fc39127db6a326babf90bbc81a6eb52fc"
ALLOWED_HOSTS = {"github.com", "release-assets.githubusercontent.com",
                 "objects.githubusercontent.com", "github-releases.githubusercontent.com"}
LIMIT = 64 * 1024 * 1024


class Unsafe(ValueError):
    pass


def safe_url(url):
    parsed = urlsplit(url)
    if parsed.scheme != "https" or parsed.netloc not in ALLOWED_HOSTS:
        raise Unsafe("refused unexpected release host or protocol")


class ReleaseRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        safe_url(newurl)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def check_path(rel, directory=False):
    """Return False only when missing. Never follow links in the checkout."""
    path = ROOT
    for part in Path(rel).parts:
        path = path / part
        try:
            s = path.lstat()
        except FileNotFoundError:
            return False
        if path == ROOT / rel and not directory:
            if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1 or s.st_size > LIMIT:
                raise Unsafe(f"unexpected file type, link or size: {rel}")
        elif not stat.S_ISDIR(s.st_mode):
            raise Unsafe(f"unsafe directory: {rel}")
    return True


def manifest():
    if not check_path("Assets/checksums.txt"):
        raise Unsafe("missing checksums.txt")
    hashes = {}
    required = {*MODELS, *FIXTURES, DYL, *("Notices/" + n for n in NOTICES)}
    for row in (ROOT / "Assets/checksums.txt").read_text("ascii").splitlines():
        sha, name = row.split("  ", 1)
        header = re.fullmatch(r"Assets/Runtime/include/(?:core/providers/)?[a-z0-9_]+\.(?:h|inc)", name)
        if (not header and name not in required) or name in hashes or not re.fullmatch("[0-9a-f]{64}", sha):
            raise Unsafe("malformed checksum entry")
        hashes[name] = sha
    if not required.issubset(hashes) or "Assets/Runtime/include/onnxruntime_cxx_api.h" not in hashes:
        raise Unsafe("incomplete asset manifest")
    return hashes


def check_inventory(hashes):
    # Untracked headers can shadow system headers even when every listed file matches.
    for folder in ("Assets/Runtime", "Assets/Models", "Notices", ".fetch-linux"):
        if not check_path(folder, directory=True):
            continue
        pending = [ROOT / folder]
        while pending:
            for path in pending.pop().iterdir():
                name = path.relative_to(ROOT).as_posix()
                if stat.S_ISDIR(path.lstat().st_mode) and any(k.startswith(name + "/") for k in hashes):
                    pending.append(path)
                elif name not in hashes:
                    raise Unsafe(f"unlisted dependency: {name}")


def verify(path, expected):
    digest = hashlib.sha256()
    with path.open("rb") as src:
        for block in iter(lambda: src.read(1024 * 1024), b""):
            digest.update(block)
    if digest.hexdigest() != expected:
        raise Unsafe(f"SHA-256 mismatch: {path.name}")


def checked_copy(source, destination, expected, deadline=None):
    destination.parent.mkdir(parents=True, exist_ok=True)
    with destination.open("xb") as out:
        while True:
            block = source.read(1024 * 1024)
            if not block:
                break
            if out.tell() + len(block) > LIMIT or (deadline and time.monotonic() > deadline):
                raise Unsafe("asset download exceeded its limit")
            out.write(block)
    verify(destination, expected)


def download(url, destination, expected):
    safe_url(url)
    print("Fetching", destination.name, flush=True)
    for attempt in range(3):
        try:
            with build_opener(ReleaseRedirect()).open(url, timeout=45) as response:
                safe_url(response.geturl())
                if response.status != 200 or int(response.headers.get("Content-Length", "0")) > LIMIT:
                    raise Unsafe("unexpected HTTP response")
                checked_copy(response, destination, expected, time.monotonic() + 240)
            return
        except (URLError, TimeoutError, ConnectionError):
            if destination.exists():
                destination.unlink()
            if attempt == 2:
                raise Unsafe(f"release download failed: {destination.name}") from None
            time.sleep(attempt + 1)


def unpack(archive, selected, staging):
    # The archive was authenticated as a blob. Even so, never ask tar to
    # extract paths, links, ownership, or permissions from the archive.
    pending = set(selected)
    with tarfile.open(archive, "r:gz") as bundle:
        for member in bundle:
            if member.name not in selected:
                continue
            if member.name not in pending or not member.isreg() or member.size > LIMIT:
                raise Unsafe("duplicate or unsafe runtime member")
            pending.remove(member.name)
            rel, expected = selected[member.name]
            with bundle.extractfile(member) as source:
                checked_copy(source, staging / rel, expected)
    if pending:
        raise Unsafe("missing runtime member")


def stage(staging, missing):
    for rel in (*MODELS, *FIXTURES):
        if rel in missing:
            download(SOURCE + Path(rel).name, staging / rel, missing[rel])
    for platform, expected in ARCHIVES.items():
        prefix = f"onnxruntime-{platform}-{VERSION}"
        members = {}
        for rel, sha in missing.items():
            if platform == "osx-arm64" and rel.startswith("Assets/Runtime/"):
                name = rel[len("Assets/Runtime/"):] if rel != DYL else f"lib/libonnxruntime.{VERSION}.dylib"
            elif platform == "linux-x64" and rel == SO:
                name = f"lib/libonnxruntime.so.{VERSION}"
            else:
                continue
            members[prefix + "/" + name] = (rel, sha)
        if members:
            tgz = staging / (prefix + ".tgz")
            download(ORT + tgz.name, tgz, expected)
            unpack(tgz, members, staging)


def prepare(fetch, tests, linux):
    hashes = manifest()
    check_inventory({**hashes, SO: LINUX_HASH})
    if not tests:
        for rel in FIXTURES:
            del hashes[rel]
    if linux:
        hashes[SO] = LINUX_HASH
    missing = {}
    for name, expected in hashes.items():
        if check_path(name):
            verify(ROOT / name, expected)
        elif name.startswith("Notices/") or not fetch:
            raise Unsafe(f"missing {name} (use bash Worker/prepare.sh --fetch for remote assets)")
        else:
            missing[name] = expected
    if missing:
        with tempfile.TemporaryDirectory(prefix=".fetch-", dir=ROOT) as directory:
            staging = Path(directory)
            stage(staging, missing)
            for name in missing:
                if check_path(name):
                    raise Unsafe("dependency changed during preparation")
                dest = ROOT / name
                dest.parent.mkdir(parents=True, exist_ok=True)
                check_path(dest.parent.relative_to(ROOT), directory=True)
                # Exclusive publication prevents overwriting a concurrent checkout or cache.
                os.link(staging / name, dest)
                (staging / name).unlink()
        return prepare(False, tests, linux)
    print(f"PASS SHA-256 and dependency inventory ({len(hashes)} files, runtime {VERSION})")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    choice = parser.add_mutually_exclusive_group()
    choice.add_argument("--fetch", action="store_true", help="fetch absent files only")
    choice.add_argument("--check", action="store_true", help="verify offline (default)")
    parser.add_argument("--build-only", action="store_true", help="omit test audio")
    parser.add_argument("--linux", action="store_true", help="also prepare the Linux x64 test library")
    args = parser.parse_args()
    prepare(args.fetch and os.environ.get("NL_OFFLINE") != "1", not args.build_only, args.linux)


if __name__ == "__main__":
    try:
        main()
    except Unsafe as exc:
        sys.exit(f"Dependency check failed: {exc}")
    except (OSError, ValueError, tarfile.TarError) as exc:
        sys.exit("Dependency check failed: " + type(exc).__name__)
