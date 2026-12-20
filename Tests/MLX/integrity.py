"""Verify native model tamper rejection with private copies and public PCM."""
from __future__ import annotations

import shutil
import subprocess
import tempfile
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "Tests"))
from runtime import PROFILE_BYTES, fixture


def main() -> None:
    contents = Path(sys.argv[1]).resolve().parent.parent
    directory = contents / "Resources/Models"
    samples = fixture("voxlock_test_voice_sample.wav", "a3cd4eba63f33ae1001a73144286e877802c141f8189c84ea1461b332817255f")
    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)
        shutil.copytree(contents, work / "Contents")
        binary = work / "Contents/MacOS/NivreluneWorkerMLX"
        models = [work / "Contents/Resources/Models" / name
                  for name in ("voxlock_enroll.nlmlx", "voxlock_chunk_int8.nlmlx")]

        def invoke() -> subprocess.CompletedProcess[bytes]:
            return subprocess.run([binary, "enroll"], input=samples.tobytes(),
                                  capture_output=True, timeout=30, check=False)

        ok = invoke()
        if ok.returncode or len(ok.stdout) != PROFILE_BYTES:
            raise RuntimeError("control enrollment failed")
        for model in models:
            with model.open("r+b") as handle:
                handle.seek(-1, 2)
                last = handle.read(1)[0]
                handle.seek(-1, 2)
                handle.write(bytes([last ^ 1]))
            failed = invoke()
            if failed.returncode <= 0 or failed.stdout:
                raise RuntimeError(f"unexpected tampered model response: {model.name}")
            shutil.copyfile(directory / model.name, model)
            print(f"PASS rejected modified {model.name}")


if __name__ == "__main__":
    main()
