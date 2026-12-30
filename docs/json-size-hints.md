# Optional JSON response size hints

The existing `Json_api.one`, `collection`, `query_one` and `query_collection` functions keep their signatures and start with a 1024-byte buffer, capped by `max_bytes`. No size estimation runs automatically.

For a known collection shape, opt in with a cheap caller-selected hint:

```ocaml
let render query rows =
  Framework_core.Json_api.query_collection_with_size_hint
    ~size_hint:2048 query rows
```

The result is the same typed document accepted by `Framework_http.Http.json_api`. Handle the existing rendering errors as usual. `one_with_size_hint` and `collection_with_size_hint` accept direct resource declarations; `query_one_with_size_hint` and `query_collection_with_size_hint` preserve admitted sparse-field/include selection.

Hints are initial capacity in bytes, clamped to 1024–8192 and then capped by the validated output byte limit. Negative hints select the minimum; huge hints select the maximum. An underestimate grows normally. A hint cannot raise the output limit or skip validation. The resulting immutable string remains independent of later renders. No buffers are pooled.

Use a hint only where the application already knows a useful approximate size. Do not call projectors early or encode twice to compute it. A larger initial buffer can waste memory on small responses. The measured 16-row fixture saved 1064 bytes of encoding allocation with a 2048-byte hint; that is not an end-to-end HTTP speedup or a guarantee for other payloads. The previous automatic-estimator experiment also showed CPU overhead for sparse output. Keep the default when uncertain.

A [matched HTTP experiment](verification/json-size-hint-http-2026-12-06.md) found a modest throughput improvement for a 9.4 KB document with four serving domains, alongside lower allocation. The 1.3 KB document showed no reliable throughput improvement. Choose hints by measured workload.
