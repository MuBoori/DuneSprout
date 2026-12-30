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

## Controlled application client

The `@test/http_pq/qualification` gate now includes
[`@test/http_pq/controlled_client`](../../test/http_pq/qualify_controlled.py).
It compiles an [uninstalled client](../../test/http_pq/controlled_client.c)
against the same pinned archives. The harness owns the socket and injects
synthetic credentials through a bounded pipe. The client only accepts test
mode, one connected IPv4 loopback socket, one authority and `GET /reading/41`.
The typed handler must run once and return `reading=41`.

The generic PKIX comparison deliberately demonstrates that an extra RSA
certificate can be ignored. The controlled peer checks the entire presented
list and the independently verified path against its enrolled leaf and root.
It requires mutual authentication, the exact DNS SAN, the pinned TLS profile
and a clean end to the bounded response. The harness tries another leaf under
the same root, extra chain material, wrong trust roots, expired credentials,
missing client authentication, wrong ALPN and mismatched keys. It swaps
the server enrollment between fresh processes and requires rejection of the
old pin. A silent peer must hit the four-second process deadline.

**[Transport qualification](../release-plan.md#priorities-and-exit-criteria) remains open.**
Both clients are test peers. This experiment has no production key store,
online revocation, private routes or authenticated handoff. Require an
independently reviewed client, rotation under traffic, deployed ingress and
sustained-load evidence before proposing support. General browser access,
remote PostgreSQL and production serving remain outside this result.
