# JSON codec performance: encoder first

Status: approved by the user on 2026-12-05 ("Approve design and implement"). On 2026-12-05 the user selected “Encoder first, then decoder”, then explicitly chose “Build our own OCaml codec” over using simdjson's native engine.

## Intent and scope

Improve the framework's JSON response path while retaining its typed application API and existing rejection behavior. The first implementation phase changes the private JSON:API encoder. Decoder replacement follows as a separately designed phase after encoder correctness and performance are established.

The user prefers the clarity of ordinary OCaml schema definitions. Keep `Json_api` and `Structured_json` as the application contracts; phase one adds no schema DSL, generated application code, reflection API, native dependency or public raw-JSON escape hatch. Matching Go or simdjson throughput is a measurement goal, not an acceptance claim made in advance.

## Approaches considered

1. **Encoder first, then decoder — selected by the user.** Target the measured response workload, retain the current strict input implementation, and qualify a smaller change before extending the work.
2. **Replace both together.** Shares more low-level machinery immediately, but combines output compatibility, malformed-input handling and performance changes in one review. Deferred in favor of the selected sequence.

Within the first approach, the user selected our own OCaml implementation, inspired by simdjson, instead of a binding to its C++ engine. Use a private pure-OCaml writer and prepared encoding metadata. Jsont did not improve the small-document encoder benchmark; atdgen was faster as a raw serializer but did not provide the framework's complete checks. Neither is a drop-in substitute.

## Evidence and useful techniques

The current `lib/core/json_api.ml` already writes JSON directly. Plain ASCII bypasses Jsonm, while strings needing escaping create a Jsonm encoder. It performs many small buffer appends and size checks, prepares member partitions for each document, and validates some identifiers again when emitting them. Preserve its resource branding, member selection and projection behavior while removing redundant work.

