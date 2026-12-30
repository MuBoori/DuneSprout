# Authenticated account HTTP benchmark at 4a26477

Two runs used the same release binary on an Apple M1 Pro, macOS 27.2 arm64. Each run started a fresh PostgreSQL 15.20 cluster on a private Unix socket with fsync and synchronous commit enabled. The client opened a fresh loopback HTTP connection per request and checked the authenticated account response. Each row used a fresh listener and excluded 60 warm-up requests from timing.

| Run | Clients | Sessions | Successful GETs | Requests/s | p50 ms | p95 ms | Listener CPU s | Peak listener MiB |
|---:|---:|---|---:|---:|---:|---:|---:|---:|
| 1 | 1 | shared | 600 | 440.18 | 2.108 | 3.093 | 0.38 | 94.91 |
| 1 | 1 | independent | 600 | 406.09 | 2.270 | 3.407 | 0.42 | 94.97 |
| 1 | 4 | shared | 600 | 1236.64 | 3.062 | 4.377 | 0.35 | 95.80 |
| 1 | 4 | independent | 600 | 1144.91 | 3.299 | 4.976 | 0.39 | 95.64 |
| 1 | 8 | shared | 600 | 883.63 | 7.047 | 22.487 | 0.43 | 96.00 |
| 1 | 8 | independent | 600 | 915.75 | 7.811 | 13.948 | 0.40 | 96.27 |
| 2 | 1 | independent | 600 | 456.56 | 1.981 | 3.153 | 0.37 | 95.08 |
| 2 | 1 | shared | 600 | 439.85 | 2.158 | 3.122 | 0.39 | 95.05 |
| 2 | 4 | independent | 600 | 1144.04 | 3.297 | 5.226 | 0.39 | 95.59 |
| 2 | 4 | shared | 600 | 1137.26 | 3.222 | 5.070 | 0.38 | 95.52 |
| 2 | 8 | independent | 600 | 1147.09 | 6.588 | 10.074 | 0.37 | 96.31 |
| 2 | 8 | shared | 600 | 959.48 | 7.252 | 12.381 | 0.42 | 96.00 |

Run 1 tested shared sessions first at each concurrency. Run 2 tested independent sessions first. All 7,200 measured GETs and 720 warm-ups succeeded. Both runs confirmed eight logouts and rejected cross-session CSRF. CPU covers the measured listener batch. Peak memory covers the listener lifetime and excludes PostgreSQL and the client.

These short, closed-loop runs characterize the local authenticated read path. Host load was uncontrolled. Sustained deployment capacity, public network and post-quantum handshake costs, and equivalent Laravel performance require separate measurements. [Reproduction commands](benchmark-account-http-3425502.md#reproduce)
