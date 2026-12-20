#!/usr/bin/env python3
"""Exercise both IPC modes against the pinned public test mixture, recording nothing."""
import argparse
import array
import hashlib
import math
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import threading
import wave


HERE = Path(__file__).resolve().parent
VOICE = HERE / "voxlock_test_voice_sample.wav"
MIX = HERE / "voxlock_test_call.wav"
PRIME = 384
RATE = 16000
MAGIC = b"VoxLock-1.2.0-v2"
SIZE = 10_151_408


def check(condition, message):
    if not condition:
        raise RuntimeError(message)


def audio(path, sha256):
    check(hashlib.sha256(path.read_bytes()).hexdigest() == sha256, "fixture hash")
    with wave.open(str(path), "rb") as reader:
        check(reader.getparams()[:3] == (1, 2, RATE), "unsupported WAV format")
        src = array.array("h", reader.readframes(reader.getnframes()))
    return array.array("f", (v / 32768 for v in src))


def dbfs(data, start, end):
    clip = data[round(start * RATE):round(end * RATE)]
    return 10 * math.log10(max(1e-16, sum(v*v for v in clip) / len(clip)))


def reference(call, result, n):
    # Optional, external test-only dependency. Never imported by the app.
    from importlib.metadata import version
    check(version("sherpa-onnx") == "2.0.4", "unexpected reference version")
    import sherpa_onnx as so
    root = HERE.parent / "Assets" / "Models"
    vox = so.OfflineSpeechDenoiserVoxLockModelConfig(
        enroll_model=str(root / "voxlock_enroll.onnx"),
        chunk_model=str(root / "voxlock_chunk_int8.onnx"),
        voice_sample=str(VOICE))
    model = so.OfflineSpeechDenoiserModelConfig(voxlock=vox, num_threads=3)
    den = so.OnlineSpeechDenoiser(so.OnlineSpeechDenoiserConfig(model=model))
    expected = list(den.run(call[:PRIME].tolist(), RATE).samples)
    for i in range(PRIME, len(call)-n+1, n):
        expected.extend(den.run(call[i:i+n].tolist(), RATE).samples)
    check(len(expected) == len(result), "reference length")
    signal = sum(y*y for y in expected)
    error = sum((x-y)**2 for x, y in zip(expected, result))
    snr = 10 * math.log10(signal / max(error, 1e-20))
    covariance = sum(x*y for x, y in zip(expected, result)) - sum(expected)*sum(result)/len(result)
    den = math.sqrt((signal-sum(expected)**2 / len(expected)) *
                    (sum(x*x for x in result)-sum(result)**2 / len(result)))
    print(f"reference SNR {snr:.2f} dB, Pearson r {covariance/den:.8f}")
    check(snr > 20, "sherpa-onnx mismatch")


def check_model_integrity(exe, voice):
    # Make a private copy, never alter the user's app. Editing the last byte
    # changes only an ONNX comment, leaving shape, file size and weights intact.
    maindir = Path(exe).parent.parent
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for sub in ("MacOS", "Frameworks", "Resources/Models"):
            (root / sub).mkdir(parents=True)
        app = root / "MacOS/NivreluneWorker"
        lib = "Frameworks/libonnxruntime.1.dylib"
        model = "Resources/Models/voxlock_enroll.onnx"
        shutil.copy(exe, app)
        shutil.copy(maindir / lib, root / lib)
        shutil.copyfile(maindir / model, root / model)
        args = [str(app), "enroll"]
        clean = subprocess.run(args, input=voice, capture_output=True, timeout=30)
        check(clean.returncode == 0 and len(clean.stdout) == SIZE and not clean.stderr,
              "copy of worker or intact graph unusable")
        with (root / model).open("r+b") as f:
            f.seek(-1, 2)
            check(f.read(1) == b".", "fixture comment changed")
            f.seek(-1, 2)
            f.write(b"!")
        edited = subprocess.run(args, input=voice, capture_output=True, timeout=30)
        check(edited.returncode == 4 and not edited.stdout and not edited.stderr,
              "same-size graph mutation accepted or logged")
        print("PASS macOS worker rejects modified graph before inference")


