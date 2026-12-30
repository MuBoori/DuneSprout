# HTTP request framing and response header performance

Four alternating release-build comparisons measured the loopback HTTP/1.1 server with one request per TCP connection. Both variants ran the same 66-route fixture with the direct response writer, scalar JSON encoder, secure trace IDs, limits and request scopes. The candidate parses framing once and builds response headers in one concatenation. Common 200 responses reuse the constant status, security and cache headers.

| Route | Baseline req/s | Combined req/s | Change | Baseline / combined p95, ms | Baseline / combined managed bytes per request |
|---|---:|---:|---:|---:|---:|
| Text | 17,032 | 17,556 | +3.1% | 2.099 / 2.072 | 21,689 / 18,620 |
| Numeric parameter | 16,546 | 16,533 | -0.1% | 2.154 / 2.110 | 22,216 / 19,156 |
| JSON, 16 records | 15,967 | 15,831 | -0.9% | 2.232 / 2.209 | 35,611 / 32,550 |

Each table entry is the median of four samples. The client checked status and body on all 240,000 timed responses. The preflight also compared response headers between variants. Each block used a new server, 32 concurrent clients, 1,000 warmups, 10,000 measured requests and an untimed socket cooldown. Allocation covers the whole block including the two preflight requests and warmups. The server ran on one Eio domain on an Apple M1 Pro with OCaml 5.5.2. Project builds and other project benchmarks paused for this run. The workstation scheduler and other OS activity still contribute variation. These routes exercise local HTTP without a database, accounts or TLS.

The in-process text benchmark sends each request through dispatch, scope authorization and response commitment and compares the returned header and body. Across three release runs of 500,000 requests, median process CPU fell from 1.073 to 0.894 seconds. Managed allocation fell from 7,392 to 5,480 bytes per request. This experiment isolates the response change. Run it with the pinned switch using `dune exec --profile release test/http_dispatch_benchmark/main.exe -- 500000`.

The request-framing differential fixture compared 74,950 inputs with the prior parser. A separate byte comparison exercised 8,640 response-header combinations across statuses, security policies, content types, lengths and optional headers. The isolated response change passed the real account wire, JSON:API, HTTP output, HTTP routing, public test-client and browser output checks. The socket comparison exercised both optimizations. The initial response-only socket screening ran alongside other builds and produced mixed rates. Its samples are retained separately from the quiet comparison.

The raw measurements (historical material omitted) include per-block throughput, latency, CPU, allocation, binary hashes and source hashes. The socket comparison used the desktop benchmark workspace’s Go load generator. Its binary hash identifies that local tool. The reference source was `364f946` with the same direct-writer and scalar-encoder changes overlaid on both builds. Only request framing and response-header assembly differ between the measured variants.
