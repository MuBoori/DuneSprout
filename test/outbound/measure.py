"""Measure the outbound client on loopback: `dune build @test/outbound/measure --force`.

Prints one JSON object per concurrency. Never part of `runtest`: the figures
depend on the machine and nothing is asserted about their size. The peer is
the owned PQ fixture on the same machine, one process per connection, so its
work competes with the client's for the processors. Every call starts its own
helper process and makes a full handshake. The fields:

- samples: the calls measured, and so the sample count of every percentile;
  one unmeasured call per worker comes first.
- concurrency: the fibers calling at once; peak_helpers: the most helpers that
  ran at once. "max" is the helper cap a client gets by default.
- helper_start_ms: from the return of the spawn to the engine reading the
  helper's status line, less the helper's own handshake time: the process
  start, the root, the TCP connect and any wait for a processor. The fork and
  exec themselves are in call_ms only.
- handshake_ms: reported by the helper in whole milliseconds.
- handshake_bytes_out, handshake_bytes_in: TLS bytes the helper wrote and read
  up to PROFILE_OK (median), without TCP and IP headers.
- call_ms: the whole call.
- cpu_ms_per_call: user and system time of the reaped helpers;
  engine_cpu_ms_per_call: of the calling process. The peer is in neither.
- calls_per_s: samples over the wall time of the row.
"""
import argparse
import json
import os
import statistics

from build_c import resolve_prefix
import fixture

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("probe")
parser.add_argument("helper")
parser.add_argument("server")
parser.add_argument("openssl_prefix")
parser.add_argument("--profile", default=os.environ.get("FW_OUTBOUND_PROFILE"), help="default: $FW_OUTBOUND_PROFILE")
parser.add_argument("--calls", type=int, default=50, help="calls per row, at least ten per worker")
parser.add_argument("--concurrency", default="1,8,max")
args = parser.parse_args()
if not args.profile:
    parser.error("give --profile")

MOST = 64  # the largest max_concurrent an endpoint can declare


def percentile(values, percent):
    return round(statistics.quantiles(values, n=100, method="inclusive")[percent - 1], 2)


def row(runner, concurrency):
    workers = None if concurrency == "max" else int(concurrency)
    calls = max(args.calls, 10 * (workers or MOST))
    with fixture.server(args.server, runner.serve_dir, mode="parallel", connections=calls + (workers or MOST)) as (_, port):
        lines = runner.run([fixture.roomy(port=port, max_concurrent=workers or MOST)], [fixture.call()], max_helpers=None,
                           timeout=600, measure=calls, workers=workers)
    measured, = (line["measured"] for line in lines if "measured" in line)
    start, handshake, sent, received, whole = zip(*measured["samples"])
    # The row really ran at its concurrency, and "max" is what MOST assumes.
    assert len(start) == calls and measured["peak_helpers"] == measured["workers"], measured["peak_helpers"]
    assert workers or measured["workers"] == MOST, measured["workers"]
    start = [total - inside for total, inside in zip(start, handshake)]
    return {
        "profile": args.profile, "concurrency": measured["workers"], "samples": calls,
        "peak_helpers": measured["peak_helpers"],
        "helper_start_ms_p50": percentile(start, 50), "helper_start_ms_p95": percentile(start, 95),
        "handshake_ms_p50": percentile(handshake, 50), "handshake_ms_p95": percentile(handshake, 95),
        "handshake_bytes_out": statistics.median_low(sent), "handshake_bytes_in": statistics.median_low(received),
        "call_ms_p50": percentile(whole, 50), "call_ms_p95": percentile(whole, 95),
        "cpu_ms_per_call": round(measured["helper_cpu_ms"] / calls, 2),
        "engine_cpu_ms_per_call": round(measured["engine_cpu_ms"] / calls, 2),
        "calls_per_s": round(1000 * calls / measured["wall_ms"], 1)}


runner = fixture.ProbeRunner(args.probe, args.helper, args.server, resolve_prefix(args.openssl_prefix), "measure")
try:
    for concurrency in args.concurrency.split(","):
        print(json.dumps(row(runner, concurrency)), flush=True)
finally:
    runner.close()
