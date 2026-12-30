# Loopback HTTP/1.1 connection reuse

Four alternating pairs compared the default one-request listener and opt-in
reuse with the same release executable built from `48d9610`. Each sample ran
a fresh server and four independent curl clients over IPv4 loopback. Each
client sent 512 sequential `GET /health` requests. The clients checked the
status and exact two-byte body on all 16,384 timed responses. The setup used
macOS 27.2 on arm64 with curl 8.7.1.

| Listener mode | Median requests/s | Median p50, ms | Median p95, ms | TCP connections per sample |
| --- | ---: | ---: | ---: | ---: |
| Reconnect | 10,034 | 0.2990 | 0.6110 | 2,048 |
| Reuse | 13,323 | 0.2275 | 0.3015 | 128 |

Median throughput increased by 32.8% for this endpoint. The reuse samples
opened one TCP connection per 16 responses. Throughput includes client process
launch, TCP connects and completion of the response checks. Curl's per-request
timers measured latency through the full response body. Each fresh server
processed 32 untimed warmup requests, and samples had a one-second cooldown.
Project builds and competing measurements paused for this window.

The raw samples (historical material omitted) record the
source revision, executable SHA-256, client version, measurement order and
individual latency, connection and throughput results. The
[earlier writer and parser comparison](http-request-response-performance-2026-12-05.md)
measures changes with one TCP connection per request.

From the measured source revision, build through the pinned switch and use
the paired runner (historical material omitted).

```sh
opam exec --root .opam-root --switch . -- dune build --profile release examples/demo/main.exe
python3 -B docs/verification/http-connection-reuse-2026-12-05/measure.py \
  _build/default/examples/demo/main.exe /tmp/http-connection-reuse.json \
  --source "$(git rev-parse HEAD)"
```
