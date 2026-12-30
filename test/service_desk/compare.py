"""Summarize independently graded Laravel Go, Laravel Rust and DuneSprout trials."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re
from statistics import median

HERE = Path(__file__).resolve().parent
FRAMEWORKS = ("laravel-go", "laravel-rust", "dunesprout")
BRIEF = "7385732fd6e74a37e8f4a70dad0c32c4babd617d240fd19150c0b092280994c5"
RUBRIC = "6c093aabbbef7e5b5c5354b2c5b9c543018b4ebdf85d38c782c2729859b893fd"
CHECKS = (HERE / "rubric.txt").read_text().splitlines()
MEASURES = ("passed", "failed", "unverified", "defects", "tool_calls", "elapsed_ms",
            "input_tokens", "cached_input_tokens", "uncached_input_tokens", "output_tokens",
            "total_tokens")


def require(valid, reason):
    if not valid:
        raise ValueError(reason)


def score(row):
    require(isinstance(row, dict), "expected a trial object")
    require(row.get("framework") in FRAMEWORKS, "unknown framework")
    require(row.get("brief_sha256") == BRIEF, "wrong Service Desk brief")
    require(row.get("effort") == "medium", "expected medium effort")
    for key in ("model", "revision"):
        require(isinstance(row.get(key), str) and row[key].strip(), f"missing {key}")
    for key in ("trial", "tool_calls", "elapsed_ms", "input_tokens", "cached_input_tokens", "output_tokens"):
        minimum = 0 if key in ("tool_calls", "cached_input_tokens", "output_tokens") else 1
        require(type(row.get(key)) is int and row[key] >= minimum, f"invalid {key}")
    require(row["input_tokens"] >= row["cached_input_tokens"], "cached input exceeds total input")
    checks = row.get("checks")
    require(isinstance(checks, dict) and checks.keys() == set(CHECKS), "expected every rubric item exactly once")
    issues = set()
    passed = pending = 0
    for name, result in checks.items():
        if result == "pass":
            passed += 1
        elif result == "unverified":
            pending += 1
        else:
            require(isinstance(result, str) and re.fullmatch(r"fail:[a-z0-9_-]+", result),
                    f"missing outcome or defect identifier for {name}")
            issues.add(result)
    return dict(framework=row["framework"], revision=row["revision"], trial=row["trial"],
                passed=passed, failed=len(CHECKS) - passed - pending, unverified=pending,
                defects=len(issues), tool_calls=row["tool_calls"], elapsed_ms=row["elapsed_ms"],
                input_tokens=row["input_tokens"], cached_input_tokens=row["cached_input_tokens"],
                uncached_input_tokens=row["input_tokens"] - row["cached_input_tokens"],
                output_tokens=row["output_tokens"], total_tokens=row["input_tokens"] + row["output_tokens"])


def report(rows):
    require(sha256((HERE / "TASK.md").read_bytes()).hexdigest() == BRIEF and
            sha256((HERE / "rubric.txt").read_bytes()).hexdigest() == RUBRIC, "benchmark files changed")
    require(isinstance(rows, list) and rows, "expected a nonempty array of graded trials")
    runs = [score(row) for row in rows]
    require(len({row["model"] for row in rows}) == 1, "model changed across trials")
    groups = {name: [run for run in runs if run["framework"] == name] for name in FRAMEWORKS}
    rounds, remainder = divmod(len(runs), len(FRAMEWORKS))
    require(not remainder, "each round must include all three frameworks")
    medians = {}
    for name, group in groups.items():
        require(sorted(run["trial"] for run in group) == list(range(1, rounds + 1)),
                f"missing or duplicate round for {name}")
        require(len({run["revision"] for run in group}) == 1, f"revision changed for {name}")
        medians[name] = {key: median(run[key] for run in group) for key in MEASURES}
    return dict(model=rows[0]["model"], effort="medium", rounds=rounds, runs=runs, medians=medians)


def unique_keys(items):
    data = dict(items)
    require(len(data) == len(items), "duplicate JSON key")
    return data


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=Path, help="JSON array of independently graded first submissions")
    args = parser.parse_args()
    try:
        print(json.dumps(report(json.loads(args.results.read_text(), object_pairs_hook=unique_keys)), indent=2))
    except (OSError, ValueError) as error:
        parser.error(str(error))
