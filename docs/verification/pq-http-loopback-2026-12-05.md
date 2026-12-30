# Owned post-quantum HTTP/1.1 loopback qualification

An uninstalled, one-shot native fixture qualifies TLS admission for one synthetic
HTTP host. It binds an ephemeral numeric IPv4 loopback socket. An independent
client from the pinned OpenSSL 3.5.10 installation completes mutual TLS. One
test receives a fixed two-byte HTTP response. A second test exercises real typed
routing, request scope and response framing after the same transport admission.

The fixture loads bounded DER certificate snapshots and the server’s PKCS#8
private key before binding. The material directory and files are owner-only.
The loader checks the exact server DNS SAN, key match, serverAuth and clientAuth
purposes, and both enrolled leaves against separate directly issuing roots.
It shares the repository’s checked ML-DSA-65 certificate predicates. On
connection, ordinary PKIX and the actual verified client path must match the
enrolled leaf and pinned root. Every presented client certificate must satisfy
the same algorithm policy and belong to the enrolled pair.

ClientHello admission requires the exact SNI and offers that include TLS 1.3,
pure MLKEM768, ML-DSA-65, `TLS_AES_256_GCM_SHA384` and `http/1.1`. The positive
alternative-offer control also sends a conventional group, another cipher and
`h2`. Only the fixed profile negotiates. Post-handshake admission checks both
signature types, the selected group, version, cipher and ALPN, peer Finished,
and the verified path. Tickets, resumption, PSK and early data are disabled by
the fixture’s initial policy. A real PSK offer is rejected. The successful
reference transcript records both ML-DSA-65 signatures and no tickets or early
data.

The connection owns a nonblocking two-sided BIO with 64 KiB per side and a
128 KiB ciphertext limit in each direction. One 2.5-second monotonic deadline
covers handshake, the single request and the response. The accept wait has a
separate 2.5-second limit. The first admissible request is an exact fixed GET
frame whose Host equals the enrolled DNS name and actual bound port. The
fixed-response fixture returns bounded status labels and the single public
response. TLS alerts and native diagnostics stay within the native verifier.

The fail-first comparison used the same pinned OpenSSL release and strict
mutual TLS settings. Its generic HTTP response was delivered despite a wrong
SNI and, separately, despite a wrong Host. The guarded endpoint refuses both.
The wire matrix also covers missing and wrong ALPN, legacy TLS, classical-only
and hybrid-only groups, wrong signature and cipher offers, incompatible client
certificates, unsolicited RSA in the presented list, plaintext HTTP, idle and
partial input, and pre-bind credential failures. A separate generic PKIX
control accepts the unused RSA certificate case.

```sh
FRAMEWORK_OPENSSL_PREFIX=/absolute/path/to/pinned/openssl \
  opam exec --root .opam-root --switch . -- dune build -j 1 @test/http_pq/qualification
```

The test owns its synthetic material under a disposable private directory. The
RED comparison is available as `test/http_pq/qualify.py --red` with the same
OpenSSL prefix and repository RSA rejection certificate. It exits 1 after
observing both baseline mismatches. [Qualification matrix](../../test/http_pq/qualify.py) ·
[Shared native verifier](../../lib/http_pq/native/server.c)

## Typed public dispatch

The typed Eio probe starts the verified helper through the optional bootstrap
with two ephemeral inherited pipes. The verifier owns the only network listener, all
credential material and TLS state. It sends at most one complete CRLF-terminated
head of up to 4,096 bytes after verifying mutual TLS. The supervisor reads the
actual bound port from the verifier and uses the existing framework request
parser to require one exact Host of `http.fixture.test:<port>`. Host and SNI
use the same fixed fixture DNS name. The bounded head also requires HTTP/1.1,
at most 99 header fields, and bodyless framing. Content-Length zero is allowed,
while transfer coding, Expect and Upgrade are refused. The verifier rejects
bytes returned beyond the head terminator and additional application bytes that
OpenSSL has already decrypted. The fixture closes after one response without
interpreting unread TLS records as requests.

The supervisor creates an unbound ingress value with only Accept,
Accept-Language and If-None-Match fields copied into dispatch. The ephemeral pipes model a trusted transport within the
fixture. The closed registry uses public typed GET declarations, including a
decoded numeric path value. It opens the normal request scope and calls
`Dispatch.dispatch_and_write`. The ordinary output claim precedes enqueueing
the response, which must have close framing and fit within 8,192 bytes. The
verifier reads the entire bounded response from its private reply pipe before
writing any of it to TLS. The original connection deadline also covers the
relay and TLS response write. The supervisor separately bounds dispatch by the
remaining connection budget and its process switch owns child cleanup.

The independent TLS transcript verifies the same fixed wire profile on the
typed success path. Wire tests assert the bound argument, framing and
Connection close, normal 400 and 404 responses, 405 with Allow and HEAD body
suppression. Handler counts verify that invalid framing, Host, TLS and a
partial-input deadline cannot enter a route. A deliberately slow public handler
enters once and sends no response after its budget expires. Synthetic account
cookies and proxy fields cannot confer authority. The fixture has no bound
origin, browser reply scope or account declarations. Its zero exit status reports that
the TLS exchange sent one complete response, including a framework-generated
HTTP denial if applicable.

```sh
FRAMEWORK_OPENSSL_PREFIX=/absolute/path/to/pinned/openssl \
  opam exec --root .opam-root --switch . -- dune build -j 1 @test/http_pq/typed_dispatch
```

The typed RED control runs `test/http_pq/qualify_dispatch.py --red FIXED_SERVER`
with the same OpenSSL prefix and rejection certificate. It fails at the
expected 200 wire response for `/reading/41` on the pre-dispatch native
mode. [Typed wire matrix](../../test/http_pq/qualify_dispatch.py) ·
[Scoped dispatch probe](../../test/http_pq/installed_probe.ml) ·
[Installed package qualification](../http-pq.md)

Production ingress still needs a qualified application transport, deployment
and certificate lifecycle. Reusable TLS connections, trusted proxies and
protected browser routes have separate acceptance work. The ordinary
development listener retains its environment and numeric loopback
gate. [Production profile requirements](../superpowers/specs/2026-12-03-post-quantum-security.md#network-protocols-and-deployment)
