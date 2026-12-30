# Bounded JSON:API encoding benchmark

Compared release revisions `5f3c3aa` and `dcc2cd5` on one Apple M1 Pro with 10 logical CPUs, 16 GiB RAM, macOS 27.2 and OCaml 5.5.2. Each executable ran the same `GET /bounded` handler on the normal HTTP listener bound to an ephemeral loopback port. The candidate adds encoder-equivalence checks at fixture startup. PostgreSQL and authentication are outside this fixture.

The handler renders synthetic scalar and relationship projections and checks output-byte limits, invalid or over-limit collections, and nested inclusion at 4,096 and 4,097 visits. Its success response is HTTP 200 with exactly seven bytes, `bounded`. The client opens a connection for each request, reads the full response, and checks status, length and body. The workload exercises repeated mostly plain ASCII names and values in several encodes per request.

Run three rounds at one and four concurrent clients. Each revision/concurrency pair starts a fresh process per round, sends four warm-up requests, then measures twenty. The second round reverses revision order at both concurrency settings. Throughput and request latency cover measured requests only. Latency includes connection setup and time waiting for the listener. The listener's CPU measurement uses `wait4` user plus system CPU over the whole process lifetime, including startup, warmup and exit. CPU per request divides that value by all twenty-four requests. Peak RSS is the maximum resident memory of the listener process. Client CPU and memory are outside the measurements.

## Results

All 240 measured responses and 48 warm-up responses passed. The table reports medians across three blocks, throughput ranges in parentheses, and the highest peak RSS observed across the three blocks.

| Clients | Release revision | Requests/s | p50 (ms) | p95 (ms) | Listener CPU per block (s) | CPU per request (ms) | Peak RSS (MiB) |
| ---: | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | `5f3c3aa` | 1.29 (1.04–1.38) | 762.49 | 1,141.14 | 15.767 | 656.97 | 15.31 |
| 1 | `dcc2cd5` | 240.44 (201.39–249.70) | 4.10 | 4.32 | 0.103 | 4.31 | 16.39 |
| 4 | `5f3c3aa` | 0.78 (0.66–1.46) | 4,326.87 | 8,289.64 | 18.271 | 761.30 | 14.83 |
| 4 | `dcc2cd5` | 171.38 (66.08–255.08) | 22.21 | 27.03 | 0.121 | 5.06 | 16.39 |

The candidate reduced listener CPU per request by roughly 150× under both client counts. Peak RSS was higher in these runs. The host's shared workload varied during the pairs, particularly at four clients. Each p95 is the 19th ordered latency in a short, 20-request block. The workload stresses several mostly ASCII renders per response, so these gains describe the fixture and cannot establish throughput for ordinary endpoints or strings that need JSON escaping.

## Reproduce

From the repository root, build the release test fixture in each isolated checkout and copy the executable to a separate path before switching revisions.

```sh
opam exec --root .opam-root --switch . -- dune build \
  --root /path/to/checkout --profile release test/json_api_server.exe
```

```sh
python3 test/benchmark_json_api_bounded.py \
  --baseline 5f3c3aa /path/to/baseline/json_api_server.exe \
  --candidate dcc2cd5 /path/to/candidate/json_api_server.exe
```

The harness emits one JSON line per block with both warm-up and measured error counts. A failed response exits the complete comparison with a nonzero status. The candidate also passed the release JSON:API wire regression.
