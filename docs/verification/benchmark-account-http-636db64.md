# Authenticated account reads at 636db64

Two release runs on an Apple M1 Pro with macOS 27.2 each started a fresh PostgreSQL 15.20 cluster. The database used a private Unix socket, fsync and synchronous commits. Each row used a fresh HTTP listener, 60 warm-up requests and 600 measured requests. Each request opened a new loopback connection and checked the authenticated page. The second run reversed session order at each client count.

| Run | Clients | Sessions | Requests/s | p50 ms | p95 ms | Peak listener MiB |
|---:|---:|---|---:|---:|---:|---:|
| 1 | 1 | shared | 508.80 | 1.929 | 2.484 | 95.84 |
| 1 | 1 | independent | 581.40 | 1.674 | 2.034 | 95.75 |
| 1 | 4 | shared | 1486.87 | 2.619 | 3.147 | 96.28 |
| 1 | 4 | independent | 1429.52 | 2.706 | 3.237 | 96.31 |
| 1 | 8 | shared | 1432.76 | 5.446 | 6.178 | 96.73 |
| 1 | 8 | independent | 1398.09 | 5.627 | 6.259 | 96.42 |
| 2 | 1 | independent | 572.95 | 1.648 | 2.241 | 95.70 |
| 2 | 1 | shared | 600.55 | 1.620 | 2.034 | 95.70 |
| 2 | 4 | independent | 1477.55 | 2.687 | 2.877 | 96.31 |
| 2 | 4 | shared | 1509.00 | 2.604 | 2.987 | 96.61 |
| 2 | 8 | independent | 1417.40 | 5.551 | 5.965 | 96.94 |
| 2 | 8 | shared | 1347.55 | 5.678 | 6.926 | 96.75 |

All 7,200 measured requests and 720 warm-ups succeeded. Both runs confirmed eight logouts and rejected cross-session CSRF. Memory covers only the listener. These short batches ran on a shared host. Measuring sustained capacity, PostgreSQL resource use, post-quantum handshake latency or relative Laravel performance requires separate workloads. [Reproduction commands](benchmark-account-http-3425502.md#reproduce)
