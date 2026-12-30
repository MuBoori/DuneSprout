"""Summarize every retained round without selecting favorable samples."""
import argparse
from collections import defaultdict
import json
from statistics import median


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("samples")
    args = parser.parse_args()
    groups = defaultdict(list)
    with open(args.samples) as stream:
        for line in stream:
            row = json.loads(line)
            groups[(row["case"], row["variant"], row["domains"], row["reuse"])].append(row)
    metrics = ["requests_per_second", "p50_ms", "p95_ms", "p99_ms",
        "managed_bytes_per_accounted_request", "server_peak_rss_mib",
        "server_measured_cpu_seconds", "client_cpu_seconds", "connections"]
    summary = []
    for (case, variant, domains, reuse), rows in sorted(groups.items()):
        record = dict(case=case, variant=variant, domains=domains, reuse=reuse,
            rounds=len(rows), errors=sum(row["errors"] for row in rows))
        for metric in metrics:
            values = [row[metric] for row in rows if metric in row]
            if values:
                record[metric] = dict(median=median(values), min=min(values), max=max(values))
        summary.append(record)
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
