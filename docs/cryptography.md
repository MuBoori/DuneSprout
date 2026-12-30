# Cryptography

The default stack includes `framework-crypto`, a bounded provider for local cryptographic operations. Its application interface fixes ML-KEM-768 for key establishment, pure randomized ML-DSA-65 for signatures, HKDF-SHA-256 and AES-256-GCM for authenticated encryption, Argon2id for passwords, and 256-bit random tokens. The interface has no RSA operation, algorithm selector, generic key decoder, or legacy fallback. Local accounts use Argon2id and distinct purpose-bound random session and CSRF tokens. Production TLS, certificate policy and database TCP require their own protocol qualification. [Provider qualification and measurements](verification/crypto-provider-2026-12-04.md), [post-quantum security amendment](superpowers/specs/2026-12-03-post-quantum-security.md), [local accounts](accounts.md).

An isolated PostgreSQL 19 qualification exercised mutual ML-DSA-65 authentication over direct TLS 1.3 with MLKEM768. The database mapped the certificate to a restricted role and enforced its column privileges. The Eio driver continues to use private sockets while its network integration is under development. [Native mutual-authentication qualification](verification/pq-postgres-mutual-2026-12-05.md)

## Run the example

Use the qualified native dependencies and local opam switch from [development setup](development.md). The compiled [example](../examples/crypto/crypto_example.ml) constructs a runtime in its composition root, then passes it into application logic that seals and opens an envelope and hashes and verifies a fixture password. Both test profiles run the same executable. It prints only a success or fixed error code.

```sh
opam exec --root .opam-root --switch . -- dune exec examples/crypto/crypto_example.exe
```

Use `Framework_crypto` from application code. A reviewed composition root uses `Framework_crypto_bootstrap.with_runtime` to supply its live runtime. Only reviewed bootstrap can provision key material or export a deliverable token. An inventoried credential repository uses `Framework_crypto_persistence.Password` to encode and decode password records. The application policy restricts bootstrap, internal implementation, native and worker imports as well as those storage codecs. [Application interface](../lib/crypto/framework_crypto.mli), [bootstrap interface](../lib/crypto/framework_crypto_bootstrap.mli), [credential repository interface](../lib/crypto/framework_crypto_persistence.mli), [trusted module inventory](../config/trusted-modules.md).

## Types, limits and formats

| Operation | Contract |
| --- | --- |
| ML-KEM-768 | Raw 1184-byte public key and 1088-byte ciphertext. Trusted provisioning imports or exports the 64-byte FIPS 203 seed in `d || z` order. The 32-byte shared secret stays opaque. A correctly sized modified ciphertext produces an implicit-rejection secret. A KEM ciphertext alone conveys no peer identity. |
| ML-DSA-65 | Raw 1952-byte public key and 3309-byte signature. Trusted provisioning takes the 32-byte FIPS 204 seed and a purpose. The signing context binds that purpose. Sign and verify accept messages up to 1 MiB. |
| Envelope v1 | Authenticated encryption of plaintext up to 1 MiB with up to 4096 bytes of external context. The wire contains `FWC\x01`, one byte of key-ID length, the key ID, a 32-byte salt, a 12-byte nonce, ciphertext and a 16-byte tag. Total overhead is 65 bytes plus the key ID. The version, ID and purpose bind the derivation and the header, purpose and caller context bind authentication. Opening authenticates before returning plaintext. |
| Password | A 1–1024 byte input, including NUL bytes, is hashed with a fresh 16-byte salt. The fixed Argon2id v0x13 profile uses 65,536 KiB, three passes, four lanes and one processing thread. The repository codec accepts a canonical record at most 128 bytes long, encoding the profile, salt and 32-byte tag. The current serialized record measures 81 bytes. |
| Token | A private 32-byte credential has a 43-byte unpadded base64url wire form. Store the purpose-bound lookup digest under the application protocol and deliver the wire only at the reviewed boundary. Session rotation, expiration and revocation belong to that protocol. |

A purpose consists of 1–64 ASCII bytes, starts with a lowercase letter and uses lowercase letters, digits, dots, underscores or hyphens. Invalid declarations raise during module initialization. A key ID is a validated label of 1–32 lowercase ASCII letters, digits, underscores or hyphens. Establish provenance at the provisioning boundary, including a trusted association between the label and material. A structural import checks the accepted format and algorithm profile.

