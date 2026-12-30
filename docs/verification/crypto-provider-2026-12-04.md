# Crypto provider qualification — 2026-12-04

This record covers the fixed local cryptographic primitives and their framework entry points at qualification snapshot `48f32698c10984f99596323a2ee0f6c01bd43121`. Both build and test profiles ran on Darwin ARM64 and Debian ARM64. The subsequent [whole-branch review and final verification](crypto-provider-review-2026-12-04.md) records code revision `4aa902d`, with unchanged crypto inputs. Production network enforcement, key management for deployed applications and full release qualification remain open. [Developer guide](../cryptography.md), [provider design](../superpowers/specs/2026-12-04-crypto-provider-design.md).

## Reproduce the checks

Run from the repository root after installing the pinned native dependencies and opam switch. Use a non-root test account. PostgreSQL suites create and dispose of their own private clusters.

```sh
export PG_BINDIR="$PWD/.postgres/install/bin"
opam exec --root .opam-root --switch . -- dune build @all
opam exec --root .opam-root --switch . -- dune runtest --force
opam exec --root .opam-root --switch . -- dune build --profile release @all
opam exec --root .opam-root --switch . -- dune runtest --profile release --force
opam exec --root .opam-root --switch . -- dune exec examples/crypto/crypto_example.exe
opam exec --root .opam-root --switch . -- dune exec framework-demo -- routes
opam exec --root .opam-root --switch . -- dune exec framework-demo -- migrate --help=plain
opam exec --root .opam-root --switch . -- python3 test/test_crypto_discovery.py "$PWD/.postgres/argon2"
```

Each Darwin profile passed 118 Alcotest cases, 16 Python unittest cases, 23 explicit crypto API compile rejections, 11 process-isolated native fault cases and six disposable PostgreSQL 15.20 clusters. The vectors, compiler-policy checks and executable example run through the same suites. The builds emitted the existing vendored Caqti unstable-alert diagnostic.

The cryptographic checks exercise eight ACVP PQ cases, the BoringSSL seed and decapsulation known answers, implicit rejection, both directions of interoperability with the pinned OpenSSL CLI, malformed and wrong-purpose inputs, native key ownership, password profile and codec, token encoding, the RFC 5869 HKDF and NIST GCM vectors and an independent binary envelope. Each OpenSSL CLI interop child checks that both loaded OpenSSL libraries are the selected ones. The portable ciphertext check serializes the committed BoringSSL ciphertext in one runtime, closes it, then decapsulates under a trusted seed reimport and compares to the published expected secret inside the test-only comparator. [Fixture provenance](../../test/fixtures/crypto/README.md), [PQ cases](../../test/test_crypto_pq.ml).

