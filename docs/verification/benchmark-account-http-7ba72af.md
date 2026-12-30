# Authenticated HTTP baseline at 7ba72af

The OCaml release listener, Python client and disposable PostgreSQL 15.20 server shared an Apple M1 Pro running macOS 27.2 arm64. The release was built from framework source at `7ba72af`. Other qualification jobs ran on this host. PostgreSQL used a private Unix socket with fsync and synchronous commit enabled. Clients opened a fresh loopback HTTP connection per request.

Each row used a fresh listener, 60 warm-up requests and 600 measured authenticated GET requests to `/account`. The client verified the complete expected response. All 3,600 measured requests and 360 warm-ups succeeded. CPU covers the measured listener batch. Peak RSS covers the listener lifetime. PostgreSQL and client resource usage are excluded.

| Clients | Sessions | Requests/s | p50 ms | p95 ms | Listener CPU s | Peak RSS MiB |
|---:|---|---:|---:|---:|---:|---:|
| 1 | shared | 181.03 | 4.642 | 12.107 | 0.84 | 95.09 |
| 1 | independent | 189.55 | 4.534 | 10.838 | 0.82 | 95.06 |
| 4 | shared | 499.67 | 6.687 | 16.166 | 0.64 | 95.41 |
| 4 | independent | 479.49 | 6.895 | 16.965 | 0.65 | 95.64 |
| 8 | shared | 403.50 | 17.143 | 37.416 | 0.68 | 95.88 |
| 8 | independent | 438.79 | 15.479 | 35.239 | 0.64 | 95.75 |

Eight setup logins had p50 128.297 ms and p95 141.483 ms. The fixture confirmed all eight logouts, rejected cross-session CSRF and verified session invalidation. The timed path used local HTTP and private database IPC. PQ handshake cost, remote clients and Laravel performance require separate measurements.

To reproduce, use the first release benchmark command in the [two-run baseline and methodology](benchmark-account-http-3425502.md#reproduce).
