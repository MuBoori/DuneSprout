# Optional JSON size hint qualification

Implemented on `codex/json-size-hint`, based on main `92404e7e`. Four additive `*_with_size_hint` entry points preserve all existing function signatures and the 1024-byte default. Hints clamp to 1024–8192 bytes, then to the existing output limit. No automatic estimate, buffer pool or projector prepass is introduced. [Usage](../json-size-hints.md)

The initial regression failed on the missing `one_with_size_hint` API before implementation. Direct and admitted-query tests compare single/collection output and projector traces, including sparse selection, tiny output limits and extreme integer hints. Existing codec tests produce 134,586 output/error/projector-trace rows; all match for eight different hints. Native and bytecode cases pass, including independent document storage and exact legacy first-class function types.

Full development and release builds/forced suites, compiled inspect and discovery passed through the pinned OCaml 5.5.2 switch with disposable PostgreSQL clusters. Independent review found no product defect; its suggested retained-document test improvement now renders different bytes before checking the original. That revised assertion passed the full release suite and final serial development native/bytecode checks. Both independently installed native and bytecode consumers passed against a private staged framework-core package.

A matched allocation-only check against the frozen pre-change release executable returned identical 1327-byte output and 14152.018 allocated bytes/render for both default implementations over 10000 iterations. CPU timings from that unisolated comparison are not evidence of a speedup. The tracing regression fixture allocated 15688 bytes with either default entry point and 14624 bytes with a 2048-byte hint (1064 bytes saved); bytecode also reduced allocation. These are encoder fixtures, not whole HTTP request or throughput measurements.

Initial harness corrections: the bytecode test needed the repository's scoped native-stub path; a concurrent standalone Dune request was rejected and is not counted as a successful check; the installed test first omitted the stublibs install section. Each was corrected and rerun serially. No product fix or full-suite rerun was needed for the final staging correction.

Source and full-gate log hashes (historical material omitted) · Final focused output (historical material omitted) · Installed consumer output (historical material omitted) · Default allocation comparison (historical material omitted)

The branch/worktree is retained; this change has not been merged or pushed by this implementation task.
