**HTTP response writer performance improvement — 2026-12-05**

Replacing the extra buffered-writer fiber improved median HTTP throughput by **5–13%** in this comparison. Text and numeric routing are now within approximately **9% and 7%** of Laravel Go's default runtime results on this host; the JSON endpoint remains approximately **26% behind**. These are short local measurements, not production-capacity estimates.

The unchanged baseline is revision `89fb8813b7d6d84aceba553d9e05ae74ba4294a4`, which already includes the earlier JSON allocation optimization in `4890d06`. The candidate changes only the response write: copy the completed header/body into two Cstruct buffers, perform the existing one-shot authorization/commit claim, and use `Eio.Flow.write` to drain partial writes in the request's own fiber. It removes the per-response buffered-writer switch, child fiber and buffer. Parsing, routing, deadlines, scope authorization, public APIs and the production-listener gate retain their existing behavior. No native dependency or cryptographic policy changes were made.

The startup-observation test fixture now wraps `Flow.write` instead of `Buf_write`. It preserves the controlled pause after commitment and before socket output, records disconnection, and still checks that a failed or cancelled committed response cannot be retried. The first full build correctly rejected the obsolete fixture's unused wrappers; the fixture was updated and the checks rerun without relaxing warnings.

**Effect of the writer change.** Three rounds, 32 concurrent clients, 10,000 validated timed requests per server per round. Values are medians; brackets show the full three-sample range. Go P=1 ran alongside both OCaml variants with the order rotated between rounds. All accepted samples are retained.

| Workload | Current baseline requests/s [range] | Direct writer requests/s [range] | Improvement | Baseline / candidate CPU, µs/request |
|---|---:|---:|---:|---:|
| Text | 15,572 [13,565–15,783] | 17,088 [15,938–17,223] | 9.7% | 59 / 53 |
| Numeric ID | 16,052 [15,478–16,308] | 16,848 [15,800–17,112] | 5.0% | 58 / 55 |
| JSON, 16 records | 12,111 [11,577–13,353] | 13,662 [13,256–14,484] | 12.8% | 74 / 69 |

**Paired comparison with default Laravel Go v0.2.0.** A separate three-round run compares the optimized OCaml server with Go's default multicore configuration, using the same workload and client. Do not combine values across the two phases to calculate an optimization speedup.

| Workload | Optimized OCaml requests/s [range] | Default Go requests/s [range] | OCaml / Go p95, ms | OCaml / Go peak RSS, MiB |
|---|---:|---:|---:|---:|
| Text | 17,112 [16,299–17,340] | 18,727 [16,958–18,786] | 2.106 / 2.194 | 15.3 / 30.9 |
| Numeric ID | 16,639 [16,593–16,672] | 17,807 [16,903–17,889] | 2.146 / 2.150 | 15.2 / 31.2 |
| JSON, 16 records | 13,032 [11,856–14,015] | 17,626 [17,511–19,291] | 2.894 / 2.206 | 15.5 / 31.5 |

**Go runtime parallelism control.** From the first phase, with `GOMAXPROCS=1` on the Go server and one Eio I/O domain on OCaml. This is runtime parallelism control, not OS affinity or a hard CPU quota.

| Workload | Optimized OCaml requests/s | Go P=1 requests/s | OCaml / Go CPU, µs/request |
|---|---:|---:|---:|
| Text | 17,088 | 17,792 | 53 / 51 |
| Numeric ID | 16,848 | 18,826 | 55 / 51 |
| JSON, 16 records | 13,662 | 16,780 | 69 / 58 |

**Allocation evidence.** A separate instrumented fixture measures the change in the process's `Gc.allocated_bytes` between the listening callback and its `at_exit` hook. It performs 1,001 validated requests per variant/workload with one client. It includes allocations during request processing and excludes startup before listening. It counts managed allocation, not native Cstruct buffers or peak resident memory. Its timings are deliberately not used because other project tests were still running.

| Workload | Baseline managed bytes/request | Candidate managed bytes/request | Reduction |
|---|---:|---:|---:|
| Text | 29,388 | 23,461 | 20.2% |
| JSON, 16 records | 46,221 | 40,232 | 13.0% |

**Validation.** All 450,000 timed responses across both comparisons matched the expected HTTP status and body, with zero errors. The isolated candidate also passed the 19 response-ownership tests and 12 real HTTP tests before timing. The final shared-source change, including the updated observation fixture, passed the following checks through the existing local opam switch. Each uses `-j 2`; PostgreSQL fixtures create and own disposable clusters, and browser fixtures use fresh disposable profiles.

| Check | Exit code |
|---|---:|
| `dune build @test/discovery -j 2` | 0 |
| `dune build @test/account_wire -j 2` | 0 |
| `dune build @all -j 2` | 0 |
| `dune runtest --force -j 2` | 0 |
| `dune build --profile release @all -j 2` | 0 |
| `dune runtest --profile release --force -j 2` | 0 |
| `dune build --profile release @test/account_browser --force -j 2` | 0 |

Account wire verification includes real client reset after commitment, no response retry, delayed committed session rotation, and revocation before private projection. The explicit native `@test/account_browser` gate also passed. The existing Caqti unstable-API alert remains unrelated to this change.

**Method and limits.** The host is the same Apple M1 Pro, 10 logical CPUs, 16 GiB RAM, macOS 27.2 desktop. OCaml 5.5.2/Dune 3.25.0 used release compilation through the pinned switch; Laravel Go v0.2.0 uses the retained Go 1.27.4 binary from the earlier comparison. Other project builds were paused during timing. Background desktop applications, memory compression, scheduling and kernel socket state still contribute noise. Each block starts a new server, validates its response, warms it with 1,000 requests and measures 10,000 requests. Case and implementation order rotate across rounds.

Both servers use loopback HTTP/1.1, one request per connection, the same response sizes (128-byte text, 14-byte numeric response, 1,327-byte JSON), and 66 explicitly declared fixture routes. Go keep-alive remains disabled to match OCaml. The native client uses `GOMAXPROCS=4`, explicitly bound reusable source ports, and the established socket-count cooldown outside measurements. Both frameworks retain their own validation and middleware work; OCaml's typed bounded JSON:API renderer and Go's struct encoder are not identical security contracts.

CPU values come from process `ps` snapshots and are approximate; RSS is process-lifetime peak from macOS `wait4`, including warmup and excluding the client. Percentiles are medians of batch percentiles. There is no database, authentication, TLS or sustained-load workload in the performance tests. Nothing here establishes production readiness, full Laravel parity, PQ protocol enforcement or a language-wide ranking. JSON throughput still has a material gap, and more extensive multicore/connection-lifecycle work would need its own design and verification.

Raw timing results (historical material omitted), default-Go results (historical material omitted), summary (historical material omitted), verification (historical material omitted) and reproduction details (historical material omitted) are preserved. The measured binaries remain in `.audit/http-performance-20261205`; the temporary isolated build cache is removed after verification. The framework's active switch and shared build cache are retained.
