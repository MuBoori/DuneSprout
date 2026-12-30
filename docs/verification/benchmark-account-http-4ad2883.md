# Authenticated HTTP baseline at 4ad2883

The release listener, load client and PostgreSQL 15.20 shared one Apple M1 Pro on macOS 27.2. Each run created a disposable private-socket database with fsync and synchronous commit enabled. Each layout used a fresh listener, 60 warm-ups and 600 measured requests. Each client opened a fresh loopback HTTP connection and checked the complete authenticated account page. The second run reversed layout order.

| Run | Clients | Sessions | Validated GETs | Requests/s | p50 ms | p95 ms | Listener peak MiB |
|---:|---:|---|---:|---:|---:|---:|---:|
| 1 | 1 | shared | 600 | 523.56 | 1.819 | 2.483 | 95.94 |
| 1 | 1 | independent | 600 | 551.51 | 1.757 | 2.143 | 95.91 |
| 1 | 4 | shared | 600 | 1388.60 | 2.793 | 3.417 | 96.72 |
| 1 | 4 | independent | 600 | 1319.87 | 2.953 | 3.547 | 96.50 |
| 1 | 8 | shared | 600 | 1313.24 | 5.979 | 6.836 | 97.11 |
| 1 | 8 | independent | 600 | 1288.11 | 6.151 | 6.865 | 97.11 |
| 2 | 1 | independent | 600 | 534.50 | 1.813 | 2.236 | 95.91 |
| 2 | 1 | shared | 600 | 479.63 | 2.046 | 2.658 | 95.98 |
| 2 | 4 | independent | 600 | 1216.52 | 3.216 | 3.948 | 96.73 |
| 2 | 4 | shared | 600 | 1359.00 | 2.857 | 3.588 | 96.62 |
| 2 | 8 | independent | 600 | 1311.16 | 5.943 | 7.007 | 97.22 |
| 2 | 8 | shared | 600 | 1280.76 | 6.112 | 7.415 | 97.09 |

All 7,200 measured requests and 720 warm-ups passed. Each run verified eight logouts and rejected a cross-session CSRF token. Peak resident memory covers the listener over its lifetime. PostgreSQL, the client, and remote transport costs fall outside that figure. The short batches on a shared host characterize the authenticated read fixture. Deployment capacity and cross-framework comparisons require separate measurements.

Use the two-run release procedure and pinned native prefixes in the [benchmark methodology](benchmark-account-http-3425502.md#reproduce).
