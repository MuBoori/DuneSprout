# Private OCaml JSON encoder qualification — 2026-12-05

Implemented the approved encoder phase behind the unchanged `Json_api` interface. The main sixteen-record workload uses **52.6% less CPU** and **16.6% fewer managed allocation bytes**. The matched HTTP JSON route improves **15.3%**. These are local measurements, not a production capacity guarantee.

This report records the completed scalar phase. The subsequently approved [ARM64 NEON continuation](benchmark-json-neon-2026-12-05.md) is now implemented and qualified; its separate measurements use this scalar implementation as the baseline.

## Implementation

`lib/core/json_api.ml` now prepares validated field fragments and attribute/relationship partitions when resources and sparse fieldsets are declared. A private, request-local writer checks remaining capacity before appending, copies contiguous string runs, and emits legacy-compatible escapes directly. It replaces the Jsonm encoder fallback; the `Structured_json` decoder still uses its existing implementation. No package, compiler, public API or native-binding change was made.

Primary and queued included IDs reuse validation already performed before rendering. Fresh linkage IDs, duplicate identities, declaration brands, UTF-8, string/ID/collection/include bounds and callback order retain their checks. Output becomes an immutable document only on success. The buffer may grow geometrically but written length never exceeds the admitted bound.

Exact integer formatting uses a request-local digit scratch buffer for values representable by OCaml `int`, with `Int64.to_string` for wider values. Negative arithmetic avoids negating `min_int`. Boundary tests cover both signed 64-bit extrema and the native-int transition. A generic Int64-division prototype allocated substantially more; the native-int experiment reduced the complete main workload by a further ~16% before removing its per-call closure.

## Paired encoder measurements

Baseline: source at `1ffffb194f84c883247e35c99fc70c51a175c3e7`; candidate differs only in the encoder. Both use the same benchmark source, guards, release profile and existing OCaml 5.5.2 switch on this ARM64 Mac. Five rounds alternate baseline/candidate order. Each case uses 20,000 measured documents and 5,000 warmups, except near-limit uses 1,000 of each. A coordinated project-build pause covers the measurements; ordinary OS activity remains. No CPU affinity or frequency locking was applied.

Values are process CPU per document; intervals are the minimum and maximum across all five samples. All output lengths and digests agree.

| Workload | Baseline µs (range) | Candidate µs (range) | CPU reduction | Allocation bytes, before → after |
| --- | ---: | ---: | ---: | ---: |
| ascii | 8.064 (7.785–8.229) | 3.821 (3.712–3.862) | 52.6% | 16,976 → 14,152 |
| unicode | 39.230 (38.034–39.544) | 4.781 (4.667–4.907) | 87.8% | 1,074,960 → 14,600 |
| escapes | 110.763 (110.192–113.384) | 45.599 (45.083–46.754) | 58.8% | 1,845,352 → 54,880 |
| sparse | 5.234 (5.160–5.415) | 2.561 (2.532–2.815) | 51.1% | 13,808 → 11,384 |
| relations | 21.810 (20.915–23.143) | 14.001 (13.232–14.669) | 35.8% | 70,544 → 64,952 |
| near_limit | 716.623 (701.888–737.060) | 668.477 (663.145–673.440) | 6.7% | 809,056 → 799,192 |

ASCII is sixteen records / 1,327 output bytes with three attributes. Unicode uses Arabic, Greek, emoji, accented Latin and Japanese. Escapes uses all ASCII controls in 128-byte values. Sparse selects one attribute; relations has one to-one and one three-ID to-many relationship per record. Near-limit uses sixty 4,096-byte strings. Unicode/escape gains are larger because the old path constructed a Jsonm encoder per nonliteral string. All cases improved in this run; near-limit ASCII is still dominated by scanning large strings.

## HTTP comparison

Three rotated rounds, 32 clients, 1,000 warmups and 10,000 measured requests per case/variant. All variants declare 66 routes. Every request opens a new HTTP/1.1 TCP connection; Go keepalive is disabled to match the OCaml adapter. The fixture uses no database, authentication or TLS. Both OCaml binaries include the previously qualified HTTP writer optimization; their sole source difference is the JSON encoder. Laravel Go is the retained v0.2.0 / Go 1.27.4 binary from the earlier comparison, using its default multicore scheduler. OCaml uses one Eio I/O domain, so this is not a same-core CPU-efficiency comparison.

| Route | Old encoder req/s | New encoder req/s | Laravel Go req/s | OCaml improvement |
| --- | ---: | ---: | ---: | ---: |
| text_66_routes | 16,703 (16,699–16,831) | 16,839 (16,808–17,006) | 18,076 (17,165–18,727) | 0.8% |
| json_66_routes | 13,143 (12,729–13,456) | 15,153 (15,126–15,423) | 17,679 (16,029–18,484) | 15.3% |

