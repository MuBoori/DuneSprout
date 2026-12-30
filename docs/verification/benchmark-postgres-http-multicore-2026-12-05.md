# Matched installed PostgreSQL HTTP listener benchmark

With 16 aggregate database waiters, median successful throughput was **4,812
requests/s on one HTTP domain** and **4,542 requests/s on two HTTP domains**.
There were zero denials. The paired goodput differences for two domains were
+0.8%, −8.9%, and −8.5%. Median successful p95 rose from 2.040 ms to 3.029
ms. The two-domain listener also used more CPU and resident memory in every
round. This workload and host provide no evidence of a two-domain advantage
with the normal waiting budget.

With zero database waiters, the listeners denied about 86% of attempted
requests with the expected HTTP 503. Two domains completed more HTTP
responses per second in this control. Median successful goodput increased
from 2,887 to 3,180 requests/s, while 503 throughput increased from 18,081
to 19,600 responses/s. Read these alongside the denial rate and the much
higher normal-load goodput.

## Method

The same release-installed executable served the same typed public
`GET /notes/17` via the normal one-domain API and the opt-in POSIX
two-domain API. Both used one owned PostgreSQL 19.0 database with 64 rows,
a private Unix socket and a column-limited read login. One domain owned a
pool of two connections. Two domains each owned a one-connection pool and
half the wait budget. Preflight checked the measured row, an adjacent row
with different bytes, a missing row, and the presence of two backends. The
harness checked that backends drained to zero after each listener exited.

Measurements used macOS 27.2 on an Apple M1 Pro with ten logical CPUs,
OCaml 5.5.2, Dune 3.25.0, and Go 1.27.4. The PostgreSQL fixture used
`fsync=on`, `synchronous_commit=on`, `shared_buffers=128MB`,
`work_mem=4MB`, `max_connections=100`, `wal_level=replica`, and
`unix_socket_permissions=0700`. The client ran with eight concurrent
request loops and `GOMAXPROCS=2`. Both listeners allowed eight HTTP
connections, kept up to 16 requests per connection with a two-second idle
limit, and had identical HTTP request (25 s), pool checkout (2 s), SQL
statement (20 s), and SQL lock (15 s) deadlines.

The campaign ran three alternating pairs per wait setting, 512 warmup
requests and 4,096 measured attempts per sample, using fresh load generator
processes for each phase. The load generator validated the exact status,
content type and body for every accepted response. All 49,152 measured
attempts completed, and no unexpected errors occurred in warmup or
measurement. Attempted and complete HTTP throughput are therefore equal
in these samples. Latencies cover successful requests, and medians below
are medians of the individual rounds.

Listener CPU uses the process's own user plus system CPU from the
post-warmup sample until the measured client exits, including request work
across both domains. Peak RSS is the kernel high-water mark over the whole
listener lifetime, including startup, warmup, and shutdown. The raw records
also contain the two lifetime CPU components. Measurements exclude
PostgreSQL CPU and memory. Per-request allocation was not measured.

The run used an engineering quiet window on a shared desktop. Ordinary
desktop and antivirus activity remained. These are short, local paired
samples with fixed populated data and two database connections. They do not
establish production throughput, account performance, or scaling under a
different database budget.

## Results

| DB waiters | HTTP mode | Attempted / complete per s | Successful per s | 503 per s | Denied | Successful p50 / p95 / p99 (ms) | Listener CPU (s) | Peak RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 16 | single | 4,811.8 | 4,811.8 | 0.0 | 0.0% | 1.604 / 2.040 / 2.483 | 0.492 | 17.0 |
| 16 | dual | 4,541.8 | 4,541.8 | 0.0 | 0.0% | 1.719 / 3.029 / 3.835 | 0.616 | 29.1 |
| 0 | single | 20,967.7 | 2,887.1 | 18,080.5 | 86.2% | 0.934 / 1.161 / 1.311 | 0.206 | 17.9 |
| 0 | dual | 22,748.6 | 3,180.3 | 19,599.5 | 86.2% | 0.829 / 1.054 / 1.136 | 0.302 | 29.2 |

