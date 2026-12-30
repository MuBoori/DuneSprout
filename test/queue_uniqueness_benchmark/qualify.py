"""Measure one pooled producer and worker on a private durable PostgreSQL cluster."""
from collections import defaultdict
import json
from math import ceil
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
migration, measure, base_grants, unique_grants = map(Path, sys.argv[1:])
assert psql("ADMIN", "SHOW fsync; SHOW synchronous_commit") == "on\non"
subprocess.run([migration.resolve(), "migrate"], check=True, timeout=45)
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for grants in (base_grants, unique_grants):
    psql("MIGRATION", grants.read_text())

env = dict(os.environ)
for role in ("producer", "worker"):
    env[f"BENCH_{role.upper()}_URI"] = "postgresql:///?" + urlencode(dict(
        host=env["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_" + role))
rows = defaultdict(list)
for line in subprocess.check_output([measure.resolve()], env=env, text=True, timeout=120).splitlines():
    trial, name, submit, work = line.split()
    rows[int(trial), name].append((float(submit), float(work)))
names = ("bench.ordinary", "bench.reserved")
assert set(rows) == {(i, name) for i in range(5) for name in names}
assert all(len(samples) == (6 if i == 0 else 24) for (i, _), samples in rows.items())
expected = 2 * (6 + 4 * 24)
counts = psql("MIGRATION", """SELECT (SELECT count(*) FROM fw_jobs),
    (SELECT count(*) FROM demo_work_items), (SELECT count(*) FROM demo_work_receipts),
    (SELECT count(*) FROM fw_job_uniqueness_v1)""")
assert counts == f"{expected}|{expected}|{expected}|0", counts
settled = psql("MIGRATION", """SELECT j.job_name, count(*) FROM fw_jobs j
    JOIN demo_work_items i ON i.original_job_id=j.id AND i.op_key=j.op_key
    JOIN demo_work_receipts r ON r.work_item_id=i.id
    WHERE j.state=2 AND NOT j.active GROUP BY j.job_name ORDER BY j.job_name""")
assert settled.splitlines() == [f"{name}|{expected // 2}" for name in names], settled
for (trial, name), samples in sorted(rows.items()):
    if trial:
        submit, worker = zip(*samples)
        elapsed = sorted(a+b for a, b in samples)
        print(json.dumps(dict(trial=trial, job=name, samples=len(samples),
                              submit_median_us=median(submit), worker_median_us=median(worker),
                              lifecycle_median_us=median(elapsed), lifecycle_p95_us=elapsed[ceil(.95*len(elapsed))-1])))
print(f"Verified {expected} jobs, domain records and receipts with zero remaining reservations")
