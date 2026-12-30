"""Time pooled ordered or ordinary admission and settlement; verify every durable effect."""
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
flags = sys.argv[5:]
assert flags in ([], ["--callbacks"])
callbacks = bool(flags)
migration, measure, base_grants, chain_grants = map(Path.resolve, map(Path, sys.argv[1:5]))
assert psql("ADMIN", "SHOW fsync; SHOW synchronous_commit") == "on\non"
subprocess.run([migration, "migrate-callbacks" if callbacks else "migrate"], check=True, timeout=45)
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
for grants in (base_grants, chain_grants):
    psql("MIGRATION", grants.read_text())
env = dict(os.environ)
for role in ("producer", "worker"):
    env[f"BENCH_{role.upper()}_URI"] = "postgresql:///?" + urlencode(dict(
        host=env["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_" + role))
samples = defaultdict(list)
for line in subprocess.check_output([measure, *flags], env=env, text=True, timeout=180).splitlines():
    trial, size, mode, submit, settle = line.split()
    samples[int(trial), int(size), mode].append((float(submit), float(settle)))
modes = ("ordered", "callback" if callbacks else "ordinary")
sizes = (3, 5, 8) if callbacks else (2, 4, 8)
assert set(samples) == {(r, n, m) for r in range(5) for n in sizes for m in modes}
for (r, _, _), values in samples.items():
    assert len(values) == (2 if r == 0 else 12)
per_mode = sum(sizes) * (2 + 4 * 12)
settled = psql("MIGRATION", """SELECT j.job_name,count(*) FROM fw_jobs j
    JOIN demo_work_items i ON i.original_job_id=j.id AND i.op_key=j.op_key
    JOIN demo_work_receipts r ON r.work_item_id=i.id
    WHERE j.state=2 AND NOT j.active GROUP BY j.job_name ORDER BY j.job_name""")
expected_jobs = ([f"bench.ordered|{2 * per_mode}"] if callbacks else
                 [f"bench.ordered|{per_mode}", f"bench.ordinary|{per_mode}"])
assert settled.splitlines() == expected_jobs, settled
members = 2 * per_mode if callbacks else per_mode
if callbacks:
    callback_count = psql("MIGRATION", """SELECT count(*) FROM fw_job_chain_members_v1 m
        JOIN fw_jobs j ON j.id=m.job_id
        WHERE right(j.op_key, 2)='08' AND j.state=2 AND NOT j.active""")
    assert int(callback_count) == len(sizes) * (2 + 4 * 12), callback_count
counts = psql("MIGRATION", """SELECT physical,(SELECT count(*) FROM fw_jobs),
    (SELECT count(*) FROM demo_work_items),(SELECT count(*) FROM demo_work_receipts),
    (SELECT count(*) FROM fw_job_chain_members_v1) FROM fw_job_gate""")
assert counts == "|".join(map(str, [2*per_mode]*4 + [members])), counts
for n in sizes:
    for m in modes:
        values = [v for r in range(1, 5) for v in samples[r, n, m]]
        submit, worker = zip(*values)
        totals = sorted(a + b for a, b in values)
        print(json.dumps(dict({"jobs" if callbacks else "steps": n}, mode=m, samples=len(values), submit_ms=median(submit),
                              settle_ms=median(worker), total_ms=median(totals),
                              p95_ms=totals[ceil(.95 * len(totals)) - 1])))
print(f"Verified {2 * per_mode} terminal jobs, domain records and receipts, {members} chain members")
