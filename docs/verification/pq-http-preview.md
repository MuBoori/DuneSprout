# Controlled HTTP client qualification

The pinned OpenSSL 3.5.10 command-line client completed a mutually authenticated
loopback exchange with the native fixture on macOS arm64. Both development and
release passed the following targets using the local switch and pinned native
prefixes from [development setup](../development.md).

```sh
for profile in dev release; do
  opam exec --root .opam-root --switch . -- dune build --root . --profile "$profile" --force -j 3 \
    @test/discovery @test/http_pq/qualification @test/http_pq/typed_dispatch \
    @test/http_pq/listener @test/http_pq/operator || exit 1
done
```

The [wire check](../../test/http_pq/qualify.py) asserts TLS 1.3, MLKEM768,
two ML-DSA-65 CertificateVerify messages, TLS_AES_256_GCM_SHA384 and no
tickets, PSK or early data. Offering alternatives still selected this profile.
The new negative control advances only the client verification time beyond
the two-day fixture lifetime. It requires an expiry diagnostic, a failing
client, no HTTP output and server-side TLS refusal. This covers expiration
of the server path as a whole, without isolating leaf expiry from root expiry.

Other passing controls include wrong SAN, SNI and Host, classical-only offers,
RSA-only signatures, an extra RSA client certificate, expired clients,
typed routing, bounded slots, cancellation, listener shutdown and enrollment
revocation. See the [loopback matrix](pq-http-loopback-2026-12-05.md).

**[Transport qualification](../release-plan.md#priorities-and-exit-criteria) remains open.** This client is a test peer. A generic PKIX control
accepted an unused RSA certificate. The fixture rejects such client material,
but a supported application client still needs equivalent enforcement on the
server path, including presented certificates and the trust anchor. Require a
reviewed client implementation, a deployed ingress with authenticated handoff,
and evidence under sustained load before proposing production support.
Browser compatibility, remote PostgreSQL and production serving remain outside
this result.
