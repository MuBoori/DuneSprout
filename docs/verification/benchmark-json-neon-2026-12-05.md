# Private ARM64 NEON JSON encoder — 2026-12-05

The framework now uses actual NEON instructions for its private JSON escape-byte scanner, keeping the existing OCaml 5.5.2 switch and typed API. Against the already optimized scalar encoder, the final paired run uses **45.7% less CPU for near-limit long-string documents** and **14.6% less for the Unicode fixture**. Managed allocation is unchanged. This is encoder acceleration, not a SIMD JSON decoder or a reproduction of simdjson's full architecture.

## Implementation and boundary

`lib/core/json_scan.h` searches sixteen bytes at a time for controls below 0x20, double quote, or backslash. It loads a vector only when sixteen bytes remain within the logical input length, resolves a matching block to its first escape byte, and handles the tail with a scalar loop. No readable padding or alignment is assumed. Builds with AArch64/NEON compiler support use the vector path; other builds use scalar C. A measured 16-byte cutoff keeps shorter runs in OCaml.

`json_scan_stubs.c` derives the real OCaml string length and returns a tagged offset. Negative or excessive offsets return the length before any byte access. The reviewed `[@@noalloc]` primitive neither allocates, raises, calls OCaml, unlocks the runtime nor retains a managed pointer. Its two-argument ABI works in native and bytecode builds. The private declaration is inside `Json_api.Writer`, omitted from the public interface, and the native boundary is inventoried in `config/trusted-modules.md`.

The existing OCaml writer still owns UTF-8 validation, all bounds, escaping, integer formatting, typed projection, identity/inclusion checks, callback/error order and final immutable output. `Json_api.mli` and the `Structured_json` decoder are unchanged. There is no new package dependency, OxCaml migration, public raw primitive or borrowed source from the referenced simdjson port.

## Paired complete-encoder measurements

Baseline is the qualified scalar encoder from the [previous phase](benchmark-json-encoder-2026-12-05.md), frozen before native changes. Candidate adds the private native scanner with the final 16-byte cutoff. Both snapshots use the same complete-encoder fixture and release profile on this ARM64 Mac. Five rounds alternate baseline/candidate order, with 20,000 measured documents and 5,000 warmups per ordinary sample; near-limit uses 1,000 of each. All output lengths/digests agree, and hashes are checked before and after timing. Other project agents paused heavy jobs; OS activity, CPU frequency and affinity were not controlled.

Values below are median process CPU microseconds per complete document, with all-sample minimum–maximum ranges. Positive reduction means less CPU.

| Workload | Scalar µs (range) | NEON candidate µs (range) | CPU reduction |
| --- | ---: | ---: | ---: |
| ascii | 3.843 (3.716–4.121) | 3.714 (3.711–4.119) | 3.4% |
| unicode | 4.669 (4.666–4.856) | 3.988 (3.974–4.094) | 14.6% |
| escapes | 44.940 (44.465–45.076) | 45.278 (45.241–45.846) | -0.8% |
| sparse | 2.553 (2.520–2.625) | 2.526 (2.520–2.615) | 1.1% |
| relations | 13.253 (13.166–13.674) | 13.363 (13.271–13.764) | -0.8% |
| near_limit | 669.867 (660.231–675.805) | 363.580 (360.819–370.923) | 45.7% |

ASCII is sixteen records producing 1,327 bytes; Unicode uses Arabic, Greek, emoji, accented Latin and Japanese. Escape-heavy strings contain all ASCII controls. Sparse selects one field; relationships include to-one and to-many linkage. Near-limit has sixty 4,096-byte strings. Allocation bytes per document remain 14,152 / 14,600 / 54,880 / 11,384 / 64,952 / 799,192 respectively. The long-string improvement is about **1.84× encoding throughput** at the same CPU budget in this fixture, not an HTTP throughput prediction.

Short ASCII values and keys in the main fixture do not enter NEON, so its small change is not evidence of SIMD acceleration for tiny strings. Escape-heavy and relationship workloads were slightly slower, below the predeclared 5% material-regression threshold. The long-string gain clears the 10% native acceptance threshold.

## Cutoff selection

A three-round alternating sweep encodes sixteen records with literal strings of varying byte lengths. It measures complete encoding, not the scanner alone. The final candidate reduces median CPU by 8.2% at 16 bytes, 13.2% at 32, 20.0% at 64, 27.8% at 128, 33.8% at 256, 41.5% at 1,024 and 42.4% at 4,096. Lengths 0 and 8 were 2.3% and 1.5% slower; length 15 was approximately unchanged. All sweep output lengths/digests agree.

An earlier 64-byte cutoff and an exploratory three-way 16/64/scalar comparison are retained separately. The 16-byte cutoff improved the medium-string and Unicode cases; the final tables above come from a fresh coordinated run after that choice. The earlier zero-length sweep had a 5.6% regression; it is retained rather than discarded. This single-host evidence does not establish an optimal cutoff for every CPU/compiler.

## Fresh HTTP comparison with Laravel Go

Three rotated rounds compare the retained pre-encoder framework binary, the current integrated framework, and Laravel Go v0.2.0 / Go 1.27.4. Each sample uses 32 clients, 1,000 warmups and 10,000 measured requests, 66 declared routes and the same 1,327-byte JSON response. Every request uses a new HTTP/1.1 TCP connection. There is no database, authentication or TLS. Go uses its default multicore scheduler; OCaml uses one Eio I/O domain. Socket-count cooldowns occur outside the timed samples.

