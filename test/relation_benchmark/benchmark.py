"""Measure related-row loading and parent selection in an isolated PostgreSQL cluster."""
import json
from math import ceil
import os
from pathlib import Path
from statistics import median
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
psql("MIGRATION", """
CREATE TABLE benchmark_parents(id bigint PRIMARY KEY);
CREATE TABLE benchmark_children(id bigint PRIMARY KEY, parent_id bigint NOT NULL,
    CONSTRAINT benchmark_parent_fk FOREIGN KEY(parent_id) REFERENCES benchmark_parents(id));
CREATE INDEX benchmark_children_lookup ON benchmark_children(parent_id, id);
INSERT INTO benchmark_parents SELECT generate_series(1,4096);
INSERT INTO benchmark_children SELECT id*10+n,id FROM benchmark_parents CROSS JOIN generate_series(1,4) n;
ANALYZE benchmark_parents;
ANALYZE benchmark_children;
GRANT SELECT ON benchmark_parents, benchmark_children TO framework_app;
""")
psql("ADMIN", "ALTER ROLE framework_app SET log_statement='all'")
log = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"
start = log.stat().st_size
output = subprocess.check_output([Path(sys.argv[1]).resolve()], text=True, timeout=120)
samples = {name: [] for name in ("eager", "individual", "where_has", "where_doesnt_have")}
for line in output.splitlines():
    name, trial, elapsed = line.split()
    times = samples[name]
    assert int(trial) == len(times) + 1
    times.append(float(elapsed))
with log.open("rb") as stream:
    stream.seek(start)
    statements = filters = 0
    for line in stream:
        statements += b"WITH args AS (SELECT" in line
        filters += b"WITH fw_related AS NOT MATERIALIZED" in line
assert filters == 2 * 21, filters
assert statements == 21 * (1 + 32), statements
for name, times in samples.items():
    assert len(times) == 20
    workload = dict(parents=32, children=128) if name in ("eager", "individual") else dict(
        candidate_parents=64, selected_parents=32)
    print(json.dumps(dict(method=name, trials=len(times), **workload,
                          median_ms=round(median(times), 3),
                          p95_ms=round(sorted(times)[ceil(.95 * len(times)) - 1], 3))))
print(f"Verified {statements} related-row SELECTs and {filters} parent-filter SELECTs including warm-ups.")
