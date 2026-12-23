#!/usr/bin/env python3
"""Compare CPU and MLX workers through their actual IPC ABI."""

from __future__ import annotations

import argparse
import array
import math
import struct
import subprocess
import sys
import threading
import time
from pathlib import Path

TESTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(TESTS))
from runtime import HOP, PROFILE_BYTES, RATE, cpu_seconds, dbfs, fixture, similarity

PROFILE_SHAPES = (("enroll_n", (257, 376)), ("k", (32, 2, 64, 298)),
                  ("v", (32, 2, 298, 64)))
MAGIC = b"VoxLock-1.2.0-v2"
LABELS = ("cpu", "mlx_fp16")


def enroll_worker(label: str, executable: Path, voice: array.array, timeout: int) -> bytes:
    start = time.perf_counter()
    cpu_start = cpu_seconds()
    result = subprocess.run([str(executable), "enroll"], input=voice.tobytes(),
                            capture_output=True, timeout=timeout)
    elapsed = time.perf_counter()-start
    if result.returncode != 0:
        detail = result.stderr.decode("utf-8", errors="replace")[:800].strip()
        raise ValueError(f"enrollment exit={result.returncode} {detail}")
    profile = result.stdout
    if len(profile) != PROFILE_BYTES or not profile.startswith(MAGIC):
        raise ValueError("invalid enrollment message")
    values = array.array("f")
    values.frombytes(profile[len(MAGIC):])
    if not any(values) or not all(math.isfinite(value) and abs(value) < 1e6 for value in values):
        raise ValueError("invalid enrollment features")
    print(f"{label} enrollment_s={elapsed:.3f} enrollment_cpu_s={cpu_seconds()-cpu_start:.3f} profile_bytes={len(profile)}", flush=True)
    return profile


def compare_profiles(label: str, reference: bytes, candidate: bytes) -> None:
    ref = array.array("f")
    actual = array.array("f")
    ref.frombytes(reference[len(MAGIC):])
    actual.frombytes(candidate[len(MAGIC):])
    expected = sum(math.prod(shape) for _, shape in PROFILE_SHAPES)
    if len(ref) != expected or len(actual) != expected:
        raise ValueError("invalid enrollment profile shape")
    offset = 0
    for name, shape in PROFILE_SHAPES:
        length = math.prod(shape)
        end = offset+length
        print(f"{label} enrollment_{name}_snr_db={similarity(ref, actual, offset, end):.2f}", flush=True)
        offset = end