| Round | DB waiters | HTTP mode | Submitted / completed | Successful | 503 | Attempted / complete per s | Successful per s | 503 per s | Successful p50 / p95 / p99 (ms) | Listener CPU (s) | Peak RSS (MiB) |
| ---: | ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 16 | single | 4,096 / 4,096 | 4,096 | 0 | 4,763.5 | 4,763.5 | 0.0 | 1.657 / 2.063 / 2.264 | 0.495 | 17.1 |
| 1 | 16 | dual | 4,096 / 4,096 | 4,096 | 0 | 4,801.6 | 4,801.6 | 0.0 | 1.587 / 2.589 / 3.504 | 0.595 | 29.1 |
| 1 | 0 | single | 4,096 / 4,096 | 564 | 3,532 | 20,967.7 | 2,887.1 | 18,080.5 | 0.940 / 1.161 / 1.311 | 0.206 | 18.0 |
| 1 | 0 | dual | 4,096 / 4,096 | 567 | 3,529 | 24,205.1 | 3,350.7 | 20,854.5 | 0.790 / 0.954 / 1.050 | 0.276 | 29.3 |
| 2 | 16 | dual | 4,096 / 4,096 | 4,096 | 0 | 4,541.8 | 4,541.8 | 0.0 | 1.719 / 3.029 / 3.835 | 0.616 | 29.1 |
| 2 | 16 | single | 4,096 / 4,096 | 4,096 | 0 | 4,987.4 | 4,987.4 | 0.0 | 1.552 / 1.988 / 2.483 | 0.467 | 17.0 |
| 2 | 0 | dual | 4,096 / 4,096 | 567 | 3,529 | 22,748.6 | 3,149.0 | 19,599.5 | 0.829 / 1.054 / 1.282 | 0.302 | 29.2 |
| 2 | 0 | single | 4,096 / 4,096 | 565 | 3,531 | 19,767.9 | 2,726.8 | 17,041.1 | 0.934 / 1.491 / 1.719 | 0.215 | 17.9 |
| 3 | 16 | single | 4,096 / 4,096 | 4,096 | 0 | 4,811.8 | 4,811.8 | 0.0 | 1.604 / 2.040 / 2.819 | 0.492 | 17.0 |
| 3 | 16 | dual | 4,096 / 4,096 | 4,096 | 0 | 4,403.8 | 4,403.8 | 0.0 | 1.863 / 3.271 / 4.101 | 0.713 | 29.2 |
| 3 | 0 | single | 4,096 / 4,096 | 557 | 3,539 | 21,482.5 | 2,921.3 | 18,561.1 | 0.924 / 1.115 / 1.249 | 0.201 | 17.9 |
| 3 | 0 | dual | 4,096 / 4,096 | 579 | 3,517 | 22,498.6 | 3,180.3 | 19,318.3 | 0.839 / 1.055 / 1.136 | 0.310 | 29.2 |

## Reproduction and evidence

Use the [matched benchmark instructions](../postgresql.md#matched-http-benchmark).
The report used the default release campaign from source revision
`e76615362189212aeea04be86b4e9c4cccd7150d`. The PG15.20 and PG19.0 installed
correctness smoke runs are separate from these timing results. The PG19.0
smoke forced both PostgreSQL readers to wait and checked exact 503 responses
in both zero-wait listener modes.

| Artifact | SHA-256 |
| --- | --- |
| Release-installed consumer | `01eba9f3ed302b451748a9007ce3d59f3cb3d429bf10b17bf46848d51b8bfe9a` |
| Go load generator | `e3f4ed56562906dafff19021e3de94019c6fecfcd2b934c16746917904bfaafc` |
| PostgreSQL executable | `26785beaa1f6e42ae682794edd86b21b37edc6a61f4a5e1009d37a8e658a3197` |

Raw metadata, all samples, and medians (historical material omitted).