Go's encoder caches type encoders and field metadata and appends primitive representations into its output buffer. Translate these ideas into immutable OCaml declarations and private writer operations; do not reproduce Go's reflection machinery or permissive legacy decoding defaults. [Go encoder source](https://go.dev/src/encoding/json/encode.go)

simdjson provides CPU-specific SIMD parsing, retained parser buffers and an output builder whose string escaping can use SIMD. These are useful references, but a C++ binding adds ownership, copying and runtime-integration work. On-Demand extraction can leave unused values incompletely validated, and field lookup alone does not enforce key uniqueness. Preserve our complete-value validation contract when evaluating it. [simdjson](https://github.com/simdjson/simdjson), [performance notes](https://simdjson.org/api/4.6.4/md_doc_2performance.html), [builder](https://github.com/simdjson/simdjson/blob/master/doc/builder.md), [On-Demand design](https://github.com/simdjson/simdjson/blob/master/doc/ondemand_design.md)

The earlier codec comparison measured approximately 9.8 µs of CPU per sixteen-record document for the guarded framework reference, versus 5.1 µs for the raw atdgen writer. These have different checks and are not an expected speedup. Establish a fresh paired baseline for the exact implementation revision. [Codec comparison](../../verification/benchmark-json-codecs-2026-12-05.md)

## Encoder design

### Prepared declarations

Prepare immutable attribute/relationship partitions and encoded field-name fragments at resource declaration and fieldset construction where their names and selections are fixed. Reuse these plans across requests. Dynamic include selections may create request-local plans; no mutable global cache is introduced. Resource brands continue to guard fieldsets and included resources.

Keep all record-dependent projections at their existing invocation point. Declaration preparation must not call a record projector. Preserve omitted-field behavior, inclusion traversal and existing relative order of ID, relationship, self-link and attribute callbacks, including failure paths.

### Private bounded writer

Use one request-local output buffer with checked append operations for static fragments, punctuation, strings and primitive values. Check remaining output capacity with overflow-safe subtraction before extending the output. The output byte count must never exceed the admitted maximum; allocation capacity is an implementation detail and must remain bounded in proportion to that maximum.

Combine adjacent constant syntax fragments where doing so does not cross a projection, validation or observable error boundary. Preserve the public maximum document size of 262,144 bytes, per-call `max_bytes`, and current string, ID, collection and include-work limits.

For strings, copy contiguous valid runs efficiently and emit escapes directly, matching current output bytes for controls, quotes, backslashes and Unicode. Invalid UTF-8 remains `Invalid_value`. Establish reference tests before replacing the Jsonm escape fallback. UTF-8 validation may remain a separate standard-library pass if fusing it is not both clearer and measurably beneficial. The implementation must not silently replace invalid bytes.

Reuse the result of ID validation within an encode call where provenance is explicit in private types or control flow. Do not skip validation of newly projected linkage IDs or replace duplicate-ID checks with trust in the application.

Retain exact signed-64-bit integer emission as JSON numbers, including `Int64.min_int` and `Int64.max_int`. Benchmark direct integer append separately against `Int64.to_string`; boxed arithmetic may offset allocation savings. Keep the existing conversion if the experiment does not improve the complete encoder.

All output remains private until encoding succeeds. `document` stays abstract, and response commitment remains in the existing HTTP output boundary. There is no partial-response streaming in this phase. A mutable buffer or view must not escape with the returned immutable document.

The builder may choose helpers inside `json_api.ml` or a private Dune module with a narrow interface. Any new module must be private to `framework_core` and must not become importable by ordinary application code. No unsafe primitives, unreviewed foreign code, global mutable buffer pools or policy aliases are introduced.

## Compatibility and qualification

Before implementation, expand focused tests where coverage is missing. Exercise literal output bytes, all ASCII controls, Unicode boundaries, invalid/truncated UTF-8, long escaped strings, exact integer extrema, invalid IDs, duplicate IDs, sparse selections, relationships, nested includes, optional links and collection limits. Use every output bound around representative documents and callback traces to verify that later projectors do not run after a rejection.

Add deterministic generated cases and compare candidate output/error results and callback traces with an immutable baseline fixture. Independently parse successful JSON for semantic checks; exact bytes and exact integers remain separately asserted. Do not weaken warning 8/74 errors. Preserve all current negative-compilation and policy gates.

Measure current and candidate release binaries from the same source baseline with the same guards. Rotate order and retain all samples. Include the existing sixteen-record workload plus Unicode/escape-heavy text, sparse fields, related records and near-limit documents. Record process CPU, managed allocations, output size and ranges. Use a planning target of at least 15% lower median encoder CPU on the main workload without material regressions in the other cases; this target is a proposal, not a guaranteed result. If gains are within noise or tradeoffs are material, report them before keeping the candidate.

After focused checks and measurements pass, run compiled inspection/discovery, default `@all` and `runtest --force`, then release `@all` and `runtest --force` through the existing local switch. PostgreSQL fixtures own disposable clusters. Include real JSON:API wire tests. If account-facing behavior or account observation fixtures change, run the explicit native account-browser gate and the required transaction, wire and installed-package checks. Coordinate shared-root verification with the other project work.

Repeat the HTTP comparison after a successful encoder change; do not translate an encoder-only CPU reduction directly into requests per second. Record complete behavior and benchmark evidence, and remove only this task's temporary build caches.

## Decoder phase and SIMD decision

The next phase will separately design our own OCaml forward-only scanner and typed decoding plan to reduce the intermediate JSON tree and the second number-text scan. It must preserve exact number lexemes, strict integer spelling, full-document consumption, UTF-8 and surrogate handling, duplicate and unknown-field rejection, structural bounds, and the existing public error/diagnostic privacy contract. Callback order and error precedence need explicit investigation before direct decoding replaces the current parse-then-validate sequence.

The initial implementation uses the existing OCaml toolchain and processes contiguous byte runs. It must not be described as SIMD-accelerated merely because simdjson inspired it. Profile before considering actual SIMD. A pinned simdjson implementation may serve as an external benchmark reference, with its boundary and validation costs disclosed, but it will not be adopted as the backend under this design. Benchmark realistic request sizes within the current 64 KiB input cap; larger ingestion/NDJSON workloads would require a separate public contract. A future compiler-specific SIMD implementation or native accelerator would require a new user decision and, where applicable, native integration and negative-compilation evidence.

Neither SIMD integration nor decoder replacement is included in approval of the first encoder implementation. They remain subsequent decisions informed by measurements.

## Approved continuation

Later on 2026-12-05, the user separately approved actual SIMD while keeping OCaml 5.5. The reviewed [private NEON design](2026-12-05-json-neon-design.md) extends the original scalar phase with a bounded native scanner. Decoder replacement remains outside these encoder approvals.
