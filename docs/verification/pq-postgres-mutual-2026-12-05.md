# PostgreSQL certificate login over mutually authenticated PQ TLS

On December 5, 2026, a disposable stock PostgreSQL 19.0 server authenticated an independently issued ML-DSA-65 client certificate and executed a restricted SQL query. Both endpoints checked fresh TLS 1.3, pure MLKEM768, ML-DSA-65 peer CertificateVerify, TLS_AES_256_GCM_SHA384 and ALPN postgresql. The client used the framework's existing OpenSSL 3.5.10 static build. The server loaded a test-only PostgreSQL extension against its own OpenSSL 3.5.10 compatibility build. The previous server-only probe ends at a SCRAM challenge. [Earlier handshake](pq-postgres-native-2026-12-05.md) [Server compatibility build](pq-postgres-native-2026-12-05.md#reproduction)

## Client proof and when it leaves the process

The separate client and server authorities, two end-entity keys, ephemeral port and private credential directory are provisioned for each run. The client scope binds that key to the configured server authority, 127.0.0.1, its provisioned port and the exact DNS SAN db.test. Its only database startup requests fw_reader on postgres. The credential directory is owner-only. Reads use fixed relative names through its directory descriptor and require an owner-only, single-link regular file with no symlink traversal at that name. The credential contains the expected subject, explicit clientAuth purpose and a private key that must match the ML-DSA-65 certificate. The plaintext PKCS#8 staging buffer is cleansed after import. The provider retains the in-process key through the connection lifetime.

| Observation on the real TLS stack | Key selected locally | Client CertificateVerify generated locally | Client Certificate / CertificateVerify received |
| --- | --- | --- | --- |
| Approved endpoint completes the handshake | Yes | Once | One of each |
| Wrong server identity, missing ALPN, or a different valid SAN under the same server root | No | No | Zero |
| Server sends its valid CertificateVerify and the link closes before its Finished | Yes | No | Zero |

The certificate callback checks the server's verified and presented paths, endpoint, negotiated parameters and peer signature before reading the client key. A bounded BIO pair sends one complete plaintext ClientHello. It retains the rest of the locally generated handshake bytes until OpenSSL completes the handshake and the client confirms the peer Finished and repeats its full checks. A second ClientHello fails the connection. The staged client accepts at most 128 KiB of incoming handshake records and buffers at most 64 KiB of outbound records. A ten-second deadline covers the probe. The release marker records the first attempted write of the authorized flight. A separate TLS recorder checks what arrived. It also counted one client Finished in the successful case. For the interrupted control a loopback relay counted zero subsequent client bytes. The fixture verified the stock sender emitted its Finished before the interruption. [TLS 1.3 handshake ordering](https://www.rfc-editor.org/rfc/rfc8446.html#section-4.4) [OpenSSL message callback](https://docs.openssl.org/3.5/man3/SSL_CTX_set_msg_callback/) [OpenSSL BIO pair](https://docs.openssl.org/3.5/man3/BIO_s_bio/)

## Server certificate verification and PostgreSQL authorization

The preloaded extension receives the host SSL_CTX with ssl_sni disabled. It captures the existing final verifier from a temporary X509_STORE_CTX and attaches its wrapper to that specific X509_STORE. The wrapper checks every presented certificate, the built path and the pinned client authority, then calls the saved final verifier. Its success marker belongs to this SSL connection. Normal OpenSSL purpose, time and signature validation still must succeed. At PostgreSQL's client authentication hook, a successful TCP login must use the fixed certificate mapping and pass the negotiated connection checks. Local administrative provisioning uses the private Unix socket. [OpenSSL store verification functions](https://docs.openssl.org/3.5/man3/X509_STORE_set_verify_cb_func/) [PostgreSQL certificate authentication](https://www.postgresql.org/docs/19/auth-cert.html)

On this exact build the host context initialization hook is at PostgreSQL 19.0 src/backend/libpq/be-secure-openssl.c:676. The active context receives the verified host store at line 1924. PostgreSQL still configures its per-connection verify callback at line 1947. OpenSSL 3.5.10 ssl/ssl_cert.c:458 passes the presented certificates into X509_STORE_CTX_init and crypto/x509/x509_vfy.c:258 invokes the store's final verifier. PostgreSQL src/backend/libpq/auth.c:2742 selects the DN or CN, line 2786 checks the configured user map, and line 667 invokes the extension before AuthenticationOk. These source boundaries were exercised against the installed unmodified server.

The fixture mapped CN=framework-reader to fw_reader, checked both session_user and current_user and read one synthetic marker through a column-level SELECT grant. Reading the adjacent restricted column produced SQLSTATE 42501. An independent client with the valid credential requested a different role and received 28000. A different client DN under the approved authority passed TLS verification but received no database authorization. The server separately rejected a missing client certificate, wrong purpose, an expired leaf, an untrusted issuer, a PKIX-valid mixed ML-DSA-44 chain and an extra unused RSA certificate. The only RSA material is a public rejection-control certificate.

Reloading a second ordinary PKIX trust root alongside the approved one preserved the extension's original anchor. Broader DN mappings and a change to host trust still denied a different principal or missing certificate. A startup configuration that would skip the host context hook was refused. Client-key controls rejected a mismatched key, public file mode, symbolic link and incorrectly provisioned port. All tests generate ephemeral ML-DSA keys under an owner-only temporary directory.

## Reproduce the stage

Use the qualified stock PostgreSQL 19.0 server binaries and the two OpenSSL 3.5.10 prefixes documented in the server-only qualification. The server development headers and loadable extension support must be installed.

```sh
python3 -B test/pq_postgres/mutual_qualify.py \
  --pg-bindir "$QUALIFIED_SERVER_PREFIX/bin" \
  --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$SERVER_OPENSSL_PREFIX"
```

This stage comprises native test programs and a disposable server extension. Database TCP remains closed in the framework. Production use still requires review of the driver integration, bounded nonblocking I/O and cancellation, certificate rotation and revocation, active-session lifetime, deployment ownership of both trust sets and the pinned PostgreSQL extension ABI. An absent client certificate can reach PostgreSQL's startup authentication check before denial. A rejected client chain terminates the TLS handshake. Neither case receives AuthenticationOk.
