# Lower-allocation JSON rendering

User approved the recommended internal rendering optimization. Preserve exact public APIs, output bytes, projector order/count, error precedence, byte limits, duplicate-ID checks, included-resource limits, native scanner and immutable response ownership. Keep the 1 KiB default and optional hints unchanged.

Selected approach: avoid include tracking when no include selection exists; bypass relationship-preparation closures/state for resources with no relationships; write fixed document framing directly instead of constructing temporary field lists. Consider direct relationship identifier framing only if measurements justify it. No buffer reuse, output-copy bypass, database or transport changes.

Alternatives: shared buffers or socket-copy changes have broader lifetime risks; fixed larger initial buffers already regressed small responses. Internal construction overhead is the focused next target.

Capture baseline output/error/projector corpora and native/bytecode allocation before edits. Compare nested includes, sparse fields, links, errors, limits, empty/small/16-row/large/relationship-heavy documents. Require lower managed allocation and no repeatable material CPU/socket regression. Record mixed or negative results honestly; discard candidates that do not meet the gate. Run full required dev/release/discovery checks and independently review the retained implementation. No merge/push is implied by this request.