Ranges cover all rounds. JSON response bodies are 1,327 bytes; text bodies are 128 bytes. All **180,000 measured responses** passed status/body checks with **zero errors** (plus 18,000 warmups). Explicit reusable client source-port ranges and TCP socket-count cooldowns prevent ephemeral-port exhaustion from contaminating measured intervals. JSON RSS medians were approximately 15.6 MiB baseline, 15.7 MiB candidate and 31.6 MiB Go. Go throughput varied more across rounds; the results do not establish general framework parity.

## Correctness and review

The frozen baseline and candidate agree exactly on output bytes, error constructors and callback traces across **134,586** cases. Every byte limit around small generated documents is exercised; large cases use selected bounds. The corpus covers fieldset branding, nested inclusion, omitted and loaded relations, duplicate IDs, invalid strings and boundaries. All 282 successful corpus outputs also parse with Python’s independent JSON decoder. Literal assertions cover all ASCII controls, quote/backslash/slash/DEL, UTF-8 boundaries and U+2028/U+2029, malformed UTF-8 and exact integer extrema. Existing framework tests additionally exercise includes and wire behavior.

One independent read-only review found no encoder correctness defects. Its benchmark finding was reproduced: `-noassert` previously skipped warmup and timing loops (0.018 allocated bytes/call). The harness now executes unconditionally and checks byte counts outside the timed interval; the same build measured 14,152 bytes/call. The final paired matrix was rerun after that fix. Prior mixed-build exploration and pre-review timings are excluded from the table.

Qualification complete: compiled inspection, discovery, real JSON:API wire checks, default `@all` and forced `runtest`, release `@all` and forced `runtest` all passed through the pinned switch. Full test runs took 369 seconds (default) and 418 seconds (release); all PostgreSQL checks used disposable fixtures. See `verification.json` (historical material omitted).

## OxCaml port assessment

The user-linked [simdjson-oxcaml](https://github.com/artempyanykh/simdjson-oxcaml) is a native OxCaml SIMD parser, with a reusable DOM API. It requires the OxCaml ecosystem and currently documents x86-oriented SIMD, with ARM availability dependent on upstream `ocaml_simd`. We inspected its documentation/dependencies; we did not build or benchmark it on this host. Its [published Intel benchmark](https://github.com/artempyanykh/simdjson-oxcaml/blob/main/docs/parser-benchmark-snapshot-2026-08-15.md) is a useful decoder reference, not an expected speedup for this encoder or our small bounded inputs.

This scalar phase uses stock OCaml and has no actual SIMD acceleration. The later linked NEON phase keeps stock OCaml and adds a private native scanner. The decoder and a possible OxCaml/toolchain adoption remain separate phases. No simdjson-oxcaml source was copied into either change.

## Reproduction and evidence

Raw samples, metadata and hashes are under `json-encoder-2026-12-05/` (historical material omitted). The frozen baseline/candidate encoder sources, benchmark/test sources, exact compressed corpus, integer experiments, noassert reproduction results, HTTP fixture and scripts are retained. `.audit/json-encoder-20261205/` retains native codec/corpus/HTTP binaries and the build snapshots; task build caches can be removed after qualification.

To rebuild codec snapshots, copy this revision’s `lib/core`, root `dune` and `dune-project`, and `framework-core.opam` into separate baseline/candidate workspaces; install the corresponding retained `*-json_api.ml` as `lib/core/json_api.ml`. Copy `test/json_api_render` unchanged into each. Verify the other core sources against `core-source-sha256.json`. Run through the existing switch, for each workspace:

```sh
opam exec --root .opam-root --switch . -- dune build --root WORKSPACE --profile release test/json_api_render/benchmark_matrix.exe test/json_api_render/test_codec.exe
```

Place `run_matrix.py`, `compare_corpus.py` and `baseline-head.txt` beside `baseline/` and `candidate/`, then execute them. Arrange a quiet machine before timing; pass `--quiet-window-confirmed` only after coordinating that pause. The matrix stores all samples, alternates order and verifies binary hashes did not change. The HTTP harness reuses the earlier retained load generator and Go binary; its dependency paths are explicit in `compare_http.py`. `verify.py` records required root checks and removes application credential settings from the child environment; PostgreSQL tests provision disposable clusters.

Implementation decisions: isolated build snapshots protect concurrent work (hash comparison addresses snapshot drift); compatibility regressions start green on the old implementation and measured performance supplies the failing acceptance gate (paired samples address timing noise). The benchmark review finding was treated as material because a supported compiler flag could otherwise produce misleading reusable measurements.
