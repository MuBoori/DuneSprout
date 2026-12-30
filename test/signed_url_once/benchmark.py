"""Measure single-use signed-link admissions on one gate slot over the real listener.

Driver (default): runs ROUNDS rounds, each on a fresh owned PostgreSQL cluster
through test/with_postgres.py, then prints the median admitted/s with every
round's latency figures. Round (--round, inside the owned cluster): migrates the
fixture schema with the benchmark slot, grants the runtime role, starts the wire
fixture in `bench N` mode, which pre-issues N distinct fresh links, and fires
them with CLIENTS closed-loop threads for SECONDS. Every link is used once, so
every response must be 200; anything else is counted in non_200. Afterwards the
consumption rows and the slot's occupancy must equal the number of admissions.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from math import ceil
import os
from pathlib import Path
import subprocess
import sys
import threading
from statistics import median
from time import perf_counter
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]


def percentile(samples, fraction):
    return samples[max(0, ceil(fraction * len(samples)) - 1)]


def read_links(process, count, timeout):
    from wire_support import read_greeting
    links = list(read_greeting(process, timeout=timeout, limit=count * 6000 + 64, label="bench fixture",
                               chunk=1 << 20).values())
    assert len(links) == count and len(set(links)) == count, "bench fixture links are not distinct"
    return links


def one_round(args):
    sys.path.insert(0, str(ROOT / "test"))
    sys.path.insert(0, str(ROOT / "test/signed_url"))
    import test_account_catalog as catalog
    from wire_support import port_available, request

    catalog.require_owned_environment()
    store_fixture, wire_fixture = args.store_fixture.resolve(), args.wire_fixture.resolve()
    assert subprocess.run([store_fixture, "migrate", "bench"], capture_output=True, text=True, timeout=60,
                          check=True).stdout == "migrated\n"
    catalog.psql("ADMIN", "CREATE ROLE framework_signed_url LOGIN; "
                          "GRANT CONNECT ON DATABASE framework_test TO framework_signed_url")
    catalog.psql("MIGRATION", args.grants.read_text())
    os.environ["FRAMEWORK_TEST_SIGNED_URI"] = "postgresql:///?" + urlencode(dict(
        host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_signed_url"))
    server = catalog.psql("ADMIN", "SHOW server_version")

    port = port_available()
    log_path = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]) / "bench.log"
    started = perf_counter()
    with subprocess.Popen([wire_fixture, str(port), str(log_path), "bench", str(args.links)],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          env=dict(os.environ, FRAMEWORK_ENV="test")) as process:
        try:
            links = read_links(process, args.links, timeout=300)
            issue_s = perf_counter() - started
            queue, lock = iter(links), threading.Lock()
            results, stop = [], [None]

            def worker(_):
                local = []
                while True:
                    with lock:
                        link = next(queue, None)
                    if link is None or (stop[0] is not None and perf_counter() >= stop[0]):
                        return local
                    begin = perf_counter()
                    status, _, body = request(port, link)
                    local.append((perf_counter() - begin, status, body))

            # Warm-up: a few fresh links, excluded from the measurement window.
            warm = [request(port, next(queue)) for _ in range(args.warmup)]
            assert all(r[0] == 200 for r in warm), [r[0] for r in warm]
            start = perf_counter()
            stop[0] = start + args.seconds
            with ThreadPoolExecutor(args.clients) as pool:
                for local in pool.map(worker, range(args.clients)):
                    results.extend(local)
            wall = perf_counter() - start
        finally:
            if process.poll() is None:
                process.kill()
            _, stderr = process.communicate(timeout=10)
    assert not stderr, "bench fixture emitted diagnostics"
    admitted = [lat for lat, status, body in results if status == 200 and body == b"consumed"]
    non_200 = len(results) - len(admitted)
    total = len(admitted) + args.warmup
    assert catalog.psql("ADMIN", "SELECT count(*) FROM fw_signed_url_consumed WHERE slot = 4") == str(total)
    assert catalog.psql("ADMIN", "SELECT occupied FROM fw_signed_url_gate WHERE slot = 4") == str(total)
    latencies = sorted(admitted)
    print(json.dumps(dict(
        server_version=server, clients=args.clients, seconds=round(wall, 3), issued=args.links,
        exhausted=len(results) + args.warmup == args.links, issue_s=round(issue_s, 1),
        requests=len(results), admitted=len(admitted), non_200=non_200,
        admitted_per_s=round(len(admitted) / wall, 1),
        p50_ms=round(percentile(latencies, .50) * 1000, 2) if latencies else None,
        p99_ms=round(percentile(latencies, .99) * 1000, 2) if latencies else None)), flush=True)


def drive(args):
    rounds = []
    for number in range(args.rounds):
        output = subprocess.run(
            [sys.executable, "-B", ROOT / "test/with_postgres.py", "--suite-timeout", "600", "--owned-tree",
             sys.executable, "-B", Path(__file__).resolve(), "--round",
             "--clients", str(args.clients), "--seconds", str(args.seconds), "--links", str(args.links),
             "--warmup", str(args.warmup), args.store_fixture.resolve(), args.wire_fixture.resolve(),
             args.grants.resolve()],
            capture_output=True, text=True, timeout=900)
        if output.returncode:
            raise SystemExit(f"round {number + 1} exited {output.returncode}\n{output.stdout}{output.stderr}")
        report = json.loads(output.stdout.strip().splitlines()[-1])
        print(json.dumps(dict(round=number + 1, **report)), flush=True)
        rounds.append(report)
    print(json.dumps(dict(
        rounds=len(rounds), clients=args.clients,
        admitted_per_s_median=median(r["admitted_per_s"] for r in rounds),
        p50_ms=[r["p50_ms"] for r in rounds], p99_ms=[r["p99_ms"] for r in rounds],
        non_200=sum(r["non_200"] for r in rounds),
        exhausted=any(r["exhausted"] for r in rounds))), flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("store_fixture", type=Path)
    parser.add_argument("wire_fixture", type=Path)
    parser.add_argument("grants", type=Path)
    parser.add_argument("--round", action="store_true", help="run one round inside an owned cluster")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--clients", type=int, default=8)
    parser.add_argument("--seconds", type=float, default=10.0)
    parser.add_argument("--links", type=int, default=30000)
    parser.add_argument("--warmup", type=int, default=16)
    args = parser.parse_args()
    if args.round:
        one_round(args)
    else:
        drive(args)


if __name__ == "__main__":
    main()
