# Post-quantum security amendment

The user's 2026-12-03 instruction requires post-quantum cryptography by default and excludes RSA. This overrides earlier conventional TLS/public-key defaults across the framework. Full Laravel functionality remains the target, adapted to this constraint; incompatible legacy authentication or transport integrations must fail closed rather than enable RSA compatibility.

## Cryptographic profile

The intended asymmetric defaults are **ML-KEM-768** for key establishment and **ML-DSA-65** for signatures, using maintained implementations of [NIST FIPS 203](https://csrc.nist.gov/pubs/fips/203/final) and [FIPS 204](https://csrc.nist.gov/pubs/fips/204/final). Algorithm availability is not proof of correct protocol integration. Do not implement these primitives from scratch. Select and qualify a narrow provider boundary; direct native APIs stay restricted to inventoried adapters. Primitive tests must include known-answer/interoperability vectors, malformed inputs, invalid signatures, implicit rejection behavior, ownership/zeroization and bounded allocation.

Symmetric protection uses an approved 256-bit authenticated-encryption profile, explicit key IDs/versions, purpose-bound derivation and authenticated metadata. Hashes, password hashing and random tokens have distinct roles; they are not replaced with public-key encryption. Use a maintained Argon2id implementation for passwords with bounded CPU/memory execution, and 256-bit random session/reset tokens. Primitive suites and envelope formats need a reviewed design before implementation; no claim of post-quantum application encryption exists yet.

The framework must expose no RSA generation, import, encryption, signature, JWT verifier or compatibility profile. An imported key must have its algorithm, size/parameters, purpose and provenance checked. Do not trust an input's algorithm label. Reject classical-only key exchange, signatures and certificate chains for protected network connections. A hybrid PQ key-exchange profile may only be supported if its PQ component is mandatory and the exact profile is explicitly documented; it never permits RSA authentication or a classical-only fallback. Default selection should prioritize the smallest qualified profile meeting the security requirement and measured resource budgets.

Provider libraries may contain algorithms that the framework does not support; application code must not obtain their general API. Their presence is not permission to expose RSA. The same restrictions apply to generated applications and agent tools. Migration SHA-256 checksums detect definition drift; they are not digital signatures or authentication claims.

## Network protocols and deployment

Require TLS 1.3 and verified peer identity, negotiated PQ key establishment, an approved PQ signature profile and an RSA-free trust chain. A normal `sslmode=verify-full` connection alone does not establish these properties. Test actual negotiation, wrong names, untrusted/expired chains, wrong algorithms, downgrade attempts and protocol failure. The initial profile is TLS_AES_256_GCM_SHA384, pure MLKEM768 and mldsa65 with ML-DSA-65 public-key and certificate-signature algorithms throughout the trust path. Negotiation controls do not enforce issuer algorithms: validate the actual verified chain, including its trust anchor, before accepting application traffic. Validate configured trust material and presented certificates against the same profile; alternative paths or cached sessions must not bypass it. Disable PSK/resumption/0-RTT in the first qualified adapter until equivalent guarantees are proven. Fail startup if the chosen provider/build cannot enforce the configured profile. Do not label a connection PQ-secure because its OpenSSL build supports ML-KEM.

The existing PostgreSQL adapter supports private local Unix-domain sockets. **TCP configuration is now rejected** pending qualified PQ transport enforcement. Local IPC uses OS directory/socket permissions, not a cryptographic PQ claim. Loopback development HTTP remains development-only; production ingress needs a qualified PQ termination profile and explicit trust boundaries. HTTP clients, mail, OAuth/OIDC, WebSockets, database TCP, remote cache and worker connections inherit the same protocol requirement. External providers with incompatible certificates/protocols remain unavailable until a compliant integration exists.

PQ keys/signatures and handshakes increase message sizes and cost. Configure and test bounded certificate chains, key/ciphertext/signature lengths, handshake concurrency, buffering, CPU admission and timeouts. Keep expensive key generation and signing off the I/O domain. Measure overhead; do not promise zero-cost cryptography.

## Immediate implementation and continuation

- Done in the PostgreSQL milestone: TCP rejected before connection establishment, no classical-only exception flag, local IPC continues to pass real database tests.
- The native build and typed OCaml primitives have recorded qualification for local use. TLS feasibility experiments leave production transport enforcement open. [Provider qualification](../../verification/crypto-provider-2026-12-04.md).
- Next milestones include protocol negotiation and trust enforcement, application key lifecycle, sessions/authentication and durable jobs.

Security tests and the parity inventory must distinguish implemented enforcement from planned capabilities. Full production readiness remains gated on complete cryptographic, protocol, dependency and deployment evidence.

The [native TLS feasibility report](../../verification/pq-tls-native-2026-12-04.md) includes successful mixed-issuer controls: an ML-DSA-65 handshake can still validate a leaf signed by an explicitly trusted RSA or ML-DSA-44 issuer. This is evidence for explicit chain-policy enforcement, not an accepted framework transport profile.
