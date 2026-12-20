#!/usr/bin/env python3
"""Compare runtime candidates with public PCM fixtures and no audio devices."""

from __future__ import annotations

import argparse
import array
import hashlib
import math
import resource
import struct
import subprocess
import threading
import time
import wave
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
RATE = 16_000
HOP = 128
BATCH = 3
PROFILE_BYTES = 10_151_408
VARIANTS = ("cpu", "cpu1", "cpu2", "cpu4", "cpu-nospin", "cpu-spin500",
            "coreml-gpu", "coreml-ane", "coreml-all")


def fixture(name: str, checksum: str) -> array.array:
    path = ROOT / "Worker/Tests" / name
    if hashlib.sha256(path.read_bytes()).hexdigest() != checksum:
        raise RuntimeError(f"invalid public fixture: {name}")
    with wave.open(str(path), "rb") as reader:
        if reader.getparams()[:3] != (1, 2, RATE):
            raise RuntimeError("unexpected PCM fixture format")
        samples = array.array("h", reader.readframes(reader.getnframes()))
    return array.array("f", (sample / 32768 for sample in samples))


def dbfs(samples: array.array, start: int, end: int) -> float:
    window = samples[start:end]
    return 10 * math.log10(max(1e-16, sum(x*x for x in window) / len(window)))


def similarity(reference: array.array, output: array.array, start: int, end: int) -> float:
    ref = reference[start:end]
    other = output[start:end]
    signal = sum(x*x for x in ref)
    error = sum((x-y)**2 for x, y in zip(ref, other))
    return 10 * math.log10(max(signal, 1e-16) / max(error, 1e-16))


