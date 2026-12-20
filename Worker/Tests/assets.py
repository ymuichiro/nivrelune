#!/usr/bin/env python3
"""Offline supply-chain regression checks, independent of the asset cache."""
import hashlib
import importlib.util
import io
from pathlib import Path
import shutil
import tarfile
import tempfile
import unittest
from unittest.mock import patch

SOURCE = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("prepare", SOURCE / "prepare.py")
prepare = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prepare)


class Inputs(unittest.TestCase):
    def setUp(self):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        self.root = Path(d.name)
        override = patch.object(prepare, "ROOT", self.root)
        override.start()
        self.addCleanup(override.stop)
        (self.root / "Assets").mkdir()
        self.lock = self.root / "Assets/checksums.txt"
        shutil.copyfile(SOURCE / "Assets/checksums.txt", self.lock)
        shutil.copytree(SOURCE / "Notices", self.root / "Notices")

    def test_offline(self):
        with patch.object(prepare, "download", side_effect=AssertionError):
            with self.assertRaisesRegex(prepare.Unsafe, "missing"):
                prepare.prepare(False, True, False)

    def test_invalid_source(self):
        for url in ("http://github.com/foo", "https://github.com.other.invalid/",
                    "https://github.com@localhost/", "file:///tmp/foo"):
            with self.assertRaises(prepare.Unsafe):
                prepare.safe_url(url)

    def test_strict_manifest(self):
        original = self.lock.read_text()
        for row in (original.splitlines()[0], "0"*64 + "  Assets/Runtime/include/../../escape.h",
                    "x"*64 + "  Assets/Runtime/include/extra.h"):
            self.lock.write_text(original + row + "\n")
            with self.assertRaises(prepare.Unsafe):
                prepare.manifest()

    def test_unlisted_header(self):
        extra = self.root / "Assets/Runtime/include/vector"
        extra.parent.mkdir(parents=True)
        extra.write_bytes(b"bogus header")
        with self.assertRaisesRegex(prepare.Unsafe, "unlisted"):
            prepare.prepare(True, False, False)

    def test_no_overwrite_on_corruption(self):
        existing = self.root / prepare.MODELS[0]
        existing.parent.mkdir()
        existing.write_bytes(b"invalid")
        with patch.object(prepare, "download", side_effect=AssertionError):
            with self.assertRaisesRegex(prepare.Unsafe, "SHA-256"):
                prepare.prepare(True, True, False)
        self.assertEqual(existing.read_bytes(), b"invalid")

    def test_links(self):
        parent = self.root / "Assets/Models"
        parent.symlink_to(self.root, target_is_directory=True)
        with self.assertRaises(prepare.Unsafe):
            prepare.prepare(True, True, False)
        parent.unlink()
        parent.mkdir()
        asset = self.root / prepare.MODELS[0]
        asset.symlink_to(self.lock)
        with self.assertRaises(prepare.Unsafe):
            prepare.prepare(True, True, False)

    def test_archive_selection(self):
        archive = self.root / "input.tar.gz"
        sha = hashlib.sha256(b"abc").hexdigest()
        for kind in ("regular", "symlink", "hardlink", "duplicate", "missing", "corrupt"):
            dest = self.root / kind
            with tarfile.open(archive, "w:gz") as tar:
                tar.addfile(tarfile.TarInfo("../outside"))
                if kind != "missing":
                    info = tarfile.TarInfo("only")
                    if kind in ("symlink", "hardlink"):
                        info.type = tarfile.SYMTYPE if kind == "symlink" else tarfile.LNKTYPE
                        info.linkname = "../outside"
                        tar.addfile(info)
                    else:
                        info.size = 3
                        tar.addfile(info, io.BytesIO(b"xyz" if kind == "corrupt" else b"abc"))
                        if kind == "duplicate":
                            tar.addfile(info, io.BytesIO(b"abc"))
            selected = {"only": ("good", sha)}
            if kind == "regular":
                prepare.unpack(archive, selected, dest)
                self.assertEqual((dest / "good").read_bytes(), b"abc")
            else:
                with self.assertRaises(prepare.Unsafe):
                    prepare.unpack(archive, selected, dest)
            self.assertFalse((self.root / "outside").exists())

    def test_size_limit(self):
        with patch.object(prepare, "LIMIT", 2):
            with self.assertRaisesRegex(prepare.Unsafe, "limit"):
                prepare.checked_copy(io.BytesIO(b"abc"), self.root / "file", "0"*64)


if __name__ == "__main__":
    unittest.main()
