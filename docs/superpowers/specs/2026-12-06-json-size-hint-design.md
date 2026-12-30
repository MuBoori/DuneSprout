# Optional JSON size hint

User approved implementation after two measured experiments. Add caller-selected initial-capacity hints, keep the 1024-byte default and existing function types. No automatic estimation, buffer reuse, projection prepass or dependency change.

Add `one_with_size_hint`, `collection_with_size_hint`, `query_one_with_size_hint`, and `query_collection_with_size_hint`, each with required `size_hint:int` plus the original arguments. Callers opt in by selecting these entry points; legacy functions remain exact-type compatible. Clamp any integer hint to1024–8192, then cap allocation by the existing validated max_bytes. Hint never changes output limits, validation/order or immutable response ownership.

Alternatives tested: fixed larger defaults waste small-response allocation; automatic estimates cost CPU. Selected explicit hints let callers with known collection shapes choose, without estimator overhead on existing calls. Additional named functions preserve higher-order compatibility at the cost of API surface.

Test exact legacy signatures, single/collection/query parity, extreme hints, byte limits, invalid data/fields, included records and projector traces; confirm allocation reduction on the measured16-row case and unchanged default allocation. Run required discovery/full dev/release gates and a fresh scoped review. No merge/push implied by this implementation request.
