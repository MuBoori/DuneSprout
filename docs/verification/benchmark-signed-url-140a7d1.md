# Local signed-route admission benchmark

A release build of `140a7d1` served a plain GET, a valid ML-DSA-65 signed static GET, and the same signed request with one signature character changed. The three responses were checked for exact status and body, including HTTP 403 for the invalid signature. All 2,160 measured requests and 216 warm-ups passed.

| Concurrent clients | Request | Requests/s, median (range) | p50 (ms) | p95 (ms) |
| ---: | --- | ---: | ---: | ---: |
| 1 | Plain GET | 550 (271–894) | 1.42 | 4.46 |
| 1 | Valid signed GET | 287 (158–357) | 2.81 | 7.45 |
| 1 | Invalid signature | 242 (198–281) | 3.26 | 12.30 |
| 4 | Plain GET | 1,193 (613–1,254) | 2.11 | 12.24 |
| 4 | Valid signed GET | 548 (350–1,113) | 4.39 | 23.55 |
| 4 | Invalid signature | 436 (356–618) | 4.29 | 42.84 |

Each of three rounds started a fresh listener on macOS 27.2 with the release OCaml fixture. The order of the three request types rotated each round. Each block sent 12 warm-ups and 120 timed requests. The table reports the median of each block statistic across rounds. Other compiler and database-test processes shared the host and throughput varied across rounds.

Each request opened a new loopback HTTP connection, read the entire response, and exercised the normal listener and local structured event sink. The signed paths include the larger request target, parsing, key selection and signature verification. The fixture used a fixed verification clock and pre-issued links. These timings exclude key generation, link issuance, public HTTPS and database access. No bearer URL is written to the benchmark output.

From the framework checkout, build the release listener and run the client:

```sh
opam exec --root .opam-root --switch . -- dune build --profile release test/signed_url/fixture.exe
python3 -B test/signed_url/benchmark.py _build/default/test/signed_url/fixture.exe
```
