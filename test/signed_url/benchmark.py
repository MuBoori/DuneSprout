"""Measure valid, invalid and ordinary GETs on a disposable loopback listener."""
from concurrent.futures import ThreadPoolExecutor
from math import ceil
from pathlib import Path
from statistics import median
from tempfile import TemporaryDirectory
from time import perf_counter
import argparse
import json

from test_wire import listener, request


def measure(port, target, expected, clients, requests):
    def checked(_):
        start = perf_counter()
        status, headers, body = request(port, target)
        elapsed = perf_counter() - start
        if (status, body) != expected:
            raise RuntimeError(f"unexpected response status {status}")
        if expected[1] != b"healthy" and headers.get("cache-control") != "no-store":
            raise RuntimeError("signed response omitted cache policy")
        return elapsed

    with ThreadPoolExecutor(clients) as pool:
        list(pool.map(checked, range(12)))
        start = perf_counter()
        samples = sorted(pool.map(checked, range(requests)))
        wall = perf_counter() - start
    return dict(requests=requests, clients=clients, requests_per_s=requests / wall,
                p50_ms=median(samples) * 1000, p95_ms=samples[ceil(.95 * requests)-1] * 1000)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("fixture", type=Path)
    args = parser.parse_args()
    with TemporaryDirectory(prefix="fw-bench-signed-") as work:
        for run in range(3):
            with listener(str(args.fixture.resolve()), Path(work) / f"events-{run}") as (port, links):
                valid = links["static"]
                prefix, signature = valid.split("&sig=")
                invalid = prefix + "&sig=" + ("A" if signature[0] != "A" else "B") + signature[1:]
                cases = [("ordinary", "/health", (200, b"healthy")),
                         ("signed", valid, (200, b"index")),
                         ("invalid_signature", invalid, (403, b"Forbidden"))]
                for clients in (1, 4):
                    for label, target, response in cases[run:] + cases[:run]:
                        report = measure(port, target, response, clients, 120)
                        print(json.dumps(dict(round=run+1, route=label, **report)), flush=True)


if __name__ == "__main__":
    main()
