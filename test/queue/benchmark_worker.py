"""Time the normal queue worker draining an independently committed backlog."""

import json
import os
from statistics import median
import subprocess
from time import perf_counter
from urllib.parse import urlencode


SLOTS = (1, 2, 4)
BATCHES = (8, 96, 96, 96)


def verify_backlog(sql, expected, completed):
    counts = sql("""
        WITH expected AS (
          SELECT 'e' || lpad(to_hex(n), 31, '0') AS op_key
          FROM generate_series(0, %d) n
        )
        SELECT (SELECT physical FROM fw_job_gate),
               (SELECT count(*) FROM fw_jobs),
               (SELECT count(*) FROM demo_work_items),
               (SELECT count(*) FROM demo_work_receipts),
               count(*) FILTER (
                 WHERE j.active AND j.state=0 AND j.attempt=0 AND r.id IS NULL),
               count(*) FILTER (
                 WHERE NOT j.active AND j.state=2 AND j.attempt=1 AND r.id IS NOT NULL)
        FROM expected e
        JOIN fw_jobs j ON j.op_key=e.op_key AND j.job_name='demo.process_work_item' AND j.version=1
        JOIN demo_work_items i ON i.original_job_id=j.id AND i.op_key=e.op_key
                             AND i.mode='summary' AND i.requested_delay_ms=0 AND i.pruned_job_id IS NULL
        LEFT JOIN demo_work_receipts r ON r.work_item_id=i.id
        """ % (expected - 1))
    required = (expected, expected, expected, completed, expected - completed, completed)
    if counts != "|".join(map(str, required)):
        raise RuntimeError("Queue backlog, success phase and linked receipt counts differ from expected")


def drain(demo, socket, sql, producer_trials):
    expected_trials = [(slots, trial, jobs) for slots in SLOTS
                       for trial, jobs in enumerate(BATCHES)]
    if [(row["fibers"], row["trial"], row["attempts"]) for row in producer_trials] != expected_trials:
        raise RuntimeError("Unexpected pooled producer workload")
    if any(row["successes"] != row["attempts"] for row in producer_trials):
        raise RuntimeError("Pooled producer did not confirm the entire worker backlog")

    expected = len(SLOTS) * sum(BATCHES)
    verify_backlog(sql, expected, 0)
    worker_uri = "postgresql:///?" + urlencode(
        dict(host=socket, dbname="framework_test", user="framework_worker"))
    worker_env = dict(os.environ, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=worker_uri)
    completed = 0
    for slots in SLOTS:
        measurements = []
        for trial, jobs in enumerate(BATCHES):
            start = perf_counter()
            result = subprocess.run([demo, "queue:work", "--json", "--slots", str(slots),
                                     "--max-jobs", str(jobs), "--max-seconds", "30"],
                                    env=worker_env, capture_output=True, timeout=45)
            elapsed = perf_counter() - start
            summary = dict(selected=jobs, succeeded=jobs, rejected=0, released=0, terminalized=0,
                           lost=0, unknown=0, errors=0, failed=0, stop="job_limit")
            if result.returncode or result.stderr or json.loads(result.stdout) != dict(
                    schema_version=1, operation="queue:work", ok=True, data=summary):
                raise RuntimeError(f"Worker batch failed at slots={slots}, trial={trial}")
            completed += jobs
            verify_backlog(sql, expected, completed)
            measurements.append(dict(jobs=jobs, drain_seconds=round(elapsed, 4),
                                     jobs_per_second=round(jobs / elapsed, 2)))
        print(json.dumps(dict(slots=slots, warmup=measurements[0], trials=measurements[1:],
                              median_jobs_per_second=median(row["jobs_per_second"]
                                                             for row in measurements[1:]))), flush=True)
    print(json.dumps(dict(verified_completions=completed, verified_receipts=completed,
                          worker_errors=0)), flush=True)