Public keys, signatures, ciphertexts and envelopes can travel as bytes. Native handles and keyrings belong to the runtime that created them. Reimport byte encodings explicitly into each new runtime when required. Public-only KEM and signing handles remain usable after their associated private handle is destroyed. The provided key and shared-secret destroy operations are idempotent. A ring has one current key and up to seven previous keys with unique IDs from the same open runtime. Seal uses the current key. Open uses the key ID to select a key, then authenticates the header before releasing plaintext. Retain old keys for as long as the application needs existing ciphertexts. Revocation, re-encryption, backup retention and recovery require an application lifecycle policy.

## Runtime and errors

One runtime defaults to one dedicated worker and eight waiting jobs. Bootstrap may select 1–4 workers and 0–64 waiting jobs. When workers and waiting slots are full, submission returns `Busy`. Each running Argon2id job owns one 64 MiB workspace. That bounds the Argon2 workspace component to 64 MiB by default or 256 MiB at four workers, plus provider, heap, queued input and other process memory. Calls made through a closed or foreign runtime fail with `Closed`.

Cancellation lets the caller stop waiting. A running native job keeps its admission slot until native completion and cleanup. Shutdown stops admission and drains accepted work before releasing the provider. Native execution is cooperative at the application boundary, so a running C primitive has no hard in-process deadline. Operations return a fixed `Error.t` with redacted codes and messages. Wrapper-owned native secret buffers are cleansed on the covered paths. Password inputs, returned plaintext and deliberately exported provisioning bytes or delivery strings can remain in the OCaml heap.

Bootstrap uses the Eio domain manager from the process environment. Each dedicated crypto worker clears its own OpenSSL thread state at OCaml domain exit, after the executor and the backend event loop return. Custom domain managers must provide fresh, dedicated domains, let their domain exit callbacks complete, and finish any OpenSSL work before the crypto worker's exit callback. Cleanup on caller and unrelated domains remains the responsibility of their owners.

At revision `ed1f8b0`, the two worker-lifecycle cases and eight password cases passed in both development and release on Linux ARM64 with Eio’s POSIX backend. The unprivileged LinuxKit 6.10.14 container denied io_uring initialization, so qualification of that backend remains open. [Worker-lifecycle tests](../test/test_crypto_domain_exit.ml) · [Password and cancellation tests](../test/test_crypto_password.ml)

## Native provisioning and recovery

The installer verifies [source archive pins](../config/native-dependencies.json), builds into a temporary stage, validates each staged image, then renames whole directories into the selected workspace-owned destination. Discovery requires the restricted OpenSSL 3.5 LTS line starting at 3.5.10 and the qualified reference Argon2 20190702 through local prefix checks. Runtime creation verifies the paths and SHA-256 of the selected loaded images against the build. Rebuild and rerun the qualification after an approved dependency update. Keep prefix files and loader settings under operator control. [Dependency audit and scope](dependency-audit.md).

An abrupt termination can leave `.provision-native.lock`, a `.native-stage-*` directory and some already renamed prefixes. Confirm that the installer and its child processes have stopped and identify the exact destination and targets owned by the interrupted invocation. Treat any partially published set as unusable. The safest retry uses a fresh child of the repository's `.postgres` directory. For example, when `.postgres/recovery-1` is unused:

```sh
python3 scripts/provision_native.py --destination "$PWD/.postgres/recovery-1"
```

Use the resulting `openssl`, `argon2` and `install` paths in `FRAMEWORK_OPENSSL_PREFIX`, `FRAMEWORK_ARGON2_PREFIX`, `PG_BINDIR` and the package-config and loader setup in the development guide. Rebuild the opam `postgresql` binding for the new libpq prefix and verify loaded images before using the new build. To recover the original name, first ensure no programs use the affected paths. Quarantine the interrupted invocation's partial prefixes and staging directory under a different owned workspace path, remove its confirmed stale empty lock, then provision again into the vacant targets. Leave pre-existing, unrelated and system installations outside this procedure. For an interrupted `--argon2-only` run, the affected target is just `argon2` and that invocation's stage and lock.

Dune 3.25.0 has an existing metadata rewrite failure when `dune install` is given an absolute `--build-dir`. Ordinary installs with a relative build directory work. The [qualification record](verification/crypto-provider-2026-12-04.md) gives the packaging checks and platform limits.
