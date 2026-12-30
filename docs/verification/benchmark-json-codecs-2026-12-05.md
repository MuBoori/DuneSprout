# Jsont, atdgen and Yojson comparison — 2026-12-05

Jsont offers the simplest integration for OCaml-authored schemas: descriptions are ordinary typed OCaml values, with no extra schema language or code-generation step. In this isolated encoding experiment, atdgen generated the lowest-cost writer. Jsont did not improve the current framework reference’s CPU cost, even with a smaller per-call buffer. This is an evaluation, not a framework migration.

| Approach | Schema authoring | JSON representation | Main benefit |
|---|---|---|---|
| Jsont | OCaml types plus reusable typed descriptions | Direct typed codec; a generic tree is optional | Composable definitions and explicit result/error handling without generated files |
| atdgen + Yojson runtime | `.atd` schema and Dune generation rules | Generated typed readers/writers; no generic tree required on this path | Efficient fixed-schema code and cross-language schema reuse |
| Yojson alone | Generic JSON tree plus application conversion code | `Yojson.Safe.t` tree | Flexible dynamic JSON and tooling |

The Jsont descriptions in this fixture are built once outside the timed loop. The atdgen source generates both types and JSON codecs. Yojson’s tree is constructed inside each timed call; this reflects conversion from typed records rather than repeatedly encoding a previously built JSON tree. A prebuilt-tree workload could have different results.

## Encoding measurement

Each codec serializes the same prepared typed records into the same 1,327-byte, sixteen-record JSON:API document. Every warmup and timed output is compared byte for byte with the reference. Five rounds rotate implementation order; each cell has 5,000 warmup calls and 50,000 timed calls. All 1,250,000 timed documents matched. A full major collection precedes each sample outside the measurement window. CPU includes the common body-equality check.

| Implementation | Median CPU, µs/document | CPU range, µs/document | Managed allocation, bytes/document |
|---|---:|---:|---:|
| atdgen generated writer | 5.09 | 4.96–5.19 | 5,544 |
| Yojson, build tree on each call | 9.07 | 8.95–9.31 | 17,040 |
| Jsont, fresh 2 KiB buffer | 10.09 | 9.83–10.21 | 24,024 |
| Jsont, default buffer | 13.32 | 13.20–13.99 | 87,496 |
| Current framework, including validation | 9.77 | 9.39–10.08 | 17,232 |

Only the framework reference includes its resource-ID, uniqueness, UTF-8 and output-bound checks. The three alternative codecs are raw serializers and have not been adapted to those rules. Consequently, these numbers cannot be reported as framework speedups. They also do not measure parsing, HTTP throughput, database work, TLS or production capacity. The framework reference uses the same nested records as the other codecs, so its allocation differs slightly from the earlier flat-record fixture.

Jsont’s default string encoder uses a roughly 64 KiB intermediate output buffer here. The additional variant allocates a fresh 2 KiB buffer for every call, without cross-request sharing or output caching. It substantially reduces allocation for this small payload; it does not add a document-size limit.

These runs used the existing OCaml 5.5.2 switch and Dune 3.25.0 release compilation, with Jsont 0.4.0, Yojson 3.0.0 and atdgen/atdgen-runtime 4.2.0. This shared desktop had other project work running. Wall times were substantially affected by contention and remain in the raw results; the table reports process CPU time. No universal library ranking or HTTP improvement follows from this small experiment.

## Compatibility probes

The following observations describe the exact default entry points used in `compare.ml`. Configuration and wrappers can change some behavior. The framework column uses `Structured_json` with a required bounded signed-64-bit integer field.

| Input | Current framework | atdgen `input_of_string` | Jsont default `int64` object | Yojson generic tree |
|---|---|---|---|---|
| Duplicate `value` field | `rejected` | `accepted:2` | `accepted:2` | `tree:[1,2]` |
| Unknown extra field | `rejected` | `accepted:1` | `accepted:1` | `tree:[1]` |
| Fractional `1.9` | `rejected` | `rejected` | `accepted:1` | `tree:[1.9]` |
| String `"42"` | `rejected` | `accepted:42` | `accepted:42` | `tree:["42"]` |
| String `"0x2a"` | `rejected` | `accepted:42` | `accepted:42` | `tree:["0x2a"]` |
| Unquoted signed int64 maximum | `accepted:9223372036854775807` | `accepted:9223372036854775807` | `rejected` | `tree:[9223372036854775807]` |
| Unquoted signed int64 minimum | `accepted:-9223372036854775808` | `accepted:-9223372036854775808` | `rejected` | `tree:[-9223372036854775808]` |
| Two concatenated JSON documents | `rejected` | `accepted:1` | `rejected` | `rejected` |

