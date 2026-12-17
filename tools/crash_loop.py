#!/usr/bin/env python3
"""Kills a writer again and again and checks that nothing it said was done is lost.

    tools/crash_loop.py <zig-search binary> <empty directory> [rounds] [seed] [--no-sync]

Each round starts `zig-search stress`, which writes a repeatable run of puts and deletes and
prints how far it has got after each commit. After a random moment the writer is killed with
SIGKILL, and `zig-search stress-check` opens what is left. It must be the run of changes up to
some point at or after the last commit the writer reported: nothing reported is lost, and
nothing is half there. The next round carries on from that point.
"""
import os
import random
import select
import signal
import subprocess
import sys
import time


def main() -> int:
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    flags = [a for a in sys.argv[1:] if a.startswith("--")]
    if len(args) < 2:
        print(__doc__)
        return 2
    binary, directory = os.path.abspath(args[0]), args[1]
    rounds = int(args[2]) if len(args) > 2 else 200
    seed = int(args[3]) if len(args) > 3 else 1
    rng = random.Random(seed)
    collection = os.path.join(directory, "c")

    position = 0
    reported = 0
    for number in range(1, rounds + 1):
        writer = subprocess.Popen(
            [binary, "stress", collection, str(seed), str(position)] + flags,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        acked = position
        buffered = b""
        try:
            deadline = time.monotonic() + rng.choice([0.02, 0.05, 0.1, 0.2, 0.4, 0.8])
            while time.monotonic() < deadline:
                ready, _, _ = select.select([writer.stdout], [], [], max(0.0, deadline - time.monotonic()))
                if not ready:
                    continue
                chunk = os.read(writer.stdout.fileno(), 65536)
                if not chunk:
                    break
                buffered += chunk
                *lines, buffered = buffered.split(b"\n")
                for line in lines:
                    if line.startswith(b"acked "):
                        acked = int(line.split()[1])
        finally:
            try:
                os.killpg(writer.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        # Whatever it said before it died counts too.
        rest, errors = writer.communicate()
        for line in (buffered + rest).split(b"\n"):
            if line.startswith(b"acked ") and line.split()[1].isdigit():
                acked = int(line.split()[1])
        if writer.returncode != -signal.SIGKILL:
            print(f"round {number}: the writer stopped by itself ({writer.returncode}): {errors.decode(errors='replace')[-2000:]}")
            return 1

        check = subprocess.Popen(
            [binary, "stress-check", collection, str(seed), str(acked)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            start_new_session=True,
        )
        try:
            out, errors = check.communicate(timeout=300)
        finally:
            try:
                os.killpg(check.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
        if check.returncode != 0 or not out.startswith(b"state "):
            print(f"round {number}: FAILED after {acked} reported changes: {errors.decode(errors='replace')[-2000:]}")
            return 1
        state = int(out.split()[1])
        reported += acked - position
        position = state
    print(f"{rounds} kills, {position} changes written, {reported} of them reported before a kill: nothing lost")
    return 0


if __name__ == "__main__":
    sys.exit(main())
