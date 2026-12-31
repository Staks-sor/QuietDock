#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Run inside QuietDock over SSH with the bundled HTTP probe already running."""
import http.client
import json
import math
from pathlib import Path
import re
import statistics
import sys
import threading
import time
import zlib


def counter(path, key):
    for line in Path(path).read_text().splitlines():
        if line.split(maxsplit=1)[:1] == [key]:
            return int(line.split()[1])
    raise ValueError(key)


def available():
    return counter("/proc/meminfo", "MemAvailable:") // 1024


def probe():
    conn = http.client.HTTPConnection("127.0.0.1", 8080, timeout=2)
    try:
        conn.request("GET", "/")
        res = conn.getresponse()
        data = res.read(128).strip()
        if res.status != 200 or not re.fullmatch(rb"QuietDock OK [a-f0-9]{32}", data):
            raise ValueError("Unexpected HTTP response")
        return data
    finally:
        conn.close()


def run(mib, seconds, memory_only=False):
    if not (64 <= mib <= 1024 and 10 <= seconds <= 300):
        raise SystemExit("Expected 64–1024 MiB and 10–300 seconds")
    expected = probe()
    before = available()
    if before < mib + 192:
        raise SystemExit("Insufficient guest headroom for this load")
    oom = counter("/proc/vmstat", "oom_kill")
    blocks = []
    for size in range(0, mib, 16):
        if available() < 176:
            raise SystemExit("Not enough memory to keep a 160 MiB reserve")
        # Initialise every page and periodically checksum it during the run.
        blocks.append(bytes([1 + size // 16]) * (min(16, mib - size) << 20))
    minimum = available()
    rss = counter("/proc/self/status", "VmRSS:") // 1024
    print(f"allocated={mib} MiB rss={rss} MiB available={minimum} MiB", flush=True)
    stop = threading.Event()
    counts = [] if memory_only else [0, 0]
    start = time.monotonic()
    deadline = start + seconds

    def worker(i):
        while not stop.is_set() and time.monotonic() < deadline:
            block = blocks[(2 * counts[i] + i) % len(blocks)]
            zlib.crc32(block)
            counts[i] += 1

    workers = [threading.Thread(target=worker, args=(i,)) for i in range(len(counts))]
    for thread in workers:
        thread.start()
    latencies = []
    errors = 0
    interrupted = False
    try:
        while time.monotonic() < deadline:
            t = time.monotonic()
            minimum = min(minimum, available())
            if minimum < 128:
                raise SystemExit("Low memory, stopping")
            try:
                if probe() != expected:
                    raise ValueError("Volume changed")
                latencies.append((time.monotonic() - t) * 1000)
            except (OSError, ValueError, http.client.HTTPException):
                errors += 1
            time.sleep(max(0, 0.2 - (time.monotonic() - t)))
    except KeyboardInterrupt:
        interrupted = True
    finally:
        stop.set()
        for thread in workers:
            thread.join()
    duration = time.monotonic() - start
    blocks.clear()
    kills = counter("/proc/vmstat", "oom_kill") - oom
    print(json.dumps(dict(seconds=round(duration, 2), allocated_mib=mib,
                          memory_only=memory_only, interrupted=interrupted,
                          rss_mib=rss, available_before=before, min_available=minimum,
                          available_after=available(), oom_kills=kills, ok=len(latencies),
                          errors=errors, worker_iterations=counts,
                          p50_ms=round(statistics.median(latencies), 2) if latencies else None,
                          p95_ms=round(sorted(latencies)[math.ceil(len(latencies)*.95)-1], 2)
                          if latencies else None)))
    if interrupted:
        raise SystemExit(130)
    if errors or kills or not all(counts) or not latencies or probe() != expected:
        raise SystemExit(1)


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[3:] not in ([], ["--memory-only"]):
        raise SystemExit("Usage: python3 - MiB seconds [--memory-only]")
    run(int(sys.argv[1]), int(sys.argv[2]), bool(sys.argv[3:]))
