# Foundation milestone record — 2026-12-03

The initial implementation plan is complete. This is the first runnable development milestone, not full Laravel parity or production readiness. Remaining functionality is tracked in [the parity inventory](laravel-parity.md); incomplete security gates are in [security status](security-status.md).

## Verification

The development and release profiles pass 19 OCaml test cases, 8 compiled policy-fixture groups, 3 API compile-failure cases, and 2 socket integration groups with multiple boundary cases. The suite includes the demo's application policy check. The optimized `@all` build and the route/help/policy CLI smoke checks pass. The tests use real compiled modules and loopback sockets.

`opam lint` reports only missing publication metadata: homepage, issue URL, and project license. Those need decisions before publishing. Validation for this milestone was performed on macOS ARM64 only; Linux was not confirmed. The GitHub Actions workflow starts only by hand and is not an active check ([development](development.md)).

## Independent review and repairs

A fresh reviewer inspected implementation commits from `697ac56` through `3ef66a2`. All critical and important findings were fixed in one follow-up pass:

- Replaced the dependency's unchecked request-head parsing with checked parsing. Empty/whitespace-only fields and strict field syntax were tested against an unimplemented safe skeleton before wiring in the replacement. No upstream crash reproduction was attempted.
- Corrected 204/205/304 response framing and omitted unverified representation lengths on HEAD. Raw socket regressions failed before the fix and passed afterward.
- Limited chunk-size metadata to 16 digits, checked while reading. The excessive-metadata regression failed before the fix; normal multi-chunk requests remain accepted.
- Restricted standard channel-open and temporary-file APIs. Compiler-produced fixtures demonstrated the missing checks before the fix.
- Resolved compiler module aliases, persistent identities, and declaration UIDs so harmless application functions/modules sharing restricted names remain usable. Positive fixtures failed before the fix, while unsafe alias fixtures continued to be rejected afterward. Additional failing re-export fixtures verified that `include` must preserve restrictions via the original declaration identity.

The review's minor HEAD-test concern was covered by the bodyless-response repair: tests now read actual bytes through connection close instead of relying on a client library that suppresses HEAD bodies. There are no deferred minor review findings.

## Decisions and costs

1. Used the existing clean `codex/ocaml-framework-architecture` branch. A separate worktree would add no isolation from unrelated work in this checkout; concurrent edits would require reassessing that choice.
2. Proceeded with the user's authorized development request without another approval round. Full Laravel parity remains the broader target; this milestone must not be mistaken for that completed target.
3. Made schemas polymorphic rather than returning untyped field lists. This provides typed decoded commands, at the cost of a more structured initial API.
4. Used Python fixtures to compile real OCaml artifacts and exercise the CLI. Python 3 is consequently required for development and for the workflow.
5. Separated inline and block view types and used plain-text link labels. This excludes invalid combinations early, while intentionally limiting template expressiveness until more safe constructors are added.
6. Initially used a bounded connection driver around pinned Cohttp parser/IO interfaces because the standard server did not enforce the desired early header bounds. Review superseded that approach: the framework now owns checked request parsing, body framing, and response writing on Eio, using only Cohttp public data interfaces. This increases owned protocol code and the need for fuzzing and qualification.
7. Replaced permissive upstream body parsing after malformed chunks reached a handler in failing tests. Chunk extensions and trailers remain unsupported until implemented and tested explicitly.
8. Exported the tested native dependency environment rather than claiming a portable lock. The workflow, which now starts only by hand, resolves transitive dependencies, so reproducibility, advisory scanning, and provenance remain release gates.
9. Accepted the review's four explicit scope boundaries: other Laravel subsystems; whole-build/third-party/functor security analysis and audits; production transport hardening; and hosted CI execution. Each remains documented work, with the cost that this foundation is suitable only for local development.
10. Kept the branch and checkout in place, with no remote configured or push performed. The request authorized starting local development, and no publishing or integration decision was needed to make the result usable.

These decisions do not waive the security contract or remove features from the parity target. The next milestone is a PostgreSQL-backed typed repository and migration workflow, followed by sessions/authentication and durable jobs.
