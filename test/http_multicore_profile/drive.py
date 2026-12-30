"""Compare fixed-count exact socket responses with and without serving-domain Memprof."""
import argparse
from contextlib import closing
import hashlib
from http.client import HTTPConnection
import json
import math
import os
from pathlib import Path
import select
import subprocess


def requests(port, case, count):
    path = "/api/text/63" if case == "text" else "/api/json"
    doc = {"data": [{"type": "items", "id": str(n), "attributes": {
        "name": f"item {n}", "active": True, "value": n}} for n in range(1, 17)]}
    expected = b"x" * 128 if case == "text" else json.dumps(doc, separators=(",", ":")).encode()
    with closing(HTTPConnection("127.0.0.1", port, timeout=5)) as conn:
        for _ in range(count):
            conn.request("GET", path, headers={"Accept": "*/*"})
            res = conn.getresponse()
            body = res.read()
            assert res.status == 200 and body == expected, "unexpected HTTP status or body"
            if case == "json":
                assert res.getheader("Content-Type") == "application/vnd.api+json"


def marker(child):
    assert select.select([child.stdout], [], [], 10)[0], "missing profiler marker"
    return child.stdout.readline().strip()


def fixture_environment():
    env = {k: v for k, v in os.environ.items() if not k.startswith("FRAMEWORK_") and k != "DATABASE_URL"}
    env["FRAMEWORK_ENV"] = "test"
    return env


def check_commands(binary):
    for commands in ("STOP\n", "START\nBAD\n", "START\n"):
        result = subprocess.run([binary, "sampled"], input=commands, env=fixture_environment(),
                                capture_output=True, text=True, timeout=10)
        assert result.returncode and not any(line.startswith("{") for line in result.stdout.splitlines()), (
            "incomplete or malformed profiling interval reported success")
    print("Out-of-order, invalid and incomplete intervals refused", flush=True)


def collect(binary, case, mode, count, warmup):
    with subprocess.Popen([binary, mode], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          env=fixture_environment(), text=True) as child:
        try:
            words = marker(child).split()
            assert len(words) == 2 and words[0] == "READY"
            port = int(words[1])
            requests(port, case, warmup)
            child.stdin.write("START\n")
            child.stdin.flush()
            assert marker(child) == "STARTED"
            requests(port, case, count)
            out, _ = child.communicate("STOP\n", timeout=15)
            assert child.returncode == 0
            return json.loads(out)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("--requests", type=int, default=4096)
    parser.add_argument("--output", type=Path)
    args = parser.parse_args()
    assert args.requests >= 512
    binary = args.binary.resolve(strict=True)
    check_commands(binary)
    all_cases = {}
    for case in ("text", "json"):
        plain, sampled = [collect(binary, case, mode, args.requests, 128) for mode in ("plain", "sampled")]
        assert plain["process_live_bytes_before"] > 0 and plain["process_live_bytes_after"] > 0
        assert not plain["rows"] and plain["sampling_rate"] == 0
        managed = [r for r in sampled["rows"] if r["source"].lower() in ("normal", "marshal")]
        samples = sum(r["samples"] for r in managed)
        estimate = sum(r["estimated_bytes"] for r in managed)
        assert all(r["samples"] > 0 and r["estimated_bytes"] ==
                   r["samples"] * sampled["word_bytes"] / sampled["sampling_rate"] for r in sampled["rows"])
        assert samples > 100 and any(r["stack"] for r in managed)
        ratio = estimate / plain["serving_allocated_bytes"]
        assert abs(ratio - 1) < max(.08, 6 / math.sqrt(samples)), (case, samples, ratio)
        print(f"{case}: {samples} managed samples, estimate/plain GC = {ratio:.3f}", flush=True)
        all_cases[case] = dict(sampled=sampled, plain=plain)
    if args.output:
        evidence = dict(binary_sha256=hashlib.sha256(binary.read_bytes()).hexdigest(),
                        warmup=128, requests=args.requests, cases=all_cases)
        args.output.write_text(json.dumps(evidence, separators=(",", ":"))+"\n")


if __name__ == "__main__":
    main()