def main():
    os.environ["ORT_DISABLE_TELEMETRY"] = "1"
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path)
    parser.add_argument("--reference", action="store_true",
                        help="compare against an installed sherpa-onnx 2.0.4")
    parser.add_argument("--batch", type=int, choices=(1, 3), default=3,
                        help="select the same NL_BATCH used for the build")
    args = parser.parse_args()
    n = 128 * args.batch
    exe = str(args.executable.resolve())
    check(sys.byteorder == "little", "little-endian host needed")
    voice = audio(VOICE, "a3cd4eba63f33ae1001a73144286e877802c141f8189c84ea1461b332817255f")
    call = audio(MIX, "16342ff0b5cefb64cc012a3185c641f8762a78803fa0d9f4966b288669b132b4")
    if sys.platform == "darwin":
        check_model_integrity(exe, voice.tobytes())
    for mode, invalid, code in [
        ("enroll", voice[:-1].tobytes(), 3),
        ("enroll", bytes(3 * RATE * 4), 3),
        ("enroll", struct.pack("<f", math.nan) + voice[1:].tobytes(), 2),
        ("enroll", voice.tobytes() + b"x", 3),
        ("enroll", bytes(30 * RATE * 4 + 1), 2),
        ("stream", struct.pack("<I", SIZE) + b"X"*16, 2),
        ("stream", struct.pack("<I", SIZE) + MAGIC + b"x", 2),
        ("stream", struct.pack("<I", 0xFFFFFFFF), 2),
    ]:
        p = subprocess.run([exe, mode], input=invalid, capture_output=True, timeout=15)
        check(p.returncode == code and p.stdout == b"" and p.stderr == b"", "invalid input accepted or logged")
    profile = subprocess.check_output([exe, "enroll"], input=voice.tobytes(), timeout=30)
    check(profile[:16] == MAGIC and len(profile) == SIZE, "invalid feature blob")
    # Re-enroll with safe silence around the sample. The same loudest 3 s
    # must be accepted without returning PCM in the profile.
    longer = subprocess.check_output([exe, "enroll"], input=bytes(6400)+voice.tobytes()+bytes(6400), timeout=30)
    check(longer[:16] == MAGIC and len(longer) == SIZE, "long recording")
    stream_in = struct.pack("<I", len(profile)) + profile
    bad = struct.pack("<I", SIZE) + MAGIC + struct.pack("<f", math.inf) + profile[len(MAGIC)+4:]
    fail = subprocess.run([exe, "stream"], input=bad, timeout=30, capture_output=True)
    check(fail.returncode == 2 and not fail.stdout and not fail.stderr, "invalid feature float accepted or logged")
    partial = subprocess.check_output([exe, "stream"], input=stream_in + call[:PRIME+n-128].tobytes(), timeout=30)
    check(partial == b"RDY!", "early output or wrong --batch argument")
    twice = subprocess.check_output([exe, "stream"], input=stream_in + call[:PRIME+n].tobytes(), timeout=30)
    check(len(twice) == 4 + n*4 and twice.startswith(b"RDY!"), "initial packet count")
    times = []
    result = array.array("f")
    with subprocess.Popen([exe, "stream"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as worker:
        watchdog = threading.Timer(180, worker.kill)
        watchdog.daemon = True
        watchdog.start()
        try:
            worker.stdin.write(stream_in)
            worker.stdin.flush()
            check(worker.stdout.read(4) == b"RDY!", "handshake")
            start = time.monotonic()
            worker.stdin.write(call[:PRIME].tobytes())
            worker.stdin.flush()
            for i in range(PRIME, len(call)-n+1, n):
                t = time.monotonic()
                for k in range(args.batch):
                    worker.stdin.write(call[i+k*128:i+(k+1)*128].tobytes())
                    worker.stdin.flush()
                chunk = worker.stdout.read(n*4)
                times.append(1000 * (time.monotonic() - t))
                check(len(chunk) == n*4, "short output")
                result.frombytes(chunk)
            elapsed = time.monotonic() - start
            worker.stdin.close()
            check(worker.wait(timeout=10) == 0 and not worker.stderr.read(), "unexpected stream termination")
            check(not worker.stdout.read(), "unexpected tail")
        finally:
            watchdog.cancel()
            if worker.poll() is None:
                worker.kill()
    check(len(result) == (len(call)-PRIME)//n*n and all(math.isfinite(v) for v in result), "nonfinite output or sample loss")
    times.sort()
    print(f"{len(result)} samples, {len(times)} batches of {args.batch * 8} ms, RTF {elapsed/(len(result)/RATE):.3f}")
    print(f"IPC + inference, p50 {times[len(times)//2]:.2f} ms, p95 {times[math.ceil(len(times)*.95)-1]:.2f} ms, max {times[-1]:.2f} ms")
    for a, b in [(0.25, 0.5), (11, 12)]:
        before = dbfs(call, a, b)
        after = dbfs(result, a, b)
        print(f"{a}–{b} s, {before:.2f} → {after:.2f} dBFS")
        check(abs(before-after) < 6 if a < 1 else before-after > 20, "quality regression")
    if args.reference:
        reference(call, result, n)
    print("PASS")


if __name__ == "__main__":
    main()
