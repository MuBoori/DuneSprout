"""Compare offline single-host measurements with a pre-recorded plan."""
import argparse
from collections import Counter
import hashlib
import json
from pathlib import Path
import re
import stat
import sys


IDENTITY = ("schema_version", "revision", "artifact_sha256", "workload_sha256")
PHASES = ("soak", "overload")
HOST = ("cpu_millicores", "rss_mib", "pool_used")
QUEUE = ("waiting", "expired_leases", "failed", "oldest_waiting_ms")
DRILL = ("shutdown_ms", "alert_ms", "recovery_ms", "data_loss_ms")
MAX_LINE = 128 * 1024


def require(condition):
    if not condition:
        raise ValueError("invalid staging evidence")


def parse(raw):
    def unique(pairs):
        result = dict(pairs)
        require(len(result) == len(pairs))
        return result

    require(0 < len(raw) <= MAX_LINE)
    return json.loads(raw.decode("utf-8"), object_pairs_hook=unique)


def fields(record, keys):
    require(isinstance(record, dict) and record.keys() == set(keys))


def count(value, *, minimum=0):
    require(type(value) is int and minimum <= value < 2**63)
    return value


def plan_for(raw):
    plan = parse(raw)
    fields(plan, (*IDENTITY, "window_ms", *PHASES, "drill"))
    require(count(plan["schema_version"]) == 1)
    for key, width in (("revision", 40), ("artifact_sha256", 64), ("workload_sha256", 64)):
        require(isinstance(plan[key], str) and re.fullmatch("[a-f0-9]{%d}" % width, plan[key]))
    count(plan["window_ms"], minimum=1)
    for name in PHASES:
        limits = plan[name]
        fields(limits, ("windows", "min_offered", "min_successes", "min_refusals", "error_ppm",
                        "p95_ms", "p99_ms", *HOST, *QUEUE))
        for key in limits:
            count(limits[key], minimum=1 if key in ("windows", "min_offered", "min_successes") else 0)
        require(limits["p95_ms"] <= limits["p99_ms"] and limits["error_ppm"] <= 1_000_000)
    require(plan["soak"]["min_refusals"] == 0)
    fields(plan["drill"], DRILL)
    for value in plan["drill"].values():
        count(value)
    return plan


def phase_summary(name, limits, window_ms, read_row):
    totals = Counter()
    peaks = dict.fromkeys((*HOST, *QUEUE, "leased"), 0)
    histogram = Counter()
    violations = set()
    for window in range(limits["windows"]):
        row = read_row()
        fields(row, ("phase", "start_ms", "end_ms", "offered", "errors", "refusals", "latency_ms",
                     *HOST, "queue"))
        require(row["phase"] == name and count(row["start_ms"]) == window * window_ms
                and count(row["end_ms"]) == (window + 1) * window_ms)
        offered = count(row["offered"])
        errors = count(row["errors"])
        refused = count(row["refusals"])
        require(name == "overload" or refused == 0)
        require(isinstance(row["latency_ms"], list))
        previous, successes = -1, 0
        for bucket in row["latency_ms"]:
            require(isinstance(bucket, list) and len(bucket) == 2)
            ms, amount = bucket
            require(count(ms) > previous)
            previous = ms
            successes += count(amount, minimum=1)
            histogram[ms] += amount
            require(len(histogram) <= 65536)
        require(successes + errors + refused == offered)
        totals.update(offered=offered, successes=successes, errors=errors, refusals=refused)
        if offered < limits["min_offered"]:
            violations.add("min_offered")
        if successes < limits["min_successes"]:
            violations.add("min_successes")
        queue = row["queue"]
        fields(queue, (*QUEUE, "leased"))
        age = queue["oldest_waiting_ms"]
        if age is not None:
            require(count(queue["waiting"]) > 0)
        for key in peaks:
            value = row[key] if key in HOST else queue[key]
            if key == "oldest_waiting_ms" and value is None:
                continue  # No waiting job was due.
            peaks[key] = max(peaks[key], count(value))

    if totals["refusals"] < limits["min_refusals"]:
        violations.add("min_refusals")
    offered = totals["offered"]
    # Round the error fraction up. A single error can never round to zero.
    result = dict(**totals, **peaks, duration_ms=limits["windows"] * window_ms, p95_ms=None, p99_ms=None,
                  error_ppm=(totals["errors"] * 1_000_000 + offered - 1) // offered if offered else None)
    seen = 0
    for ms, amount in sorted(histogram.items()):
        seen += amount
        for rank in (95, 99):
            key = f"p{rank}_ms"
            if result[key] is None and 100 * seen >= rank * totals["successes"]:
                result[key] = ms
    for key in (*HOST, *QUEUE, "p95_ms", "p99_ms", "error_ppm"):
        if result[key] is None or result[key] > limits[key]:
            violations.add(key)
    return result, {name + "." + key for key in violations}


def evaluate(raw, stream, expected):
    require(hashlib.sha256(raw).hexdigest() == expected)
    samples = hashlib.sha256()

    def read_row():
        line = stream.readline(MAX_LINE + 1)
        samples.update(line)
        return parse(line)

    plan = plan_for(raw)
    report = {key: plan[key] for key in IDENTITY}
    report["plan_sha256"] = expected
    header = read_row()
    require(header == report and count(header["schema_version"]) == 1)
    violations = set()
    for name in PHASES:
        report[name], failed = phase_summary(name, plan[name], plan["window_ms"], read_row)
        violations.update(failed)
    last = read_row()
    fields(last, ("drill",))
    fields(last["drill"], DRILL)
    require(stream.read(1) == b"")
    report["drill"] = last["drill"]
    for key in DRILL:
        if count(last["drill"][key]) > plan["drill"][key]:
            violations.add("drill." + key)
    return dict(report, samples_sha256=samples.hexdigest(), violations=sorted(violations),
                within_budgets=not violations)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("--samples", type=Path)
    parser.add_argument("--plan-sha256")
    args = parser.parse_args()
    require(stat.S_ISREG(args.plan.lstat().st_mode))
    with args.plan.open("rb") as stream:
        raw = stream.read(MAX_LINE + 1)
    if args.samples is None:
        require(args.plan_sha256 is None)
        plan_for(raw)
        print(hashlib.sha256(raw).hexdigest())
        return 0
    info = args.samples.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_size <= 64 * 1024 * 1024)
    with args.samples.open("rb") as stream:
        report = evaluate(raw, stream, args.plan_sha256)
    print(json.dumps(report, sort_keys=True))
    return 0 if report["within_budgets"] else 1


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, ValueError, RecursionError):
        print("Invalid or incomplete staging plan or measurements.", file=sys.stderr)
        sys.exit(2)
