"""Summarize retained Memprof stack observations using the nearest framework frame."""
from collections import Counter
import gzip
import json
from pathlib import Path
import re
import sys


def group(stack):
    for frame in stack:
        if not frame.startswith(("Framework_", "Dune__exe__Handlers", "Dune__exe__Profile")):
            continue
        m = re.search(r"\(([^():]+):\d+\)$", frame)
        file = m[1] if m else ""
        if file in {"json_api.ml", "handlers.ml"}:
            return "handler/rendering"
        if file in {"contract.ml", "dispatch.ml", "reply.ml"}:
            return "dispatch/response"
        if file in {"scope.ml", "output.ml", "trace_id.ml", "scoped_log.ml"}:
            return "scope/trace/output"
        if file in {"framework_http_bootstrap.ml", "request_head.ml", "ingress.ml"}:
            return "transport/ingress"
        return "other framework/fixture"
    return "runtime/library (no framework frame)"


def summarize(path):
    with (gzip.open(path, "rt") if path.suffix == ".gz" else path.open()) as stream:
        data = json.load(stream)
    for case, obs in data["cases"].items():
        counts, tops = Counter(), Counter()
        for row in obs["sampled"]["rows"]:
            source = row["source"]
            counts[source, group(row["stack"])] += row["samples"]
            tops[source, tuple(row["stack"][:2])] += row["samples"]
        unit = obs["sampled"]["word_bytes"] / obs["sampled"]["sampling_rate"] / data["requests"]
        print(case, "  samples  estimated B/request")
        for key, n in sorted(counts.items()):
            print(*key, n, round(n * unit, 1), sep="\t")
        for source in sorted({key[0] for key in counts}):
            print("Leading locations", source)
            for (_, stack), n in [(k, n) for k, n in tops.most_common() if k[0] == source][:5]:
                print(n, round(n * unit, 1), *stack, sep="\t")


if __name__ == "__main__":
    summarize(Path(sys.argv[1]))
