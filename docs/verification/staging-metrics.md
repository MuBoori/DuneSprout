# Measuring a single-host staging run

Use [the offline checker](../../scripts/ci/staging_metrics.py) to compare
captured measurements with targets agreed before the run. It reads two
local files. It cannot schedule traffic, open a listener, query PostgreSQL,
approve targets or authorize deployment.

## Before the run

Choose a reviewed Linux x86-64 build. Record the source commit and the
digest of the actual deployment artifact. The source tar digest and the
installation inventory digest identify different objects.

Have the release owner and operator agree on the workload and limits in
writing. Include the controlled PQ client, hardware and CPU allocation,
local PostgreSQL configuration, role and pool sizes, workload mix, arrival
schedule, concurrency, warm-up, sampling cadence, overload response and
failure timeline. Include sign-in, private reads, writes, receipt observation
and logout. Keep a separate record of the [two-account scenario](../release-plan.md#first-deployment-to-qualify).
Hash the reviewed workload document and store it privately.

The numbers and identifiers below are a **synthetic format example**.
They establish no deployment targets. Supply the actual reviewed values.

```json
{
  "schema_version": 1,
  "revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
  "artifact_sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "workload_sha256": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "window_ms": 1000,
  "soak": {
    "windows": 1, "min_offered": 100, "min_successes": 100, "min_refusals": 0,
    "error_ppm": 0, "p95_ms": 20, "p99_ms": 50, "cpu_millicores": 800,
    "rss_mib": 256, "pool_used": 3, "waiting": 2, "oldest_waiting_ms": 50,
    "expired_leases": 0, "failed": 0
  },
  "overload": {
    "windows": 1, "min_offered": 200, "min_successes": 100, "min_refusals": 1,
    "error_ppm": 0, "p95_ms": 40, "p99_ms": 100, "cpu_millicores": 1000,
    "rss_mib": 320, "pool_used": 4, "waiting": 5, "oldest_waiting_ms": 200,
    "expired_leases": 0, "failed": 0
  },
  "drill": {"shutdown_ms": 5000, "alert_ms": 10000, "recovery_ms": 90000, "data_loss_ms": 0}
}
```

Validate the plan and record the printed SHA-256 with the approvals before
any measurements. Keep this digest independently of the sample files.

```sh
python3 -IB scripts/ci/staging_metrics.py "$PLAN"
```

## Capture on separately authorized staging

Write UTF-8 JSON Lines with the measured identity first. Replace
`PLAN_SHA256` with the pre-recorded digest. Use the observed deployment
identity and workload hash. Never copy request bodies, credentials,
session identifiers or customer data into the records.

```jsonl
{"schema_version":1,"revision":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","artifact_sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","workload_sha256":"cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc","plan_sha256":"PLAN_SHA256"}
{"phase":"soak","start_ms":0,"end_ms":1000,"offered":100,"errors":0,"refusals":0,"latency_ms":[[20,95],[50,5]],"cpu_millicores":750,"rss_mib":224,"pool_used":2,"queue":{"waiting":0,"leased":1,"expired_leases":0,"failed":0,"oldest_waiting_ms":null}}
{"phase":"overload","start_ms":0,"end_ms":1000,"offered":200,"errors":0,"refusals":50,"latency_ms":[[30,145],[90,5]],"cpu_millicores":980,"rss_mib":310,"pool_used":4,"queue":{"waiting":3,"leased":1,"expired_leases":0,"failed":0,"oldest_waiting_ms":180}}
{"drill":{"shutdown_ms":4000,"alert_ms":5000,"recovery_ms":60000,"data_loss_ms":0}}
```

1. Record all soak windows followed by all overload windows. Each phase
   starts at zero on a monotonic clock. Use consecutive windows of exactly
   `window_ms`. Count every scheduled request in its arrival window, including
   timeouts and unsent requests as errors. Count only the agreed safe overload
   response as a refusal during overload. In soak it counts as an error.
2. For successful, content-checked requests, round elapsed time up to whole
   milliseconds. Supply increasing pairs of duration and frequency in
   `latency_ms`. Counts are per bucket. The checker pools the histograms
   across each phase and computes nearest-rank percentiles. Offered and
   successful request minima apply to each window. Minimum refusals and
   maximum errors per million offered requests apply to each phase.
3. Record peak CPU in thousandths of a core, peak resident memory in MiB
   and maximum simultaneous pool usage across the agreed service processes.
   Record the `data.queue` object from the [operator snapshot](../postgresql.md#operator-status)
   for each window. Include the monitoring cost and grant usage in the plan.
   A null age means no job is due and contributes zero to the peak.
   Report waiting and leased counts separately. The checker compares sampled
   peaks, so keep the underlying time series for independent review.
4. End with actual elapsed times from shutdown request to exit, injected
   fault to alert receipt, and outage to verified service restoration.
   Measure the lost interval from the most recent contiguous recovered
   acknowledgment to the last acknowledgment before failure. Report zero
   only when every acknowledged operation reconciles. Preserve independent
   logs, receipt counts and the recovery ledger. Missing observations must
   remain incomplete. Never substitute a zero or a timeout budget.

## Compare offline

```sh
python3 -IB scripts/ci/staging_metrics.py "$PLAN" \
  --samples "$SAMPLES" --plan-sha256 "$APPROVED_PLAN_SHA256"
```

Exit 0 means the supplied measurements met the stated budgets. Exit 1
reports violations. Exit 2 means missing or invalid evidence. Keep the
report, both inputs and independent approval record together. The checker
accepts regular files up to 128 KiB for the plan, 64 MiB for measurements,
128 KiB per row and 65,536 distinct durations per phase. It cannot verify
who collected the samples, when the plan was approved, whether the workload
was faithfully executed or whether any other release gate passed.
