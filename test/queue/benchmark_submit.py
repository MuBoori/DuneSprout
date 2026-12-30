"""Measure fresh release CLI submissions, including process startup and pool setup."""
from concurrent.futures import ThreadPoolExecutor
import json
from math import ceil
import os
from pathlib import Path
from statistics import median
import subprocess
import sys
from time import perf_counter, sleep
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from benchmark_outcomes import classify, summarize
from test_account_catalog import require_owned_environment

require_owned_environment()
demo, grants = sys.argv[1:3]
options = sys.argv[3:]
measure_worker = options == ["--worker"]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]


def sql(query, role="framework_admin"):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                             "-h", socket, "-U", role, "-d", "framework_test"],
                            input=query, text=True, capture_output=True, timeout=15, check=True)
    return result.stdout.strip()


if sql("SHOW fsync; SHOW synchronous_commit") != "on\non":
    raise RuntimeError("Benchmark requires durable commits")
if not json.loads(subprocess.check_output([demo, "migrate", "--json"], timeout=30))["ok"]:
    raise RuntimeError("Migration failed")
for role in ("framework_producer", "framework_worker", "framework_maintenance"):
    sql(f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
sql(Path(grants).read_text(), "framework_migrator")
uri = "postgresql:///?" + urlencode(dict(host=socket, dbname="framework_test", user="framework_producer"))
env = dict(os.environ, FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri)

profile = None
if options == ["--admission-profile"]:
    from admission_profile import AdmissionProfile
    profile = AdmissionProfile(socket, sql)


def submit(index):
    start = perf_counter()
    try:
        result = subprocess.run([demo, "queue:submit", "--json", "--operation-id", f"{index:032x}",
                                 "--mode", "summary", "--delay-ms=0"], env=env,
                                capture_output=True, timeout=15)
        outcome = classify(result.returncode, result.stdout)
    except subprocess.TimeoutExpired:
        outcome = "process_timeout"
    except OSError:
        outcome = "process_unavailable"
    return outcome, perf_counter() - start


if len(options) == 2 and options[0] in ("--pooled", "--drain-pooled"):
    result = subprocess.run([options[1]], env=env, text=True, capture_output=True, timeout=100, check=True)
    trials = [json.loads(line) for line in result.stdout.splitlines()]
    if len(trials) != 12:
        raise RuntimeError("Incomplete pooled producer trials")
    total = sum(trial["successes"] for trial in trials)
    counts = sql("SELECT physical, (SELECT count(*) FROM fw_jobs), (SELECT count(*) FROM demo_work_items) "
                 "FROM fw_job_gate")
    if counts != f"{total}|{total}|{total}":
        raise RuntimeError("Pooled producer counts differ from committed submissions")
    print(result.stdout, end="")
    print(json.dumps(dict(verified_rows=total)), flush=True)
    if options[0] == "--drain-pooled":
        from benchmark_worker import drain
        drain(demo, socket, sql, trials)
    sys.exit(0)

total = 0
attempts = 0
for concurrency in (1, 4, 8):
    trials = []
    with ThreadPoolExecutor(max_workers=concurrency) as executor:
        for trial in range(4):
            size = 8 if trial == 0 else 48
            start = perf_counter()
            results = list(executor.map(submit, range(attempts, attempts + size)))
            seconds = perf_counter() - start
            attempts += size
            row = summarize(trial, results, seconds)
            total += row["successes"]
            if trial == 0:
                warmup = row
            else:
                trials.append(row)
    group = dict(concurrency=concurrency, warmup=warmup, trials=trials,
                 median_successful_rps=median(t["successful_rps"] for t in trials))
    if profile is not None:
        group["admission_profile"] = profile.group(warmup["successes"] + sum(t["successes"] for t in trials))
    print(json.dumps(group), flush=True)

counts = sql("SELECT physical, (SELECT count(*) FROM fw_jobs), (SELECT count(*) FROM demo_work_items) "
             "FROM fw_job_gate")
if counts != f"{total}|{total}|{total}":
    raise RuntimeError("Durable row counts differ from acknowledged submissions")
print(json.dumps(dict(verified_rows=total, attempts_including_warmup=attempts)))


if measure_worker:
    if total != attempts:
        raise RuntimeError("Worker benchmark requires a fully populated backlog")
    worker_uri = "postgresql:///?" + urlencode(dict(host=socket, dbname="framework_test", user="framework_worker"))
    worker_env = dict(os.environ, FRAMEWORK_QUEUE_WORKER_DATABASE_URL=worker_uri)
    completed = 0
    for slots in (1, 2, 4):
        rates = []
        for trial, jobs in enumerate((8, 48, 48, 48)):
            start = perf_counter()
            result = subprocess.run([demo, "queue:work", "--json", "--slots", str(slots),
                                     "--max-jobs", str(jobs), "--max-seconds", "30"],
                                    env=worker_env, capture_output=True, text=True, timeout=45, check=True)
            elapsed = perf_counter() - start
            summary = {"selected": jobs, "succeeded": jobs, "rejected": 0, "released": 0,
                       "terminalized": 0, "lost": 0, "unknown": 0, "errors": 0, "failed": 0, "stop": "job_limit"}
            if json.loads(result.stdout) != dict(schema_version=1, operation="queue:work", ok=True, data=summary):
                raise RuntimeError("Worker reported incomplete or ambiguous processing")
            completed += jobs
            if trial:
                rates.append(jobs / elapsed)
        print(json.dumps(dict(slots=slots, successful_jobs_per_second=rates,
                              median_jobs_per_second=median(rates))), flush=True)
    counts = sql("SELECT (SELECT count(*) FROM fw_jobs WHERE state=2 AND NOT active), "
                 "(SELECT count(*) FROM demo_work_receipts), (SELECT physical FROM fw_job_gate)")
    if completed != total or counts != f"{total}|{total}|{total}":
        raise RuntimeError("Durable completions, receipts and gate count must match submissions")
    print(json.dumps(dict(verified_completions=completed, verified_receipts=completed)))

    # Observe completion through a separate connection. Each timestamp is taken
    # after the query returns and therefore includes observation delay.
    live_jobs = 96
    with subprocess.Popen([demo, "queue:work", "--json", "--slots", "2", "--max-jobs", str(live_jobs),
                           "--max-seconds", "45"], env=worker_env, text=True,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as worker:
        try:
            deadline = perf_counter() + 50
            while sql("SELECT count(*) FROM pg_stat_activity WHERE usename='framework_worker'") == "0":
                if worker.poll() is not None or perf_counter() >= deadline:
                    raise RuntimeError("Live worker startup failed")
                sleep(.025)

            def live_submit(index):
                began = perf_counter()
                outcome, _ = submit(index)
                if outcome != "committed":
                    raise RuntimeError("Live submission failed")
                return f"{index:032x}", began

            observed = {}
            with ThreadPoolExecutor(max_workers=4) as executor:
                submissions = [executor.submit(live_submit, n) for n in range(attempts, attempts + live_jobs)]
                while len(observed) < live_jobs:
                    rows = sql("SELECT j.op_key FROM fw_jobs j "
                               "JOIN demo_work_items i ON i.original_job_id=j.id "
                               "JOIN demo_work_receipts r ON r.work_item_id=i.id "
                               f"WHERE j.op_key >= '{attempts:032x}' AND j.state=2 AND NOT j.active")
                    seen = perf_counter()
                    for key in rows.splitlines():
                        observed.setdefault(key, seen)
                    if len(observed) < live_jobs:
                        if seen >= deadline or worker.poll() not in (None, 0):
                            raise RuntimeError("Live completion observation timed out")
                        sleep(.025)
                starts = dict(f.result() for f in submissions)
            stdout, stderr = worker.communicate(timeout=10)
            if (worker.returncode or stderr or set(starts) != set(observed) or
                    json.loads(stdout)["data"] != dict(summary, selected=live_jobs, succeeded=live_jobs)):
                raise RuntimeError("Live worker evidence mismatch")
            latencies = sorted(1000 * (observed[key] - starts[key]) for key in starts)
            print(json.dumps(dict(live_jobs=live_jobs, slots=2, cli_producers=4,
                                  submit_to_observed_completion_p50_ms=median(latencies),
                                  submit_to_observed_completion_p95_ms=latencies[ceil(.95 * live_jobs)-1])))
        finally:
            if worker.poll() is None:
                worker.terminate()