The NIST FIPS 203 and 204 potential-update sheets were read on the qualification date. The FIPS 203 notes clarify the Appendix A table index and an Algorithm 15 comment. The FIPS 204 notes include transform notation, message representation, encoding and bounds clarifications, and a revised minimum when choosing a signing iteration limit. The framework delegates those primitive computations to OpenSSL. Qualification checks the exercised wrapper behavior and vectors. [FIPS 203 and errata](https://csrc.nist.gov/pubs/fips/203/final), [FIPS 204 and errata](https://csrc.nist.gov/pubs/fips/204/final).

## Native failures and ownership

`test/test_crypto_faults.py` starts a fresh instrumented executable process per case. Its C translation unit uses the production native source with test-only call-site instrumentation. It exercises the ordinary bootstrap and token API for typed errors and recovery. The OpenSSL allocator callbacks target the pinned source locations and refuse exactly one allocation. The observer distinguishes a failed allocator call from the final RNG return. These cases intentionally depend on the pinned OpenSSL 3.5.10 source layout and must be requalified when that pin changes.

| Case | Observed result |
| --- | --- |
| Allocator installation | A fresh process accepted the callback trio. A separate process refused replacement after a successful default allocation. |
| OpenSSL context allocation | The allocation at `crypto/context.c:446` failed. Bootstrap returned `Provider_unavailable` and skipped its callback. Guard cleanup freed the failed control once. A fresh runtime issued a token with the real RNG. |
| OpenSSL private DRBG allocation | The third matching allocation at `crypto/evp/evp_rand.c:350` failed. The real `RAND_priv_bytes_ex` returned 0 and the token API returned `Crypto_failure`. The guard cleansed and freed the pending secret once and released its context lease. The next real RNG call on the same runtime succeeded. |
| OpenSSL seed-source control | Refusing the first matching allocation at the same EVP source location still produced a successful real RNG call and token. The optional seed context failure did not establish RNG failure. |
| Wrapper C allocation | Returning null from the owned context-control or token-control `calloc` produced `Provider_unavailable` or `Crypto_failure` respectively. The token case released the existing guard lease. Both recovered on the next applicable operation. |
| Synthetic RNG return | Test-only `0` and `-1` returns after a nonzero write produced `Crypto_failure`. The pending secret bytes and guard were zero at their observed cleanup boundaries, and the secret was freed exactly once. A subsequent call reached the real RNG. |
| Cancelled caller | A synthetic RNG failure held the wrapper inside guard cleanup after resource disposal but before returning to the worker. Cancellation returned to the caller while the sole slot still reported `Busy`. Releasing the gate allowed a new real token operation. Separate runtime and password tests exercise live EVP or a real allocated Argon2 workspace during cancellation and draining. |
| Signal before runtime-lock release | A real signal raised the fixture callback before either native transition returned. Guard cleanup freed the unpublished secret once. A locked count on the open context showed zero remaining leases after cleanup and after explicit major collections. The following token call succeeded. |
| Signal before runtime-lock reacquire | Both real transitions returned. The result transferred to the local OCaml wrapper before a deliberately inserted post-return poll raised. A locked count on the open context showed one remaining lease after guard cleanup and zero after the discarded custom result finalized during explicit major collections. A subsequent token call succeeded. The poll is a fixture boundary with no worker admission slot. |

The observations cover selected returned errors, cleanses and ownership handoffs. Persistent or process-wide OOM, system entropy exhaustion, arbitrary asynchronous exceptions, native stack/register erasure and a hard deadline for a running C operation are outside their scope. [Fault fixture](../../test/test_crypto_faults.ml), [worker and live native tests](../../test/test_crypto_runtime.ml), [password worker tests](../../test/test_crypto_password.ml).

The standalone vector and native-helper C executables passed under AddressSanitizer and UndefinedBehaviorSanitizer. These builds instrumented `test_crypto_pq_vectors.c`, the three standalone fixtures and their included PQ, password and encryption C wrappers, plus the separately linked `native_support.c`. The Linux run at `59e4afbf` passed with LeakSanitizer enabled. Those inputs were unchanged by the fix at `48f32698`. The Darwin run disabled leak detection because the Apple runtime rejected `detect_leaks=1`. The loaded OpenSSL and Argon2 libraries and the OCaml runtime were outside that instrumentation. A separate earlier reference-source Argon2 build ran with sanitizer instrumentation. [Standalone build driver](../../test/test_crypto_pq_vectors.py), [reference Argon2 evidence](argon2-native-2026-12-04.md).

```sh
ASAN_OPTIONS=detect_leaks=0:halt_on_error=1 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 \
  opam exec --root .opam-root --switch . -- python3 test/test_crypto_pq_vectors.py \
  test/test_crypto_pq_vectors.c _build/default/lib/crypto/crypto_artifact.path --sanitize
```

The Linux fault executable at `48f32698` also passed all 11 processes when rebuilt with ASan and UBSan on its instrumented fault C translation unit, including its copies of `native_support.c` and `native_stubs.c`. The other objects, OCaml runtime and native DSOs kept their ordinary builds. Leak checking on this separate executable exited 1 during the first `late-hooks` subprocess. It reported 251 bytes in seven process-exit allocations with OCaml runtime stack frames for mutexes, a systhread object and bigarrays. The all-case ASan and UBSan run used `detect_leaks=0`. Whole-runtime leak qualification remains open.

## Benchmarks and memory scope

```sh
opam exec --root .opam-root --switch . -- dune build --profile release test/bench_crypto.exe
# On Darwin, collect whole-process peak RSS.
/usr/bin/time -l _build/default/test/bench_crypto.exe
```

The Darwin and Linux measurements are separate release-profile samples from the `59e4afbf0c6f78a9d90d33b570ad91f015bb5e1d` implementation. The final `48f32698` fix changed test linkage and assertions. The benchmark and provider sources were identical in both snapshots. Each sample used one worker, eight permitted waiting jobs and one outstanding operation per sample. It used 4096-byte signing messages and plaintext, 32-byte envelope context, a 9-byte purpose, a 5-byte key ID and a 24-byte password input. The public API measurements use a monotonic wall-clock timer around each call, including submission, worker execution, native cleanup and result delivery. Fixture setup, wire serialization and explicit disposal of returned handles occur outside those intervals.

Darwin used an Apple M1 Pro with 10 cores and 16 GB memory, macOS 27.2 (26B123), Apple clang 21.0.0, OCaml 5.5.2 with Eio 1.6 POSIX, and Dune 3.25.0.

| Operation | Warmups | Samples | Min (µs) | p50 (µs) | p95 (µs) | Max (µs) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| ML-KEM-768 generate | 10 | 100 | 67.208 | 91.167 | 167.625 | 397.208 |
| ML-KEM-768 encapsulate | 10 | 100 | 31.833 | 57.333 | 87.583 | 123.500 |
| ML-KEM-768 decapsulate | 10 | 100 | 29.916 | 43.084 | 50.084 | 321.709 |
| ML-DSA-65 generate | 10 | 100 | 148.083 | 162.583 | 170.125 | 181.250 |
| ML-DSA-65 sign | 10 | 100 | 240.750 | 594.292 | 2025.875 | 3680.583 |
| ML-DSA-65 verify | 10 | 100 | 130.750 | 146.875 | 186.792 | 404.375 |
| Argon2id hash | 2 | 10 | 93046.708 | 97833.917 | 103070.208 | 103070.208 |
| Argon2id verify | 2 | 10 | 93354.334 | 97899.500 | 103077.542 | 103077.542 |
| Envelope seal | 10 | 100 | 20.833 | 37.875 | 96.625 | 242.917 |
| Envelope open | 10 | 100 | 15.291 | 28.875 | 54.750 | 292.542 |
| OPENSSL_thread_stop_ex | 10 | 100 | 0.000 | 0.000 | 1.000 | 1.000 |

The Linux sample used Debian 13 on the four-CPU, 4 GiB LinuxKit ARM64 environment described below. It used the same warmup and sample counts as Darwin.

| Operation | Min (µs) | p50 (µs) | p95 (µs) | Max (µs) |
| --- | ---: | ---: | ---: | ---: |
| ML-KEM-768 generate | 90.291 | 93.083 | 103.583 | 111.250 |
| ML-KEM-768 encapsulate | 66.333 | 69.208 | 73.167 | 110.000 |
| ML-KEM-768 decapsulate | 67.625 | 70.084 | 77.292 | 360.833 |
| ML-DSA-65 generate | 190.625 | 195.167 | 231.958 | 266.417 |
| ML-DSA-65 sign | 315.000 | 556.416 | 1869.834 | 2535.334 |
| ML-DSA-65 verify | 186.125 | 188.959 | 203.417 | 307.541 |
| Argon2id hash | 214971.542 | 231648.542 | 253391.000 | 253391.000 |
| Argon2id verify | 212184.666 | 220874.167 | 235501.042 | 235501.042 |
| Envelope seal | 60.458 | 66.000 | 79.625 | 108.500 |
| Envelope open | 53.833 | 57.542 | 66.000 | 157.167 |
| OPENSSL_thread_stop_ex | 0.250 | 0.292 | 0.375 | 0.834 |

Each last row measures the actual `OPENSSL_thread_stop_ex` interval on the crypto worker after a successful private RNG call. The benchmark calls the same OpenSSL cleanup boundary directly with the live context, then disposes of the temporary native token and guard outside the interval. The interval excludes dispatch, RNG time, error-stack clearing and lease release. The Darwin timer values for that row were quantized to 1 µs. A recorded 0.000 µs means the reads fell in the same timer interval. Percentiles use the nearest rank, so p95 equals the maximum in the ten-sample password rows. These measurements are observational.

Actual wire lengths were 1184 bytes for the KEM public key, 1088 bytes for the ciphertext, 1952 bytes for the signing public key, 3309 bytes for the signature, 81 bytes for the password record and 43 bytes for the token. The 4096-byte plaintext yielded a 4166-byte envelope with 70 bytes of framing for the five-byte key ID. Output contains only lengths, timings and configuration.

Darwin `time -l` reported 90,374,144 bytes maximum RSS, about 86.2 MiB. On Linux, a dedicated parent launched only the benchmark and read `getrusage(RUSAGE_CHILDREN)`, which reported 89,704 KiB, about 87.6 MiB. Both are whole-process peaks including the OCaml heap, allocator, native provider and Argon2 workspace. Per-operation RSS and concurrent queue memory are outside these samples. The dedicated native password test observed one exact 67,108,864-byte workspace and its wipe. The per-runtime cap for that workspace component is 64 MiB at the default one worker and 256 MiB at four. The default admits a total of nine jobs and the supported maximum is 68. Queued jobs can retain input snapshots and add memory overhead. Cancellation claims come from controlled worker and native live-workspace tests.

## Native identity, installation and release scope

The source archive digests were checked against the three [native pins](../../config/native-dependencies.json). Darwin loader output for the example resolved the exact images below. The framework demo resolves the workspace libpq and `otool -L` on that library shows only libSystem as its external linkage.

| Workspace image | SHA-256 |
| --- | --- |
| `.postgres/openssl/lib/libcrypto.3.dylib` | `e17bf00394e6f52040289d995fe995b4ef263b7223c07058d5450eacf54591e9` |
| `.postgres/openssl/lib/libssl.3.dylib` (PQ CLI only in these checks) | `0061da0902a0105bb1a116e3e19fbb77961d6ae253ab203ec1edf6499f6c0ad5` |
| `.postgres/argon2/lib/libargon2.1.dylib` | `68ffb6edbc0884c4624f733e96112e959df899f8c7453b9c384f40ba6f67d452` |
| `.postgres/install/lib/libpq.5.dylib` | `fd2d17604b07519f2ccdd58600297f0b1b035bca396ed566c6742d39707f53a9` |

The direct discovery fixture passed native and bytecode startup with literal spaces and punctuation in prefixes. Its negative cases replace the OpenSSL header patch value with 3.5.9, remove a required OpenSSL configuration define, or label the copied Argon2 metadata with an older release. Each case fails discovery with its expected diagnostic. The original artifact test separately rejects same-version libraries from alternate runtime paths. This evidence covers declared profiles, available interfaces and loader-selected file identity. The supported provenance workflow uses the source-pinned installer and a reviewed, operator-owned prefix. Discovery and hashing do not independently attest the source of arbitrary ABI-compatible binaries or the immutability of mapped memory.

Both an ordinary relative-build-directory Dune install and installation using its generated opam manifest produced OCaml metadata, a native archive and a shared stub. The example ran from each install in native and bytecode modes. The archive and stub symbol scans found no fault, timing, known-secret comparison or test-gate entry points. A manual findlib client selected `digestif.c` explicitly and added both installed and switch stub directories to `CAML_LD_LIBRARY_PATH` for bytecode. A Dune client resolves the virtual Digestif implementation through its library dependencies. Dune 3.25.0's private-metadata rewrite fails when `dune install` receives an absolute `--build-dir`. The prior unchanged baseline reproduced this limitation.

```sh
opam exec --root .opam-root --switch . -- dune build framework-crypto.install
crypto_dune_install="$(mktemp -d)"
crypto_opam_install="$(mktemp -d)"
opam exec --root .opam-root --switch . -- dune install --prefix "$crypto_dune_install" framework-crypto
opam-installer --prefix "$crypto_opam_install" _build/default/framework-crypto.install
```

### Exact Linux replay

The independent replay extracted `48f32698c10984f99596323a2ee0f6c01bd43121` from a Git archive with SHA-256 `f73fc5512237b275c136f1392afd5e1250966681b6f9009cc6f0efadb3a47c87`. All 186 committed entries matched the archive after verification. The unprivileged container ran Debian GNU/Linux 13.8, Linux 6.10.14-linuxkit AArch64, glibc 2.41, GCC 14.2.0, GNU ld 2.44, OCaml 5.5.2, Dune 3.25.0 and Eio 1.6 POSIX under four-CPU and 4 GiB limits.

All 16 normal checks exited 0, including the focused native fault link, both builds and forced suites, both focused fault runs, literal-prefix discovery, native artifact and source integrity checks, installed native and bytecode consumers from ordinary Dune and opam-manifest installs, the compiled example, route listing, plain migration help, explicit compiler-artifact policy check and a refreshed opam advisory scan. Each full profile passed 118 Alcotest cases, 16 Python unittest cases, 23 explicit crypto compilation rejections, 11 isolated fault cases and six disposable PostgreSQL 15.20 clusters. The focused fault runs observed the same locked 0→0 and 1→0 lease counts described above. GNU ld linked the instrumented fault object before extracting production archive members in the test executable. The installed archive and stub scans found no test or benchmark entry points. The disposable PostgreSQL directories and native installer locks were absent after verification, and the task-owned container was stopped.

The Linux loader traces resolved the pinned OpenSSL and Argon2 in the examples and installed consumers and the qualified no-TLS libpq in the demo. The OpenSSL CLI used its two pinned OpenSSL images. The process-wide library search override was limited to the qualified libpq installation directory. The crypto runtime and CLI used the paths selected for their own loads.

| Linux image | SHA-256 |
| --- | --- |
| `/work/baseline/.postgres/openssl/lib/libcrypto.so.3` | `18a09af57b9057765c19813cb0b27262aa0004575902e200161534cd58d51afd` |
| `/work/baseline/.postgres/openssl/lib/libssl.so.3` | `ca0ffdcee77c8f11669e57dfd44ad67e7516e47fddf98762662e82254b08c969` |
| `/work/task3/.postgres/argon2/lib/libargon2.so.1` | `73cfb77ed84a551020d6bdae1b44214bfa0a9cb8a2cf72cb61094c26b932611d` |
| `/work/baseline/.postgres/install/lib/libpq.so.5.15` | `04ff1f1a1a681bad6ecb57d8ac64a2b700d12a3b3a46628a6d6c55e0af557617` |

The configured GitHub Actions Linux and macOS jobs provision the pinned native dependencies, run both profiles and exercise the dedicated discovery and standalone sanitizer paths. Remote CI, Linux x86-64, forced io_uring and other deployment platforms are outside the evidence here.

The dated dependency record separates the opam advisory scan from manual native upstream checks. The release contract still requires scanner coverage for supported native and deployment artifacts, current-feed and finding gates, scoped and expiring exceptions, and signed provenance and attestation. Production ingress, database TCP, certificate and trust-chain enforcement, sessions and authentication, and full Laravel acceptance all have separate deliverables. [Dependency audit](../dependency-audit.md), [security status](../security-status.md), [acceptance inventory](../laravel-acceptance.md).
