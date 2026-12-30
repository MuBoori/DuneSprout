# Native JSON:API collection renderer benchmark

The harness renders the same sixteen synthetic rows as the
`/api/json` routing benchmark, using the same resource declared once with
`name`, `active` and `value` attributes and a 16,384-byte document limit.
Each sample calls the normal `Json_api.collection` encoder and reads the length
of every produced body. Both revisions returned 1,327 bytes with document
digest `e7b73a4e6beb995ab944e5dfdb62c167`. The focused regression checks literal
body bytes separately, including Unicode, escaping, optional links and mixed
attribute and relationship order.

The comparison used native release executables with the pinned OCaml 5.5.2
switch on arm64 macOS 27.2. There were four sequential blocks, alternating
baseline-first and candidate-first order. Each block also ran an exploratory
direct-emission version between the two reported revisions. Each run started a fresh process
per revision, warmed it with 5,000 collection renders, then took three
samples of 50,000 renders each. A full major GC preceded each sample outside
its timing and allocation window. Monotonic wall time and process CPU time
cover the render loop and its calls. Managed allocation is the delta from
`Gc.allocated_bytes`, divided by calls. It includes the output string and
temporary allocations. It is independent of peak memory.

| Release renderer | Allocated bytes/call | Allocated words/call | Median CPU (µs/call) | Median wall (µs/call) |
| --- | ---: | ---: | ---: | ---: |
| Baseline `ed1f8b0` | 34,216 | 4,277 | 9.82 | 10.56 |
| Preplanned attribute emission and validated literal keys | 16,976 | 2,122 | 8.87 | 9.68 |

Across twelve samples per revision, baseline CPU ranged from 9.68 to
10.21 µs/call and candidate CPU from 8.71 to 9.25 µs/call. Managed allocation
fell 50.4% and median CPU fell 9.7%. Other activity on the host can change
timings. This is a sequential encoder measurement. The listener, HTTP
framing, request admission, database and network are outside the measured
workload.

## Reproduce

Use separate baseline and candidate checkouts. Copy
`test/json_api_render` from the candidate to the baseline checkout as a
fixture, then build the same harness in each checkout through the pinned
switch. Run the executables sequentially, alternating their order across
blocks.

```sh
opam exec --root .opam-root --switch . -- dune build \
  --root /path/to/checkout --profile release test/json_api_render/benchmark_collection.exe
/path/to/checkout/_build/default/test/json_api_render/benchmark_collection.exe 50000 3
```
