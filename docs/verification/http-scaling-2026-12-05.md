# HTTP allocation and multicore experiment — 2026-12-05

This experiment starts from combined HTTP revision `0974d52`: bounded opt-in
keep-alive, direct response writing, framing/header improvements and the
qualified scalar/NEON JSON encoder. Candidate `78fc155` changes only the private
request-head parser in product code. The multicore listener measured here was an uninstalled test fixture.
The later two-domain bootstrap has separate installed PostgreSQL correctness
coverage. Its throughput still needs a matched measurement.
[Two-domain PostgreSQL qualification](../postgresql.md#a-database-budget-for-two-worker-domains).

## Retained parser change

Request-line parsing checks string ranges instead of constructing a split list
and a version substring. Common header names reuse immutable normalized strings;
other names are normalized directly. The framed parser avoids an unnecessary
method conversion round trip. All accesses remain checked, all fields are
validated, and occurrence order, duplicates, target spelling and error results
are preserved. There is no raw borrowed-buffer API or new native dependency.

The frozen reference matches the baseline source hash. Both parser APIs agree
across 129,736 generated cases, including arbitrary bytes and malformed inputs;
the existing framing differential checks another 74,950 cases. Real wire tests
cover fragmented input, body boundaries, pipelining, invalid authority, request
deadlines, shutdown and the 16-response reuse cap.

The first implementation allocated 944 versus 936 bytes per normalized head and
was rejected. Capturing recursive comparison closures offset the removed
intermediates. Lifting those helpers reduced this check to 688 bytes. The raw
parser benchmark omits the result-normalization allocation:

| Input | Baseline bytes/head | Candidate bytes/head | Reduction |
|---|---:|---:|---:|
| Small GET | 880 | 632 | 28.2% |
| More headers | 1,768 | 1,488 | 15.8% |
| Form POST | 1,304 | 976 | 25.2% |
| Duplicate content length rejection | 1,160 | 816 | 29.7% |

## Measurement boundaries

The same production transport source is compiled into both frozen baseline and
candidate fixtures. A narrow test wrapper injects Eio's `additional_domains` and
counts connections outside per-request work. Routes, records and resource
declarations are immutable. Scope/output state and buffers are created inside
their owning requests. The pinned Eio POSIX entropy source has unit state and
fills the supplied buffer through `getrandom`; there is no shared RNG buffer.
The fixture counts domains accepting connections, checks one shared connection limit,
bounded reuse and cancellation/joining during shutdown.

This establishes the behavior of these immutable public handlers. It does not
establish domain safety for arbitrary application closures, database pools,
account services or logging sinks. Multicore serving is not a general framework
setting yet. Production HTTP refusal and the PQ/database transport boundaries
are unchanged.

Full socket allocation is measured on one domain from the listening callback
through shutdown, divided by preflight + 1,000 warmup + measured requests.
Startup before listening is excluded; shutdown overhead is included. Multicore
allocation is reported as null because `Gc.allocated_bytes` is domain-local.
Managed bytes exclude native allocation; peak process RSS is a separate metric
and is not an estimate of native bytes allocated per request.

The dispatch fixture measures a different boundary: a prebuilt ingress and
fixed response, with no socket, parsing or entropy work. Its allocation must not
be added to or subtracted from the socket measurements to infer an exact stage
profile. These counters are not a sampled CPU profile.

## Timing protocol

Final timing follows completed builds and a coordinated quiet window. The
response-checking Go client uses four runtime threads and 32 clients, with a
64-client scaling control. Each sample has 1,000 warmups and 10,000 checked
requests; three rounds alternate variant and text/JSON order. Every response
must have status 200 and exact expected bytes. Separate client tests reject
wrong bodies/status and verify actual connection reuse. Cooldowns are outside
the measured interval. Server binaries are hashed before and after sampling.

Laravel Go `v0.2.0` is built with Go `1.27.4`; its `GOMAXPROCS` is set to 1, 2 or 4
to match the OCaml domain count. Both use plain HTTP/1.1, at most 16 responses per
connection and a two-second idle timeout. Client requests and response bodies
match. These are loopback text and sixteen-record JSON handlers without a
database, authentication or TLS, not production capacity or language-wide
performance claims. Client and server share the machine.
Both applications register the same 66 routes; text bodies are created per
request and JSON records are immutable. OCaml request trace generation remains
enabled. Each framework retains its own normal dispatch/middleware work, so
matching response bytes does not imply identical internal work.

Server CPU during the measured interval comes from `ps` and has coarse
hundredth-second resolution; lifetime CPU and peak RSS come from `wait4` and
include startup/warmup/shutdown. Tail latency is per-request client latency.
Three short rounds expose spread, not a statistical confidence interval.

## Results and qualification

Machine: Apple M1 Pro, 10 physical/logical cores, 16 GiB RAM; OCaml 5.5.2,
Eio 1.6, release profile. The coordinated project pause lasted 164 seconds.
Desktop/background services remained active (snapshots retained), so this is
not an idle-host or dedicated-server capacity result. All 72 HTTP samples
completed 10,000 exact successful responses each: **720,000 measured requests,
zero errors**, plus separately checked warmups and preflights.

Parser CPU medians improved by 10.9% for small GET, 8.4% for more headers, 9.8%
for POST and 6.0% for rejection. Small GET was 459.6→409.4 ns/head. Allocation
reductions in the earlier table reproduced exactly. The release dispatch-only
fixture allocated 5,520 bytes/request and used a median 1.73 microseconds of
CPU; its different scope is described above.

### Matched 32-client throughput

Thousands of requests/second, median **[minimum–maximum]** across all three
rounds. Reuse is capped at 16 responses on both frameworks.

| Variant | Server domains / GOMAXPROCS | Connection mode | Text | JSON |
|---|---:|---|---:|---:|
| OCaml baseline | 1 | Close each request | 13.9 [13.3–16.1] | 13.1 [6.5–14.3] |
| OCaml candidate | 1 | Close each request | 14.7 [14.4–15.8] | 13.3 [11.5–14.4] |
| OCaml baseline | 1 | Reuse | 25.3 [22.1–26.9] | 22.2 [19.6–22.6] |
| OCaml candidate | 1 | Reuse | 24.6 [22.5–26.9] | 22.5 [20.8–22.6] |
| OCaml candidate | 2 | Reuse | 34.1 [33.7–41.1] | 33.9 [31.7–35.1] |
| OCaml candidate | 4 | Reuse | 38.4 [29.8–46.4] | 42.6 [39.9–45.0] |
| Laravel Go | 1 | Reuse | 28.7 [25.4–34.3] | 23.9 [23.0–26.1] |
| Laravel Go | 2 | Reuse | 36.2 [31.4–50.3] | 44.1 [38.9–45.0] |
| Laravel Go | 4 | Reuse | 43.3 [39.8–47.4] | 44.5 [41.7–46.7] |

The single-domain candidate's reuse medians change by −2.85% for text and +1.18%
for JSON, with overlapping ranges. Default close-mode medians change by +6.05%
and +1.80%, but the paired rounds have mixed signs; this does **not** establish
a default-path throughput speedup. Text/reuse p99 median is 1.922→2.553 ms;
paired changes are −10.4%, +49.0%, +1.5%, again with overlapping ranges. Retain
the parser for its repeatable allocation/isolated CPU savings, not a demonstrated
socket throughput or latency improvement. No repeatable >5% socket regression
was established.

At four execution domains, OCaml's JSON median is about 4.2% below Go and text
about 11.3% below Go in this matched run. Their ranges overlap. This is evidence
of comparable throughput for these fixtures, not general framework parity.
Go remains more CPU-efficient here: four-domain JSON server CPU is approximately
88 versus 65 microseconds/request, and peak RSS is 47.5 versus 29.2 MiB.

### Higher-concurrency scaling control

The same OCaml candidate with 64 clients and bounded reuse:

| Domains | Text kreq/s [range] | JSON kreq/s [range] | Text / JSON median p99 (ms) |
|---|---:|---:|---:|
| 1 | 23.0 [22.7–25.1] | 21.1 [20.9–22.0] | 7.795 / 4.249 |
| 2 | 39.8 [37.6–40.4] | 34.9 [26.8–36.4] | 2.786 / 3.946 |
| 4 | 50.5 [48.1–50.8] | 45.3 [42.4–47.6] | 2.464 / 2.823 |

Four domains give **2.19× text and 2.15× JSON throughput** versus one domain.
The higher-concurrency control supports useful multicore scaling; it is not
linear scaling. It costs more total CPU and memory: text CPU is approximately
59→87 microseconds/request and peak RSS 20.4→44.6 MiB; JSON CPU is 65→91
microseconds/request and peak RSS 19.4→50.8 MiB. No 64-client Go comparison was
run, so these rows must not be compared directly with Go's 32-client rows.

### Whole-request managed allocation

Median bytes per accounted request in the 32-client run:

| Case | Baseline | Candidate | Reduction |
|---|---:|---:|---:|
| Text, close | 18,924 | 18,628 | 1.56% |
| Text, reuse | 21,369 | 21,119 | 1.17% |
| Json, close | 32,912 | 32,606 | 0.93% |
| Json, reuse | 35,352 | 35,115 | 0.67% |

The parser saves a few hundred bytes inside roughly 19–35 KB/request. Its
16–30% local allocation reduction therefore translates to only about 0.7–1.6%
of full-request managed allocation. Reuse adds scheduling/deadline work but
avoids most TCP connection setup. Further allocation work should target the
remaining transport/request lifecycle costs; exact attribution needs an
allocation or CPU profile rather than subtracting these differently scoped
fixtures.

All raw rounds, summary ranges, hashes and qualification results are retained
in the evidence directory (historical material omitted). The allocation
screen files are explicitly exploratory; final CPU claims use `parser-final`
and `dispatch-final`, and socket claims use `http-final` / `http-scaling64`.


All required qualification commands passed through the existing switch:

| Gate | Result |
|---|---|
| Compiled `inspect --json` and `@test/discovery` | Passed |
| Development `build @all` and `runtest --force` | Passed |
| Release `build @all` and `runtest --force` | Passed |
| Explicit release `@test/account_browser --force` | Passed, fresh disposable Chrome profiles |
| Parser, framing, keep-alive/account and multicore socket checks | Passed |
| Native/bytecode JSON, sanitizer, policy and installed-package checks | Passed within the full suites |

Qualification used owned PostgreSQL 15.20 clusters, never an application
database URL. Warning 8/74 remained errors. The existing Caqti unstable API alert
was unchanged. The independent review found no product parser defect; it found
and closed two harness bugs with observed failing then passing tests: redirect
following could hide a non-200 response, and fixture timeout cleanup could hang.
It also prompted paired default-mode samples and combined wire-error precedence
coverage, which passes on both baseline and candidate.
The final independent review found no remaining critical, important or minor
issues; its scope and unclaimed boundaries are retained in
the review record (historical material omitted).

The development suite began before the harness-only fixes; those fixes passed
their focused regressions and the complete subsequent release suite. Product
code was identical throughout both full suites. Command results and log hashes
are retained in qualification evidence (historical material omitted).

## Reproduction

Use the existing pinned switch and the same native prefixes as the project
runbook. At fixture commit `7e022df`, build `test/http_scaling/server.exe` for the frozen
baseline; product parser behavior there is `0974d52`. At candidate commit
`1435b2a`, build `test/http_scaling/server.exe`, `parser_bench.exe` and
`test/http_dispatch_benchmark/main.exe` with `--profile release`. Freeze the
server once at each revision. Use the corrected client at `1435b2a` for both
variants. Build the client and Go
app from `test/http_scaling/{loadgen,go-app}` with the pinned Go toolchain.

`test/http_scaling/check.py` qualifies the OCaml fixture;
`check_loadgen.py` qualifies the client. `measure.py` expects frozen binaries in
`.audit/http-scaling-20261205/{baseline-server,candidate-server,loadgen-bin,laravel-go-server}`.
Its `final` and `scaling64` modes, and `measure_parser.py`, require an explicitly
coordinated quiet window. The flag records that coordination; it cannot create
one. Commands and source/binary hashes accompany the retained evidence.

### Follow-up measurement of request-head reading

At baseline `32c27cb` the listener accumulated raw lines in reverse order
and copied the list spine to restore wire order. The revised reader constructs
the list in wire order using OCaml tail recursion modulo cons. The checked
line reader, header-count limit, byte budget and framing parser are shared
with the baseline.

A release microbenchmark passed complete GET heads through each version of
`read_headers` using a fresh `Eio.Buf_read.of_string` per iteration.
Each head included `Host: 127.0.0.1` followed by the indicated number of
`Accept: */*` fields. After 1,000 warmups and a major collection,
`Gc.allocated_bytes` over 10,000 iterations gave the following results.

| Additional fields | Baseline bytes/head | Revised bytes/head |
|---:|---:|---:|
| 0 | 1,168 | 1,152 |
| 2 | 1,744 | 1,680 |
| 10 | 4,048 | 3,792 |
| 98 | 29,392 | 27,024 |

The two readers agreed on the parsed result or rejection, HEAD response
handling and bytes consumed in 22,148 comparisons covering truncated heads,
line endings, malformed headers, exact byte budgets and the field-count
boundary. The existing 74,950 framing comparisons, live keep-alive and
multidomain correctness gates also passed. Socket throughput measurements
earlier in this report predate this change.
