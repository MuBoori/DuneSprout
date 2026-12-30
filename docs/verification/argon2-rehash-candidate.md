# Argon2id login rehash candidate

The default writer and credential parser use `fw-argon2id-v1` with 65,536 KiB,
three passes and four lanes on one processing thread. The private candidate
`fw-argon2id-v2` uses four passes with the same workspace, parallelism, Argon2id
version 19, 16-byte salt and 32-byte tag. Both profiles select parameters at
compile time. A record cannot supply native cost parameters. The default setup,
registration, recovery and listener stay on v1. The candidate codec and
mixed-profile operation belong to the restricted crypto internals. A specially
provisioned listener may promote a confirmed match. [Rollout and recovery](../accounts.md#opt-in-password-rehash)

The mixed-profile operation submits one job to the bounded password runtime.
It performs a three-pass derivation followed by a four-pass derivation. A v1
match produces a freshly salted v2 record when promotion is enabled. A v2 match reports verification
without producing a replacement. A v1 mismatch, a v2 mismatch and missing
credential evidence all do one derivation at each cost and reject. Ineligible or
malformed database evidence should enter the missing-evidence path. Even a
password matching both dummies cannot authenticate an absent account. Native
buffers are scoped to each derivation with a single 64 MiB allocation at a time.
The dummies are prepared before serving requests. Normalizing Argon2 work reduces
one source of timing differences. The entire HTTP and database path still
requires enumeration and admission qualification before activation.

## Reproduce

Use the approved pinned providers and the project switch on a quiet supported
host. The [native provider trace](argon2-native-2026-12-04.md) records the
workspace and cleansing assumptions. The independent OpenSSL candidate oracle
uses the public test input and salt below.

```sh
.postgres/openssl/bin/openssl kdf -provider default -propquery provider=default \
  -kdfopt hexpass:0101010101010101010101010101010101010101010101010101010101010101 \
  -kdfopt hexsalt:02020202020202020202020202020202 \
  -kdfopt memcost:65536 -kdfopt iter:4 -kdfopt lanes:4 -kdfopt threads:1 \
  -kdfopt version:19 -keylen 32 ARGON2ID
opam exec --root .opam-root --switch . -- dune build --profile release test/argon2_candidate/bench.exe
for width in 1 3; do
  for mode in current candidate upgrade rejected; do
    /usr/bin/time -l _build/default/test/argon2_candidate/bench.exe "$mode" "$width"
  done
done
```

`-l` selects resource statistics on macOS. The benchmark uses the account
runtime's one worker and two waiting slots. It warms up once per mode, then
uses 24 requests. Width three uses eight bursts where a fourth submission must
return `Busy`. Latency includes queue residence. CPU time counts the measured
requests. Peak RSS is the whole benchmark process, including startup and warmup.
`current` and `candidate` isolate the single-derivation costs. `upgrade` and
`rejected` use the mixed-profile operation.

## Measured on Apple M1 Pro

Release execution on MacBookPro18,1, Apple M1 Pro, 16 GiB, arm64 macOS 27.2
(26B123). The candidate vector was independently produced with OpenSSL 3.5.10.
The runtime checked the pinned libargon2 artifact (SHA-256
`68ffb6edbc0884c4624f733e96112e959df899f8c7453b9c384f40ba6f67d452`).

| Operation | Width | p50 ms | p95 ms | CPU s per 24 requests | Peak RSS bytes |
| --- | ---: | ---: | ---: | ---: | ---: |
| v1 verification | 1 | 103.5 | 137.8 | 2.485 | 83,804,160 |
| v2 verification | 1 | 147.4 | 161.6 | 3.486 | 83,820,544 |
| Mixed upgrade | 1 | 252.8 | 265.8 | 6.062 | 84,721,664 |
| Mixed reject | 1 | 249.4 | 252.3 | 5.936 | 84,738,048 |
| v1 verification | 3 | 212.9 | 338.8 | 2.564 | 83,902,464 |
| v2 verification | 3 | 288.3 | 451.2 | 3.439 | 83,869,696 |
| Mixed upgrade | 3 | 501.8 | 862.0 | 6.155 | 84,885,504 |
| Mixed reject | 3 | 532.7 | 872.5 | 6.183 | 84,803,584 |

The mixed path consumed about 2.4 times the CPU of current verification, and
width-three p95 approached 0.9 seconds before HTTP or database work. Every
burst refused the fourth submission. One-worker peak RSS remained below
81 MiB in this harness. The standalone native probe matched both provider
vectors and observed the full workspace and original password capacity
cleansed on both paths. These are local measurements, without a fleet or
production workload.

## Activation boundary

The opt-in PostgreSQL grant and trigger authorize only the dedicated
promotion role. Its typed adapter compares the locked original account and
stages a replacement in the session rotation transaction. The revision advances
without changing the generation. The ordinary runtime role has no credential
transition access. The offline measurement is separate from the owned PostgreSQL
and HTTP tests, which check concurrent reset, broad and stale statements,
session rollback, and both durable outcomes of an interrupted COMMIT. In one case an independent observer terminates the disposable backend inside a deferred trigger and verifies the original verifier fingerprint, session rows and anonymous credential. In the other case PostgreSQL commits before the fixture withholds its acknowledgement. Both HTTP requests return 503 without issuing cookies. [Promotion fixture](../../test/test_account_rehash.py)
