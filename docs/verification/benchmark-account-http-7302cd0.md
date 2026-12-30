# Authenticated HTTP benchmark at 7302cd0

Two release runs exercised the account page on an Apple M1 Pro running macOS 27.2. Each run used a disposable PostgreSQL 15.20 cluster on a private Unix socket with fsync and synchronous commit enabled. Each batch used a new listener, 60 warm-ups, then 600 timed authenticated GETs with a fresh loopback connection per request. The second run reversed session-layout order within each client count.

| Run | Clients | Session layout | Successful GETs | Requests/s | p50 ms | p95 ms | Peak listener MiB |
|---:|---:|---|---:|---:|---:|---:|---:|
| 1 | 1 | shared | 600 | 547.88 | 1.719 | 2.737 | 95.45 |
| 1 | 1 | independent | 600 | 526.76 | 1.812 | 2.658 | 95.44 |
| 1 | 4 | shared | 600 | 1404.64 | 2.694 | 3.967 | 96.02 |
| 1 | 4 | independent | 600 | 1312.92 | 2.863 | 4.298 | 96.19 |
| 1 | 8 | shared | 600 | 1263.83 | 6.046 | 8.761 | 96.70 |
| 1 | 8 | independent | 600 | 193.96 | 30.780 | 113.294 | 96.42 |
| 2 | 1 | independent | 600 | 44.52 | 14.514 | 74.365 | 95.69 |
| 2 | 1 | shared | 600 | 69.85 | 8.552 | 45.969 | 95.67 |
| 2 | 4 | independent | 600 | 92.11 | 35.029 | 104.371 | 96.17 |
| 2 | 4 | shared | 600 | 106.73 | 28.643 | 96.698 | 96.22 |
| 2 | 8 | independent | 600 | 109.81 | 56.947 | 176.398 | 96.19 |
| 2 | 8 | shared | 600 | 99.34 | 71.608 | 163.046 | 96.73 |

All 7,200 measured reads and 720 warm-ups succeeded. Each run confirmed eight logouts and rejected a cross-session CSRF token. Peak memory covers only the listener process. Other build and test jobs shared this host. A spot check during the second run showed a one-minute system load average of 27.18. The runs differed substantially and cannot establish a capacity limit or an improvement or regression against earlier revisions.

Password verification occurs during setup. Sustained writes, post-quantum handshakes and a matched Laravel implementation are outside this measurement. [Reproduction commands](benchmark-account-http-3425502.md#reproduce) · [Earlier account measurements](benchmark-account-http-4a26477.md)
