# Native crypto dependency qualification — 2026-12-04

This record describes the native build ahead of the OCaml provider. The subsequent wrapper, Argon2, packaging and sanitizer evidence is in the [crypto provider qualification](crypto-provider-2026-12-04.md).

The local crypto-provider dependency uses OpenSSL 3.5.10 configured with `no-deprecated no-engine no-legacy`, on Darwin ARM64 with Apple clang 21.0.0. Its default provider is available; no FIPS module/certification is claimed. This qualifies selected native build properties and upstream recipes, not the future OCaml binding or a PQ network protocol.

The verified source archives are:

| Archive | SHA-256 |
| --- | --- |
| openssl-3.5.10.tar.gz | 809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03 |
| postgresql-15.20.tar.bz2 | 30e65cbbb771a39b553ed2df7e65622e65647aed55dbc19bd0fe853ff0a08442 |

OpenSSL was staged with `perl Configure darwin64-arm64-cc --prefix=<workspace>/.postgres/openssl --openssldir=<workspace>/.postgres/openssl/ssl no-deprecated no-engine no-legacy`, followed by `make -j8` and `make install_sw DESTDIR=<staging>`. The selected upstream RAND, EVP KDF, internal ML-KEM and ML-DSA test recipes passed (four recipes, twenty assertions). An installed-library probe used a fresh library context, fixed default-provider fetches for ML-KEM-768, ML-DSA-65, AES-256-GCM and HKDF, private random generation, and refusal to load the legacy provider. Symbol inspection confirms legacy RAND override and ENGINE exports are absent. This directly addresses the reviewed legacy RAND_METHOD bypass of libctx-based randomness in conventional builds.

PostgreSQL 15.20's OpenSSL-linked server build failed at link because its TLS backend references removed BIO method getters. Its compatibility macro preserved usable HMAC declarations but could not restore those exported symbols. The accepted local build uses `configure --prefix=<workspace>/.postgres/install --without-readline --without-zlib --without-openssl`, `make -j8`, and staged install. The spelling `--without-ssl` is not supported by this PostgreSQL version. No third-party source patch was introduced.

The resulting server/libpq have no TLS support. Framework database connections already require private Unix sockets; the configuration still rejects TCP. A separate disposable-cluster SCRAM test verified explicit credentials, ignored ambient PGPASSWORD/PGPASSFILE values, and rejection of `sslmode=require`. Future remote/PQ database transport requires a qualified integration. The runtime libpq no longer links libssl/libcrypto, avoiding a second conventional crypto library in framework processes. The system packages were not changed.

Both complete development/release builds and forced test suites passed after the native replacement, including 21 PostgreSQL, 12 migration and 9 native endpoint cases, repository, CLI, HTTP, policy and negative compilation coverage. These runs preceded the new crypto-only test/code work. Previous prefixes remain in the ignored staged build directory as verified backups. A portable source-pinned CI installer and complete wrapper qualification are still part of the crypto milestone.

## Installed artifact record

These hashes describe this machine's exact artifacts, not portable release checksums:

```text
3fe158ee03665432339c14ab79d83a7835287b0473326e6bdc80eff73a55825f  <workspace>/.postgres/openssl/bin/openssl
e17bf00394e6f52040289d995fe995b4ef263b7223c07058d5450eacf54591e9  <workspace>/.postgres/openssl/lib/libcrypto.3.dylib
0061da0902a0105bb1a116e3e19fbb77961d6ae253ab203ec1edf6499f6c0ad5  <workspace>/.postgres/openssl/lib/libssl.3.dylib
fd2d17604b07519f2ccdd58600297f0b1b035bca396ed566c6742d39707f53a9  <workspace>/.postgres/install/lib/libpq.5.dylib
8f1a79037e4ae0bd39182a33b54df91d28f90249942d3adfaaf7a056fed43296  <workspace>/.postgres/install/bin/postgres
2f99e8a2193caa072b128dcd343169275e9907d9da7724311b91abc2c5c3ea25  <workspace>/.postgres/install/bin/psql
68b0c675e8cef06e25577f836e866c6d4224652a944b341d113c3520f740bdc3  <workspace>/.postgres/install/bin/initdb
6a627411cae41d249b6ffa83d68e6dadeaa9c7220952afa90a8c12df76bdba9c  <workspace>/.postgres/qualified-build-wfvzxger/provider-probe-installed
eb9851ca59c78bea4f62609ab4c3f98596424752f32fcbb49bd7354b0e96fa1b  /tmp/framework-qualified-native-4ld7uqej/dev/default/examples/demo/main.exe
4156bc8bc773d88d0d504c4fde085269ae312645f1a5521bd72a1fda46eb1083  /tmp/framework-qualified-native-4ld7uqej/release/default/examples/demo/main.exe
```