def cpu_seconds() -> float:
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def trial(executable: Path, variant: str, profile: bytes, source: array.array,
          timeout: int) -> array.array | None:
    start = time.monotonic()
    initial_cpu = cpu_seconds()
    messages: list[str] = []
    diagnostics: list[str] = []
    output = array.array("f")
    times: list[float] = []
    with subprocess.Popen([str(executable), "stream", variant], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as worker:
        def drain() -> None:
            for raw in worker.stderr:
                line = raw.decode("utf-8", errors="replace").strip()
                if line.startswith("NL_"):
                    messages.append(line[:400])
                elif len(diagnostics) < 12 and any(token in line.lower() for token in
                        ("device usage:", "estimated cost:", "compute plan", "neuralengine", "preferred compute", "coreml execution provider", "error")):
                    diagnostics.append(line[:400])

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()
        watchdog = threading.Timer(timeout, worker.kill)
        watchdog.daemon = True
        watchdog.start()
        try:
            worker.stdin.write(struct.pack("<I", len(profile)) + profile)
            worker.stdin.flush()
            if worker.stdout.read(4) != b"RDY!":
                raise RuntimeError("worker failed before ready")
            ready_seconds = time.monotonic() - start
            begin = time.monotonic()
            prime = 3 * HOP
            stride = BATCH * HOP
            worker.stdin.write(source[:prime].tobytes())
            worker.stdin.flush()
            for i in range(prime, len(source)-stride+1, stride):
                tick = time.monotonic()
                worker.stdin.write(source[i:i+stride].tobytes())
                worker.stdin.flush()
                block = worker.stdout.read(stride * 4)
                if len(block) != stride * 4:
                    raise RuntimeError("worker returned a short block")
                times.append((time.monotonic()-tick)*1000)
                output.frombytes(block)
            stream_seconds = time.monotonic() - begin
            worker.stdin.close()
            if worker.wait(timeout=10) != 0 or worker.stdout.read():
                raise RuntimeError("unexpected worker termination or output")
            if not output or len(output) != (len(source)-prime)//stride*stride or not all(map(math.isfinite, output)):
                raise RuntimeError("invalid output samples")
        except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
            print(f"{variant} FAILED: {error}", flush=True)
            output = None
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
            for message in (*messages, *diagnostics):
                print(f"{variant}: {message}", flush=True)
            if output is None:
                print(f"{variant} exit={worker.returncode}", flush=True)
    if output is None:
        return None
    expected_provider = "CoreMLExecutionProvider" if variant.startswith("coreml-") else "CPUExecutionProvider"
    if not any(f"provider={expected_provider} " in message for message in messages):
        print(f"{variant} FAILED: no assignment to {expected_provider}", flush=True)
        return None
    times.sort()
    def percentile(fraction: float) -> float:
        return times[math.ceil(fraction*len(times))-1]

    audio_seconds = len(output) / RATE
    cpu = cpu_seconds() - initial_cpu
    print(f"{variant} startup_s={ready_seconds:.3f} stream_s={stream_seconds:.3f} "
          f"audio_s={audio_seconds:.3f} rtf={stream_seconds/audio_seconds:.3f} "
          f"total_cpu_s={cpu:.3f} p50_ms={percentile(.5):.2f} p95_ms={percentile(.95):.2f} "
          f"p99_ms={percentile(.99):.2f} max_ms={times[-1]:.2f}", flush=True)
    return output


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("--variants", nargs="+", choices=VARIANTS, default=VARIANTS)
    parser.add_argument("--timeout", type=int, default=90)
    parser.add_argument("--quiet-gain", type=float, default=0.1)
    args = parser.parse_args()
    if not args.variants or args.variants[0] != "cpu" or not 0 < args.quiet_gain < 1 or args.timeout <= 0:
        parser.error("start with cpu for reference and supply a quiet gain between 0 and 1")

    voice = fixture("voxlock_test_voice_sample.wav", "a3cd4eba63f33ae1001a73144286e877802c141f8189c84ea1461b332817255f")
    source = fixture("voxlock_test_call.wav", "16342ff0b5cefb64cc012a3185c641f8762a78803fa0d9f4966b288669b132b4")
    quiet_start = len(source)
    source.extend(args.quiet_gain*x for x in source[:2*RATE])
    # A controlled 300 ms decay followed by silence, independent of the quiet probe.
    tail_start = len(source) + RATE // 2
    fade = 3 * RATE // 10
    source.extend(source[:RATE//2])
    source.extend(x * (1 - i / fade) for i, x in enumerate(source[RATE//2:RATE//2 + fade]))
    source.extend([0.] * (RATE // 2))
    profile = subprocess.check_output([str(args.executable.resolve()), "enroll"],
                                      input=voice.tobytes(), stderr=subprocess.DEVNULL, timeout=args.timeout)
    if len(profile) != PROFILE_BYTES or not profile.startswith(b"VoxLock-1.2.0-v2"):
        raise RuntimeError("invalid enrollment response")
    reference = None
    failed = False
    for variant in args.variants:
        output = trial(args.executable.resolve(), variant, profile, source, args.timeout)
        if output is None:
            failed = True
            continue
        target = dbfs(output, RATE//4, RATE//2) - dbfs(source, RATE//4, RATE//2)
        other = dbfs(output, 11*RATE, 12*RATE) - dbfs(source, 11*RATE, 12*RATE)
        quiet = dbfs(output, quiet_start+RATE//4, quiet_start+RATE//2) - dbfs(source, quiet_start+RATE//4, quiet_start+RATE//2)
        tail = dbfs(output, tail_start + fade//2, tail_start + fade)
        print(f"{variant} synthetic_tail_dbfs={tail:.2f}", flush=True)
        quality = abs(target) < 6 and other < -20
        print(f"{variant} target_delta_db={target:.2f} other_delta_db={other:.2f} "
              f"quiet_target_delta_db={quiet:.2f} existing_quality_gate={quality}", flush=True)
        failed |= not quality
        if variant == "cpu":
            reference = output
        elif reference is not None:
            snr = similarity(reference, output, 0, len(output))
            quiet_snr = similarity(reference, output, quiet_start+RATE//4, quiet_start+RATE//2)
            tail_snr = similarity(reference, output, tail_start + fade//2, tail_start + fade)
            print(f"{variant} synthetic_tail_snr_db={tail_snr:.2f}", flush=True)
            similar = snr > 20 and quiet_snr > 20 and tail_snr > 20
            print(f"{variant} cpu_reference_snr_db={snr:.2f} quiet_target_snr_db={quiet_snr:.2f} "
                  f"same_pcm={reference == output} similarity_gate={similar}", flush=True)
            failed |= not similar
    return int(failed)


if __name__ == "__main__":
    raise SystemExit(main())
