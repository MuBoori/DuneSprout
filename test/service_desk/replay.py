"""Compare the frozen five-change pilot and the workflow rerun."""
import argparse
import json
from pathlib import Path
from statistics import median

from maintenance import ARMS, HERE, require, tables, unique_keys, validate


def compare(first, replay):
    require(replay["reference"] == "maintenance.json", "wrong reference")
    require(first["model_sha256"] == replay["model_sha256"], "different model")
    before = validate(first)
    after = validate(dict(replay, briefs=first["briefs"],
                          additional_checks=first["additional_checks"]))
    for row in after:
        require(0 <= row["longest_usage_gap_ms"] <= row["elapsed_ms"], "bad usage gap")
        if row["step"] >= 3:
            require(row["full_desk"] == {"http": 200, "close": 15, "cancel": 15},
                    "incomplete full page")
            require(row["hidden_targets"] == {"close": 15, "cancel": 15},
                    "expected distinct prefilled targets")
    require(replay["mutation"] == {
        "submission": {"close_forms": 1, "direct_post": 303, "receipts": 1},
        "without_close": {"close_forms": 0, "direct_post": 403, "receipts": 0}
    }, "rule mutation disagrees with observed behavior")
    lines = [
        "| App | Escaped | Tokens | Change | Seconds | Change | Median seconds per change |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for arm, label in ARMS.items():
        def pair(key, reduce=sum):
            return [reduce(r[key] for r in rows if r["arm"] == arm)
                    for rows in (before, after)]
        old, new = pair("total_tokens")
        t, u = pair("elapsed_ms")
        a, b = pair("escaped")
        m, n = pair("elapsed_ms", median)
        lines.append(f"| {label} | {a} → {b} | {old:,} → {new:,} | {new / old - 1:+.1%} | "
                     f"{t / 1000:.3f} → {u / 1000:.3f} | {u / t - 1:+.1%} | "
                     f"{m / 1000:.3f} → {n / 1000:.3f} |")
    return ["\n".join(lines), *tables(after)]


def read(name):
    return json.loads((HERE / name).read_text(), object_pairs_hook=unique_keys)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", type=Path)
    args = parser.parse_args()
    rendered = compare(read("maintenance.json"), read("replay.json"))
    if args.check:
        report = args.check.read_text()
        require(all(table in report for table in rendered), "rerun table differs from record")
    else:
        print("\n\n".join(rendered))
