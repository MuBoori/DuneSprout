# JSON size hint: end-to-end HTTP comparison

The optional hint reduced whole-request allocation in both fixtures. For the 9.4 KB document at four serving domains, median throughput increased from 34,368 to 35,772 requests/s (+4.1%), listener CPU fell 116.0→112.5µs/request (−3.0%), and managed allocation fell 72280→65032 bytes/request (−10.0%). All five paired throughput differences were positive (+2.5% to +8.3%). The 1.3 KB document had no reliable throughput benefit. These local results support targeted use for known larger collections, not a larger default or a general framework speedup.

## Method

Both variants use source 104a829 and the same real HTTP bootstrap and typed handlers. The baseline calls `Json_api.collection`; the candidate calls `collection_with_size_hint` with 2048 bytes for the 1327-byte document and 8192 bytes for the 9416-byte document. Both contain 16 resources; the larger fixture uses 512 ASCII bytes in each name. The fixture builds each registry on its serving domain. The only default/hinted source difference is the rendering call. No estimator, pre-rendered body or cache is used.

Frozen release binaries ran five paired rounds at 1 and 4 serving domains with 32 clients, 1000 checked warmups and 20000 measured requests/sample. Pair order alternates; case/domain order reverses on odd rounds. Keep-alive permits 16 responses/connection; one process cap allows 128 connections. Every response status and full body is checked by the frozen Go client; preflight also checks the expected JSON structure and content type. All 40 samples completed: 800000 measured requests, zero errors. Process cleanup, worker counts, connection accounting and pre/post binary hashes passed.

The other project chat explicitly confirmed quiet and held new heavy jobs. Actual UTC interval: 2026-12-06T07:39:46.301526+00:00 to 2026-12-06T07:40:29.550645+00:00. Asia/Riyadh is UTC+03:00. The hold was released immediately after completion. All four fixtures passed pre-timing response/cleanup smoke checks.

## Results

Medians of five samples. The allocation denominator includes preflight, warmup and measured requests; its numerator sums serving-domain allocation from registry construction through drain. Listener CPU is measured only across the main load interval using Darwin process counters. RSS is the listener lifetime high-water mark.

| Document | Domains | RPS default → hint | CPU µs/request | Managed B/request | p95 ms | RSS MiB |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| typical | 1 | 22,388 → 21,869 | 62.0 → 62.5 | 35,530 → 34,472 | 1.731 → 1.795 | 24.5 → 25.1 |
| typical | 4 | 45,174 → 44,581 | 90.5 → 91.0 | 35,637 → 34,566 | 1.124 → 1.116 | 52.1 → 52.5 |
| large | 1 | 14,020 → 14,384 | 93.5 → 90.0 | 72,429 → 65,147 | 2.747 → 2.673 | 26.1 → 26.9 |
| large | 4 | 34,368 → 35,772 | 116.0 → 112.5 | 72,280 → 65,032 | 1.517 → 1.447 | 72.4 → 72.8 |

The larger one-domain case had +2.6% throughput by ratio of medians, but two of five paired differences were slightly negative. The typical case has overlapping ranges and mixed paired signs at four domains; its ratio of medians is −1.3%, while the median paired change is +1.3%. Neither establishes a gain. At one domain the typical hinted case was slower in four of five pairs. RSS did not improve. The raw summary preserves all paired differences and ranges; five local runs are not a general scaling curve or a statistical confidence guarantee.

## Scope and retained change

Only the already-qualified optional API is being merged. Application routes keep the 1 KB default unless they explicitly opt in. The four benchmark variants remain uninstalled fixtures; no default serving route is changed. Full dev/release suites and independent installed native/bytecode checks already qualified this exact API implementation; this phase adds performance evidence only.

Raw samples (historical material omitted) · Summary and paired differences (historical material omitted) · Frozen source/binary identities (historical material omitted) · Timing driver (historical material omitted) · Build driver (historical material omitted)

Reproduce in an isolated archive of the recorded source commit using the pinned switch. Adapt the absolute root/wrapper paths in the retained drivers, build all four release variants, and copy the existing verified loadgen binary. Run preflight then the timing driver with fresh evidence paths during a quiet window. The driver uses the retained measurement module for socket admission, exact-response loading, CPU/RSS/GC accounting and child cleanup. CPU counter resolution and local client/host scheduling limit small differences.