| Variant | Median req/s (all-round range) | Median peak RSS |
| --- | ---: | ---: |
| Original framework | 14,350 (13,891–14,402) | 15.6 MiB |
| Current integrated framework | 15,404 (14,377–15,619) | 15.5 MiB |
| Laravel Go | 17,442 (17,179–17,795) | 31.4 MiB |

The current median is 7.3% above the original and 11.7% below Go in this run. All **90,000 measured responses**, plus 9,000 warmups, passed response checks with zero errors. The current binary also contains independently developed request-framing/header improvements, so this measures the **combined framework changes**. Its short ASCII strings do not enter the SIMD scanner. These HTTP results therefore do not measure the SIMD gain, and the ranges do not establish universal performance parity. The prior scalar-phase report retains its own separate paired results.

## Safety, compatibility and integration

The frozen scalar and native candidate agree exactly on **134,586 output/error/callback cases**. All **282 successful documents** also parse with an independent Python JSON decoder. The corpus SHA-256 remains `a92ec9f79eaa257178a55a94debba1f493fb18546dacde82a52be05a7d415f6b`; the compressed corpus is retained with the scalar phase. Existing literal and wire tests preserve exact controls, malformed UTF-8 rejection, integer extrema, limits, fieldsets and relationships.

Native and bytecode scanner fixtures check all byte values across selected vector/tail lengths and offsets, deterministic random input, and multiple domains with GC stress. Guard-page inputs end immediately before an inaccessible page. Both actual NEON and forced-scalar C pass plain, AddressSanitizer and fatal UndefinedBehaviorSanitizer runs. Production disassembly contains vector loads, comparisons, ORs and `umaxv.16b`; this is verified hardware SIMD code generation.

Independent installed-package consumers pass in native and bytecode modes for both development and release profiles. The gate verifies resolution from the disposable installed prefix, output/UTF-8/bound behavior, inaccessible private Writer imports and policy rejection of raw external declarations. The standalone C tests always run; sanitizer support is probed for ordinary tests. The designated native gate requires both NEON and sanitizers explicitly and fails if either is unavailable.

One fresh independent review found no native implementation defects and two important harness defects: recoverable UBSan diagnostics could be hidden, and host-based backend/sanitizer assumptions could reject valid scalar toolchains. Three regressions failed before the fixes and pass afterward. Fatal sanitizer behavior, surfaced diagnostics, compiled-backend detection and explicit strict flags resolve those findings. No review items were left unjudged.

All **11 root qualification gates** passed through the pinned local switch: compiled inspection, discovery, native tests, JSON wire, default build/full tests, release build/full tests, installed consumers/policy checks in both profiles, and strict NEON/sanitizer checks. Default and release full tests took 412.21 and 398.59 seconds. PostgreSQL tests used their disposable clusters. Product/test hashes remained unchanged during verification. See verification.json (historical material omitted).

## Limits and reproduction

The scalar fallback was forced and tested on ARM64; actual x86 and 32-bit hosts were not qualified. UTF-8 validation and decoding remain scalar/current implementations. These local loopback and codec results are not production capacity, full Laravel parity, or a comparison with the published simdjson parser benchmarks.

Retained evidence (historical material omitted) includes baseline/candidate/current-HTTP source archives, final and exploratory raw samples, source/binary hashes, qualification logs, native assembly, review resolution and scripts. Extract the baseline/candidate archives beside `run_matrix.py` and `run_crossover.py`; build each through the existing switch:

```sh
opam exec --root .opam-root --switch . -- dune build --root WORKSPACE --profile release test/json_api_render/benchmark_matrix.exe test/json_api_render/test_codec.exe
```

Run `compare_corpus.py` for differential checks. Coordinate idle project builds before `run_matrix.py --quiet-window-confirmed` and the crossover sweep. `verify.py` runs the full required checks with local PostgreSQL fixtures. The strict native command is:

```sh
opam exec --root .opam-root --switch . -- python3 test/json_simd/qualify.py --header lib/core/json_scan.h --guard test/json_simd/guard.c --require-neon --require-sanitizers
```

For the HTTP harness, retain the sibling `.audit/benchmark-laravel-go-20261205` runner, load generator, Go fixture and binary, plus the prior scalar-phase `baseline-server`. The committed `http-support/` directory retains the runner, Go application and load-generator source with pinned module versions; copy its contents into that sibling workspace when reconstructing it and build the binaries there as `laravel-go-server` and `loadgen-bin` using the recorded Go toolchain. Create `logs/` and `responses/` under the JSON benchmark workspace and link its `loadgen-bin` and `go-app` to the sibling files. Extract/build `http-current-source.tar.gz` with the same release profile and target `benchmark/server.exe`. `compare_http.py` records the complete source composition and all three binary hashes. These executable fixtures remain in `.audit`; only this task's isolated `_build` caches are removed after evidence preservation.

Isolated snapshots protected concurrent work; recorded hashes checked for drift. Behavioral compatibility stayed green against the reference, while paired performance measurements supplied the capability acceptance gate. The implementation remains in the authorized shared working tree; no unrelated branch integration is part of this task.
