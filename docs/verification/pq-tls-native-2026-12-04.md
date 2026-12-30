# Pure post-quantum TLS loopback experiment

The workspace OpenSSL 3.5.10 build completed a fresh TLS 1.3 handshake and an HTTP request over an ephemeral `127.0.0.1` listener. Both peers restricted key exchange to pure `MLKEM768`, handshake signatures to `mldsa65`, and the cipher suite to `TLS_AES_256_GCM_SHA384`. The client verified the `localhost` DNS SAN using the sole test trust anchor. The presented leaf and its trust anchor each used ML-DSA-65 for both the X.509 public key and certificate signature. Framework TCP remains disabled. [OpenSSL TLS configuration](https://docs.openssl.org/3.5/man3/SSL_CONF_cmd/), [OpenSSL verification options](https://docs.openssl.org/3.5/man1/openssl-verification-options/)

The client transcript records `MLKEM768` (group 513) in the ServerHello key share, TLS 1.3 in its supported-versions extension, and `mldsa65` (`0x0905`) in CertificateVerify. It reports a new session, verified peer name `localhost`, verification result `0 (ok)`, and HTTP 200. The server disables the cache, sets ticket count and both early-data maxima to zero, and configures no PSK. The client supplies no PSK or saved session. The positive transcript contains no ticket, PSK identity extension, or early-data extension. [OpenSSL s_server](https://docs.openssl.org/3.5/man1/openssl-s_server/), [OpenSSL s_client](https://docs.openssl.org/3.5/man1/openssl-s_client/)

| Changed client input | Observed rejection |
| --- | --- |
| Verification name `wrong-host.invalid` | Hostname mismatch |
| Unrelated ML-DSA-65 trust anchor | Unable to get local issuer certificate |
| TLS 1.2 only | Unsupported protocol |
| `mldsa44` or `ed25519` only | No shared signature algorithms |
| Classical `X25519` or hybrid `X25519MLKEM768` only | No suitable key share |
| `TLS_AES_128_GCM_SHA256` only | No shared cipher |

Two controls deliberately trusted non-profile test anchors while keeping both peers' TLS settings fixed. In both cases the OpenSSL handshake completed with `mldsa65` and accepted the verified `localhost` identity. One test anchor used ML-DSA-44 to sign the ML-DSA-65 leaf. The other used RSA-3072 and `sha256WithRSAEncryption` to sign its ML-DSA-65 leaf. Standard X.509 trust verification plus an `mldsa65` CertificateVerify policy therefore permits these chains. A framework adapter would have to enforce ML-DSA-65 public key and signature algorithms on every certificate in the actual verified path, including the trust anchor, before exposing application traffic. The RSA material was generated exclusively for this certificate-policy control and its private key was deleted with the other synthetic keys. [OpenSSL signature algorithm configuration](https://docs.openssl.org/3.5/man3/SSL_CTX_set1_sigalgs/), [OpenSSL 3.5.10 certificate-selection source](https://github.com/openssl/openssl/blob/openssl-3.5.10/ssl/t1_lib.c)

Run `python3 .audit/pq-tls/probe.py` from the repository root. It creates a new mode-0700 evidence directory beneath `.audit/pq-tls`, binds one test-owned loopback listener per case, and removes its mode-0600 private keys on exit. The completed run is `.audit/pq-tls/run-ms_jpy_b`. Its `commands.log` records every OpenSSL invocation. `positive.client.trace`, `peer-presented-verified-chain.log`, and `mixed-chain-control*` and `rsa-chain-control*` record the negotiated handshake and the verified chains. `.audit/pq-tls/latest.log` records the result of all eleven cases. This experiment covers the installed OpenSSL CLI pair on macOS ARM64.
