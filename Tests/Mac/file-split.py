#!/usr/bin/env python3
"""Coordinate two owned virtual-only test processes. Never opens audio itself."""
import os
import select
import subprocess
import sys
import time


def ready(process, role):
    output = bytearray()
    deadline = time.monotonic() + 18
    marker = f"READY split-{role}\n".encode()
    while marker not in output:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([process.stdout], [], [], remaining)[0]:
            raise RuntimeError(f"{role} did not become ready")
        chunk = os.read(process.stdout.fileno(), 4096)
        if not chunk:
            detail = process.stderr.read().decode('utf-8', errors='replace').strip()
            raise RuntimeError(f"{role} stopped before ready: {detail}")
        output.extend(chunk)
    return output


def trial(reader, writer, worker, voice, mode):
    children = []
    try:
        flags = {'raw': ['--split-write', voice],
                 'processed': ['--split-write-worker', worker, voice],
                 'realtime': ['--split-write-realtime', worker, voice]}
        commands = [([reader, '--split-read', voice], 'read'),
                    ([writer, *flags[mode]], 'write')]
        outputs = []
        for command, role in commands:
            child = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, bufsize=0)
            children.append(child)
            outputs.append(ready(child, role))
        # The reader is started first so it can observe the writer's first frames.
        for child in children:
            child.stdin.write(b'G')
            child.stdin.close()
            child.stdin = None
        for child, output in zip(children, outputs):
            tail, errors = child.communicate(timeout=15)
            sys.stdout.buffer.write(output + tail)
            if child.returncode:
                sys.stderr.buffer.write(errors)
                raise RuntimeError('split virtual audio test failed')
        sys.stdout.flush()
    finally:
        for child in children:
            if child.poll() is None:
                child.kill()
            child.wait()


if __name__ == '__main__':
    try:
        if len(sys.argv) != 5:
            raise RuntimeError('expected reader, writer, worker and WAV')
        for mode in ('raw', 'processed', 'realtime'):
            print(f'split_file_mode={mode}', flush=True)
            trial(*sys.argv[1:], mode=mode)
    except (OSError, RuntimeError, subprocess.TimeoutExpired) as error:
        sys.exit(f'FAIL split file test: {error}')
