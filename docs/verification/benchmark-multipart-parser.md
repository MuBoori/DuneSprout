# Multipart parser CPU and allocation

On Darwin arm64 with OCaml 5.5.2, the streaming parser allocated about half as many bytes for a 32 KiB file as the previous buffered path. A 1 KiB file fit in a single input chunk and allocated fewer bytes on the buffered path.

| File bytes | Buffered CPU µs/request | Streaming CPU µs/request | Buffered bytes allocated/request | Streaming bytes allocated/request |
| ---: | ---: | ---: | ---: | ---: |
| 1,024 | 10.03 | 10.35 | 6,568 | 9,456 |
| 32,768 | 224.19 | 212.00 | 198,536 | 99,048 |
| 60,000 | 385.94 | 395.71 | 253,000 | 192,144 |

Each value is the median of three trials of 300 parses. The same native executable alternated the two implementations and checked the decoded file and token before timing. Both received pre-split 4 KiB input chunks. For multi-chunk bodies, the buffered path also assembled the aggregate request body as its listener did. The measurements cover parser process CPU and cumulative OCaml heap allocation. Socket reads, chunk creation, authentication, storage and response delivery are outside the measurement. Other verification jobs shared the host during collection. All measured trials (historical material omitted)

From the repository root with the pinned switch, run:

```sh
opam exec --root .opam-root --switch . -- python3 -B test/multipart_upload/benchmark/run.py
```

The runner reads the buffered parser from commit `f58ade187e9d3ec8620e6a7d8912b7ad5192d414` and the streaming parser from the checkout. These results used streaming revision `78e3b3b9249efc7d0e05bcf30d202f8ada97e1c5`. The baseline Git object must be available locally. [Benchmark source](../../test/multipart_upload/benchmark/compare.ml)