def stream_worker(label: str, executable: Path, profile: bytes, source: array.array,
                  batch: int, timeout: int) -> array.array:
    elapsed_start = time.perf_counter()
    cpu_start = cpu_seconds()
    output = array.array("f")
    times: list[float] = []
    messages = bytearray()
    with subprocess.Popen([str(executable), "stream"], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as worker:
        def drain() -> None:
            while block := worker.stderr.read(8192):
                if len(messages) < 8192:
                    messages.extend(block[:8192-len(messages)])

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()
        watchdog = threading.Timer(timeout, worker.kill)
        watchdog.daemon = True
        watchdog.start()
        try:
            worker.stdin.write(struct.pack("<I", len(profile))+profile)
            worker.stdin.flush()
            if worker.stdout.read(4) != b"RDY!":
                raise ValueError("worker failed before RDY!")
            ready_seconds = time.perf_counter()-elapsed_start
            start = time.perf_counter()
            prime = 3*HOP
            stride = HOP*batch
            worker.stdin.write(source[:prime].tobytes())
            worker.stdin.flush()
            for offset in range(prime, len(source)-stride+1, stride):
                tick = time.perf_counter()
                worker.stdin.write(source[offset:offset+stride].tobytes())
                worker.stdin.flush()
                block = worker.stdout.read(stride*4)
                if len(block) != stride*4:
                    raise ValueError(f"short output after {len(times)} batches")
                output.frombytes(block)
                times.append((time.perf_counter()-tick)*1000)
            processing_seconds = time.perf_counter()-start
            worker.stdin.close()
            if worker.wait(timeout=10) != 0 or worker.stdout.read():
                raise ValueError("unexpected termination or trailing output")
        finally:
            watchdog.cancel()
            if worker.poll() is None:
                worker.kill()
            worker.wait()
            try:
                worker.stdin.close()
            except BrokenPipeError:
                pass
            reader.join()
            if worker.returncode != 0 and messages:
                print(f"{label} stderr={messages.decode('utf-8', errors='replace')[:1000]}", flush=True)
    if len(output) != (len(source)-prime)//stride*stride or not all(math.isfinite(value) for value in output):
        raise ValueError("invalid stream output length or values")
    times.sort()

    def percentile(fraction: float) -> float:
        return times[math.ceil(fraction*len(times))-1]

    seconds = len(output)/RATE
    print(f"{label} startup_s={ready_seconds:.3f} batches={len(times)} audio_s={seconds:.3f} "
          f"stream_s={processing_seconds:.3f} rtf={processing_seconds/seconds:.3f} "
          f"total_cpu_s={cpu_seconds()-cpu_start:.3f} p50_ms={percentile(.5):.2f} "
          f"p95_ms={percentile(.95):.2f} p99_ms={percentile(.99):.2f} max_ms={times[-1]:.2f}", flush=True)
    return output


def quality(label: str, source: array.array, output: array.array, quiet_start: int,
            tail_start: int, reference: array.array | None) -> bool:
    fade = 3*RATE//10
    target = dbfs(output, RATE//4, RATE//2)-dbfs(source, RATE//4, RATE//2)
    other = dbfs(output, 11*RATE, 12*RATE)-dbfs(source, 11*RATE, 12*RATE)
    quiet = dbfs(output, quiet_start+RATE//4, quiet_start+RATE//2)-dbfs(source, quiet_start+RATE//4, quiet_start+RATE//2)
    tail = dbfs(output, tail_start+fade//2, tail_start+fade)
    valid = abs(target) < 6 and other < -20
    print(f"{label} target_delta_db={target:.2f} other_delta_db={other:.2f} quiet_target_delta_db={quiet:.2f} "
          f"synthetic_tail_dbfs={tail:.2f} existing_quality_gate={valid}", flush=True)
    if reference is not None:
        total_snr = similarity(reference, output, 0, len(output))
        quiet_snr = similarity(reference, output, quiet_start+RATE//4, quiet_start+RATE//2)
        tail_snr = similarity(reference, output, tail_start+fade//2, tail_start+fade)
        similar = total_snr > 20 and quiet_snr > 20 and tail_snr > 20
        print(f"{label} cpu_reference_snr_db={total_snr:.2f} quiet_target_snr_db={quiet_snr:.2f} "
              f"synthetic_tail_snr_db={tail_snr:.2f} similarity_gate={similar}", flush=True)
        valid &= similar
    return valid


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    for label in LABELS:
        parser.add_argument(label, type=Path)
    parser.add_argument("--batch", type=int, choices=(1, 3), default=3)
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--reference-mlx", type=Path,
                        help="verify bit-identical streaming output to an earlier MLX worker with the same CPU profile")
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("timeout must be positive")
    voice = fixture("voxlock_test_voice_sample.wav", "a3cd4eba63f33ae1001a73144286e877802c141f8189c84ea1461b332817255f")
    source = fixture("voxlock_test_call.wav", "16342ff0b5cefb64cc012a3185c641f8762a78803fa0d9f4966b288669b132b4")
    quiet_start = len(source)
    source.extend(.1*x for x in source[:2*RATE])
    tail_start = len(source)+RATE//2
    fade = 3*RATE//10
    source.extend(source[:RATE//2])
    source.extend(x*(1-i/fade) for i,x in enumerate(source[RATE//2:RATE//2+fade]))
    source.extend([0.]*(RATE//2))

    reference: array.array | None = None
    cpu_profile: bytes | None = None
    failed = False
    for label in LABELS:
        executable = getattr(args, label).resolve()
        try:
            profile = enroll_worker(label, executable, voice, args.timeout)
            if label == "cpu":
                cpu_profile = profile
            elif cpu_profile is not None:
                compare_profiles(label, cpu_profile, profile)
            output = stream_worker(label, executable, profile, source, args.batch, args.timeout)
            failed |= not quality(label, source, output, quiet_start, tail_start, reference)
            if label == "cpu":
                reference = output
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            print(f"{label} FAILED: {error}", flush=True)
            failed = True
    if args.reference_mlx is not None and cpu_profile is not None:
        try:
            baseline = stream_worker("mlx_reference", args.reference_mlx.resolve(), cpu_profile,
                                     source, args.batch, args.timeout)
            candidate = stream_worker("mlx_candidate", args.mlx_fp16.resolve(), cpu_profile,
                                      source, args.batch, args.timeout)
            identical = baseline.tobytes() == candidate.tobytes()
            print(f"mlx_stream_bit_identical={identical} samples={len(candidate)}", flush=True)
            failed |= not identical
        except (OSError, ValueError, subprocess.TimeoutExpired) as error:
            print(f"MLX stream equivalence FAILED: {error}", flush=True)
            failed = True
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
