# PostgreSQL post-quantum connection and read latency

Two release runs exercised the optional operator at framework revision `69746c6` on an Apple M1 Pro running macOS 27.2. Each run used a fresh PostgreSQL 19.0 cluster on IPv4 loopback with mutual certificate authentication. The negotiated profile used TLS 1.3, ML-KEM-768 key establishment, ML-DSA-65 certificates and AES-256-GCM.

| Operation | Samples per run | Run | Median (ms) | p95 (ms) | Maximum (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| Activate fresh generation | 32 | 1 | 70.058 | 88.360 | 90.920 |
| Activate fresh generation | 32 | 2 | 67.553 | 86.019 | 88.605 |
| Read on warm pool | 128 | 1 | 0.674 | 0.796 | 0.848 |
| Read on warm pool | 128 | 2 | 0.685 | 0.848 | 1.003 |

Each of 35 fresh operator scopes activated the same generation and checked the session's certificate serial through a typed database query. The activation timer covers helper startup, generation validation, connection authentication and pool warm-up. Operator scope creation, the subsequent serial check and teardown are outside this interval. The harness discarded the first three activation times. On the last pool it performed eight further warm-up reads followed by 128 timed reads, each including checkout, query and serial validation. Timing used a monotonic clock and nearest-rank percentiles.

The server recorded exactly 35 client certificate validations and role authorizations in each run. A separate administrative connection confirmed every benchmark session closed. Both runs also completed the operator rotation and revocation checks. One client issued sequential operations on a shared host. Remote latency, concurrency, HTTP processing and deployment capacity require separate measurements.

## Reproduce

Follow the [operator build and qualification instructions](pq-postgres-operator-design-2026-12-05.md#independent-observations), building both `test/pq_postgres/driver_probe.exe` and `test/pq_postgres/generation_probe.exe` in release mode. Append `--benchmark-generations` to the documented `driver_qualify.py` invocation. Run it twice for independent disposable clusters. The two JSON rows in each run report milliseconds.
