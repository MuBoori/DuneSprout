"""Compare release fixture render costs through the real loopback HTTP listener."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from http.client import HTTPConnection, HTTPException
from math import ceil
from pathlib import Path
import argparse
import json
import os
import re
import select
import signal
import statistics
import subprocess
import sys
import time


@contextmanager
def listener(binary, report):
    with subprocess.Popen([binary], stdout=subprocess.PIPE, text=True,
                          env=dict(os.environ, FRAMEWORK_ENV="test")) as proc:
        try:
            if not select.select([proc.stdout], [], [], 15)[0]:
                raise RuntimeError("listener readiness timed out")
            address = re.fullmatch(r"LISTENING 127\.0\.0\.1:(\d+)\n", proc.stdout.readline())
            if not address:
                raise RuntimeError("fixture listener returned invalid readiness")
            yield int(address.group(1))
        finally:
            try:
                os.kill(proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            deadline = time.monotonic() + 5
            while True:
                pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
                if pid:
                    break
                if time.monotonic() >= deadline:
                    os.kill(proc.pid, signal.SIGKILL)
                    _, status, usage = os.wait4(proc.pid, 0)
                    break
                time.sleep(0.005)
            proc.returncode = os.waitstatus_to_exitcode(status)
            if proc.returncode != -signal.SIGTERM:
                raise RuntimeError(f"listener terminated unexpectedly ({proc.returncode})")
            # Darwin reports bytes; Linux reports KiB for the same wait4 field.
            rss_bytes = usage.ru_maxrss if sys.platform == "darwin" else usage.ru_maxrss * 1024
            report.update(cpu_user_s=usage.ru_utime, cpu_system_s=usage.ru_stime,
                          cpu_total_s=usage.ru_utime + usage.ru_stime, peak_rss_bytes=rss_bytes)

def request(port):
    started = time.perf_counter()
    connection = HTTPConnection("127.0.0.1", port, timeout=30)
    try:
        connection.request("GET", "/bounded")
        response = connection.getresponse()
        body = response.read()
        if (response.status, response.getheader("Content-Length"), body) != (200, "7", b"bounded"):
            raise RuntimeError("unexpected HTTP fixture response")
    finally:
        connection.close()
    return time.perf_counter() - started

def block(round_number, label, executable, concurrency, warmup_count, sample_count):
    report = {"round": round_number, "tag": label, "clients": concurrency,
              "requests": sample_count, "warmup": warmup_count}
    with listener(executable, report) as port, ThreadPoolExecutor(concurrency) as clients:
        def attempt(_):
            try:
                return request(port)
            except (OSError, HTTPException, RuntimeError):
                return None

        warmup = list(clients.map(attempt, range(warmup_count)))
        started = time.perf_counter()
        outcomes = list(clients.map(attempt, range(sample_count)))
        wall = time.perf_counter() - started
        samples = sorted(latency for latency in outcomes if latency is not None)
        report.update(wall_s=wall, requests_per_s=len(samples) / wall,
                      errors=sample_count - len(samples), warmup_errors=warmup.count(None))
        if samples:
            report.update(p50_ms=statistics.median(samples) * 1000,
                          p95_ms=samples[ceil(0.95 * len(samples)) - 1] * 1000)
    report["cpu_ms_per_total_request"] = report["cpu_total_s"] * 1000 / (sample_count + warmup_count)
    print(json.dumps(report, sort_keys=True), flush=True)
    return report["errors"] == report["warmup_errors"] == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", required=True, nargs=2, metavar=("LABEL", "EXECUTABLE"))
    parser.add_argument("--candidate", required=True, nargs=2, metavar=("LABEL", "EXECUTABLE"))
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=4)
    parser.add_argument("--requests", type=int, default=20)
    args = parser.parse_args()
    if sys.platform not in ("darwin", "linux"):
        parser.error("listener resource accounting supports Darwin and Linux")
    if args.rounds < 1 or args.warmup < 1 or args.requests < 1:
        parser.error("round, warmup and request counts must be positive")
    revisions = [(label, Path(binary).resolve()) for label, binary in (args.baseline, args.candidate)]
    if any(not binary.is_file() or not os.access(binary, os.X_OK) for _, binary in revisions):
        parser.error("each fixture executable must exist and be executable")
    all_succeeded = True
    for round_number in range(1, args.rounds + 1):
        order = revisions if round_number % 2 else revisions[::-1]
        for concurrency in (1, 4):
            for label, binary in order:
                succeeded = block(round_number, label, binary, concurrency, args.warmup, args.requests)
                all_succeeded = all_succeeded and succeeded
    return 0 if all_succeeded else 1


if __name__ == "__main__":
    sys.exit(main())
