"""Validate the recorded maintenance pilot and render its comparison tables."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re

from compare import CHECKS, require, unique_keys

HERE = Path(__file__).resolve().parent
ARMS = {"dune": "DuneSprout", "typed": "DuneSprout + Workflow",
        "go": "Laravel Go", "rust": "Laravel Rust"}
CHANGES = ["Closing", "Reason", "Cancel", "Reopen", "Job v2"]
WORKER_CHECKS = {"legacy_read", "first_worker", "isolated_versions", "first_replay",
                 "second_worker", "both_done", "both_replay"}
MEASURES = ("compiler", "test", "escaped", "expected_compiler", "expected_test",
            "tool_calls", "cached_input_tokens", "uncached_input_tokens",
            "output_tokens", "total_tokens", "elapsed_ms")


def validate(data):
    require(data["effort"] == "medium", "unexpected effort")
    rows = data["trials"]
    expected = {(arm, k) for arm in ARMS for k in range(1, 6)}
    require(len(rows) == len(expected) and {(r["arm"], r["step"]) for r in rows} == expected,
            "expected one submission per arm and change")
    checks = set(CHECKS)
    previous = {}
    failures = {}
    for r in sorted(rows, key=lambda r: r["step"]):
        k, arm = r["step"], r["arm"]
        require(r["change"] == CHANGES[k - 1], "wrong change")
        checks.update(data["additional_checks"][str(k)])
        require(set(r["failed_checks"]) <= checks, "unknown check")
        require(sha256(data["briefs"][str(k)].encode()).hexdigest() == r["brief"],
                "inconsistent maintenance brief")
        for field in ("starting_source", "source"):
            require(re.fullmatch("[0-9a-f]{64}", r[field]), "invalid source digest")
        if k > 1:
            require(previous[arm] == r["starting_source"], "source chain broken")
        if k in (2, 3, 4):
            required = {"legacy_read", "legacy_pending"}
            if k == 2:
                required.add("legacy_not_invented")
            require(required <= set(r["upgrade_passed"]), "upgrade missing")
        previous[arm] = r["source"]
        if k == 5:
            for order in ("upgrade_passed", "legacy_first_passed"):
                require(WORKER_CHECKS <= set(r[order]), "missing version check")
        for key in MEASURES:
            require(type(r[key]) is int and r[key] >= 0, "invalid " + key)
        require(0 < r["total_tokens"] == r["cached_input_tokens"] +
                r["uncached_input_tokens"] + r["output_tokens"], "token mismatch")
        require(r["elapsed_ms"] > 0 and r["tool_calls"] > 0, "missing usage")
        for key in ("compiler", "test", "escaped"):
            require(len(r["findings"].get(key, [])) == r[key], "missing diagnostic")
        require(r["expected_compiler"] + r["expected_test"] == int("red" in r["findings"]),
                "inconsistent pre-change check")
        failed = set(r["failed_checks"])
        prior = failures.get(arm, set())
        require(bool(failed - prior) == bool(r["escaped"]), "unexplained new failure")
        require(bool(failed & prior) == ("inherited" in r["findings"]), "inherited failure")
        failures[arm] = failed
    return rows


def tables(rows):
    totals = []
    for arm in ARMS:
        totals.append(dict(arm=arm, **{key: sum(r[key] for r in rows if r["arm"] == arm)
                                      for key in MEASURES}))

    def table(records, columns):
        lines = ["| " + " | ".join(columns) + " |",
                 "| --- |" + " ---: |" * (len(columns) - 1)]
        for record in records:
            def value(key):
                if key == "arm":
                    return ARMS[record[key]]
                if key == "elapsed_ms":
                    return f'{record[key] / 1000:.3f}'
                return f"{record[key]:,}"
            lines.append("| " + " | ".join(map(value, columns.values())) + " |")
        return "\n".join(lines)

    outcomes = {"App": "arm", "Compiler": "compiler", "Tests": "test",
                "Escaped": "escaped", "Red builds": "expected_compiler",
                "Red tests": "expected_test", "Calls": "tool_calls",
                "Tokens": "total_tokens", "Seconds": "elapsed_ms"}
    return [
        table(totals, outcomes),
        table(totals, {"App": "arm", "Cached input": "cached_input_tokens",
                       "Uncached input": "uncached_input_tokens", "Output": "output_tokens",
                       "Total": "total_tokens"}),
        table(rows, {"App": "arm", "Step": "step", **outcomes})
    ]


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path, help="verify the Markdown report")
    args = parser.parse_args()
    data = json.loads((HERE / "maintenance.json").read_text(), object_pairs_hook=unique_keys)
    rendered = tables(validate(data))
    if args.check:
        report = args.check.read_text()
        require(all(table in report for table in rendered), "report table differs from record")
    else:
        print("\n\n".join(rendered))