`Jsont.Object.error_unknown` was also tested: it rejects unknown fields, while duplicate declared fields still use the last value. Yojson preserves duplicate members in its generic association list; application code decides how to handle them. Its table cells display only the list of `value` members; unknown fields also remain in the actual generic tree. atdgen exposes `-j-strict-fields` for unknown-field rejection. Its runtime also provides `Atdgen_runtime.Util.Json.from_string Schema_j.read_input`, whose source checks end-of-input; the trailing-document observation above concerns the generated direct helper, not every possible atdgen entry point. The runtime-wrapper behavior was source-reviewed rather than exercised in this fixture.

Encoding `Int64.max_int` produces the unquoted number `9223372036854775807` with atdgen and Yojson, but the string `"9223372036854775807"` with default `Jsont.int64`. Jsont also accepts fractional JSON numbers by truncation and accepts numeric strings under this mapping. These choices differ from the framework’s strict integer contract and require an explicit compatibility solution before migration.

All three raw encoders emitted invalid UTF-8 when given an invalid OCaml string in this probe; the existing framework refused it. Valid Unicode and escaped text produced semantically equal output with every encoder. No replacement has yet been qualified for depth, node, width, byte limits, field/projection ordering, early refusal or the complete JSON:API relationship/include behavior.

## Recommendation

Jsont is the better ergonomic fit for handwritten OCaml contracts, particularly when the same descriptions should drive decoding and encoding. atdgen is worth considering for fixed schemas where measured serialization CPU or shared cross-language definitions justify a generator step. Yojson remains useful for dynamic JSON and existing tooling.

For this framework, retain the typed facade and its enforcement while evaluating backends. Jsont’s default numeric and duplicate-member behavior prevents a direct substitution, and this workload supplies no performance reason to replace the current response writer with Jsont. A migration should first resolve those contract differences, then measure the complete guarded path.

Upstream currently recommends the experimental atdml successor and gives atdgen minimal-maintenance status. atdml uses a Yojson tree and is not the same direct generated writer measured here; its performance was not tested.

Primary references: [Jsont](https://erratique.ch/software/jsont), [Jsont codec and duplicate members](https://erratique.ch/software/jsont/doc/Jsont_bytesrw/index.html), [Jsont integer mappings](https://erratique.ch/software/jsont/doc/Jsont/index.html), [atdgen reference](https://atd.readthedocs.io/en/latest/atdgen-reference.html), [atdml maintenance direction](https://atd.readthedocs.io/en/latest/atdml.html), [Yojson](https://github.com/ocaml-community/yojson).

## Reproduction and scope

The copied framework renderer matches revision `1ffffb194f84c883247e35c99fc70c51a175c3e7` and its SHA256 is recorded in metadata (historical material omitted). Raw results (historical material omitted), summary (historical material omitted), comparison source (historical material omitted) and ATD schema (historical material omitted) are retained. The isolated dependency sources were fetched with `opam source --require-checksums`; no package was installed into the shared switch and no framework source was changed by this experiment.

The retained native executable can rerun the complete experiment from the repository root:

```sh
.audit/atdgen-json-20261205/compare.exe > /tmp/json-codecs-rerun.jsonl
```

The isolated build can be reconstructed through the pinned switch:

```sh
opam exec --root .opam-root --switch . -- dune build \
  --root .audit/atdgen-json-20261205/src --profile release -j 2 bench/compare.exe
```

The generated files are included for review. Temporary isolated build output is removed after measurement; source and measured native binaries remain. The framework’s shared switch and build cache are retained. Since this experiment changes no framework source, it does not rerun the framework’s full integration suites.
