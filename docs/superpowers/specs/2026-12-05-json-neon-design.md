# Private ARM64 NEON acceleration for the JSON encoder

Status: direction authorized by the user on 2026-12-05: actual SIMD is permitted, keeping OCaml 5.5 and building a private ARM64 NEON helper. The independent builder check found nothing important left; the user approved this design and implementation on 2026-12-05. It extends the already approved encoder phase; decoder replacement remains separate.

## Intent and approaches

Accelerate the framework's own encoder without replacing its typed API or compiler. The scalar encoder already reduces main-workload CPU about 53%; long literal strings still spend substantial time scanning bytes.

The user selected **the existing OCaml 5.5 compiler plus a private ARM64 NEON helper**. An OxCaml migration was considered but changes the framework toolchain and the referenced port currently documents x86 SIMD. The existing scalar encoder remains the correctness/performance reference and fallback. No simdjson C++ backend, OxCaml dependency or public raw JSON API is introduced.

## Narrow native contract

The helper scans an immutable OCaml string from a bounded offset and returns the first byte requiring a JSON escape: a byte below 0x20, a double quote, or a backslash. If there is none, it returns the string length. It does not decode UTF-8, format values, allocate output, mutate input, project records or decide whether a JSON document is valid.

AArch64 builds with compiler NEON support compare 16 bytes at a time. A vector load is permitted only when at least 16 bytes remain inside the supplied length; a scalar tail handles the remainder. A matching vector is resolved to the first matching byte. No padding, aligned address, readable byte past the logical end, or extra CPU feature is assumed. Other builds use the same contract through a scalar C fallback. Short runs may stay in OCaml when measured call overhead makes that faster. The crossover threshold is an implementation decision established by complete-encoder benchmarks.

The OCaml external declaration stays inside the private writer omitted from Json_api.mli. Its C wrapper derives the true string length, checks the offset before pointer access and returns an OCaml immediate integer. It neither allocates, raises, calls OCaml, releases the runtime lock nor retains an OCaml pointer. This permits a reviewed noalloc call; native and bytecode use the same two-argument ABI. If an internal caller supplies an out-of-range offset, it returns the length without reading bytes. Ordinary application code cannot import the private writer or declare native externals through the application policy gate.

The helper's byte search is allowed to inspect arbitrary byte strings in isolation. Production encoding still performs the established UTF-8 and length validation before quoting; no fused UTF-8 validator is introduced in this phase. Prepared metadata, exact control escape spelling, integer formatting, identity and inclusion checks, callback/error order, per-call bounds and immutable completed documents remain unchanged.

## Qualification

Before integrating native code, add failing tests for the helper contract and build against the reference behavior. Test all byte values, every lane and tail alignment, empty/short/boundary strings, offsets, multiple matches and malformed UTF-8 as uninterpreted bytes. Compare native and forced-scalar implementations with a simple independent scalar oracle.

A standalone C harness places input directly before an inaccessible guard page and exercises zero length, short tails and vector boundaries. Compile it with address/undefined-behavior sanitizers where supported; run both the native and forced-scalar variants. Inspect the built ARM64 machine code to verify actual vector instructions are present. These checks establish bounded reads and actual SIMD execution, not a claim that all native risks have been eliminated.

Run native and bytecode OCaml fixtures, multicore/GC stress, exact full-document/output-error/callback differential tests against the frozen scalar encoder, negative compilation/policy tests for the private boundary, and an installed-package consumer for both native and bytecode linking. Explicitly inventory the new trusted C boundary. Preserve warnings 8/74 as errors.

Measure a fixed scalar baseline and candidate with paired release samples across small ASCII, Unicode, escape-heavy, sparse, relationship and near-limit documents, adding a string-length sweep for the crossover. Retain SIMD only where it improves complete encoding without material regressions on short inputs. Record raw data, ranges, build flags, backend and hashes. No promise of matching C++ simdjson or Go throughput is made.

After isolated qualification, run compiled discovery, the complete required default/release builds and suites, JSON:API wire checks and installed package/policy gates through the existing switch. PostgreSQL fixtures own disposable clusters. Coordinate root builds and timing holds with the other project chat. No application credentials, production services or database state are used. Repeat relevant HTTP measurements if the SIMD path affects that workload; do not infer request throughput from scanner microbenchmarks.

## Builder decisions

The exact private C/header organization, measured short-string threshold and test harness layout are implementation choices. Keep the native code small and auditable, avoid platform-specific build flags on non-ARM hosts, preserve the scalar fallback and do not broaden this phase into parsing or a general vector API.

References: [Arm NEON intrinsics](https://arm-software.github.io/acle/neon_intrinsics/advsimd.html), [OCaml 5.5 C interface](https://ocaml.org/manual/5.5/intfc.html), [simdjson-oxcaml](https://github.com/artempyanykh/simdjson-oxcaml).
