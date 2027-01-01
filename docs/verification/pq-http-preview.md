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

### Two occupied handshake slots

The [operator probe](../../test/http_pq/operator_probe.ml) counts real
per-connection helpers separately from enrollment checks. It records the
peak even between observations and removes a helper from the live count
only after its switch releases it and the process exits. The test waits
for both slots to fill before it connects a waiting TCP socket. TLS on
that socket starts after the indicated change.

| Event on the same test listener | Helpers started so far | Successful reads so far |
| --- | ---: | ---: |
| One idle peer leaves and the waiting client reads | 3 | 1 |
| Two silent peers reach the handshake deadline and both sockets close | 5 | 1 |
| Rotation drains two idle peers. The waiting client trusts the new server but presents the old client identity | 8 | 1 |
| Replacement client reads | 9 | 2 |
| Revocation drains two peers. A new connection while closed starts no helper | 11 | 2 |
| Recovery client reads | 12 | 3 |
| Stop with both slots occupied | 14 | 3 |

The probe must finish with zero live helpers and peak occupancy of two.
The harness checks handler entries, socket closure and an empty private
work directory. This small loopback test exercises admission and cleanup.
Deployment still needs an approved workload, resource limits and timing
measurements at the actual ingress.

### Cutover with active reads

The same controlled client also connects to the [operator probe](../../test/http_pq/operator_probe.ml).
The test changes both pinned leaves while the first connection has a
request inside the handler. A second connection completes a read before
cutover. The controller requires the first handler to leave before it
acknowledges the change. The held client must receive no HTTP response.
Repeat this sequence when revoking the second enrollment.

| Checkpoint | Cumulative handler entries |
| --- | ---: |
| First successful read and premature replacement attempt | 1 |
| Server and client rotation with two overlapping requests | 3 |
| Old pins, a stale client with a current server pin, and the converse | 3 |
| Replacement read followed by two overlapping requests during revocation | 6 |
| Rejected reactivation and all three clients while admission is closed | 6 |
| Third enrollment active, second client rejected, third client served | 7 |

After shutdown the probe checks the private working directory is empty.
The [retained journal](../http-pq.md#retained-floor-on-one-host) lives outside
that directory. With the original minimum of zero, a new process must refuse
enrollment two before listening. Enrollment three accepts only the recovery
client and records one handler entry.

The [operator test](../../test/http_pq/qualify_operator.py) also kills its own
process group after an acknowledged revocation. A replacement must acquire
the lock and refuse the retired sequence. A competing operator, a changed
roster, a missing middle record, a damaged tail, insecure permissions and
an older copy below the trusted minimum all fail. Losing custody during
cutover must drain the running request and leave the scope closed. This
is a process crash test. Disk power loss and operator recovery after an
actual backup restore still need staging evidence.

### Restore with an independent retirement checkpoint

The controlled client fixture saves the journal after the first cutover,
when it records retirement through generation one. The controller then
revokes generation two during an active request. It uses the acknowledged
command as the recovery minimum, independently of the backed-up journal.

The fixture copies the synthetic credential directories to new paths and
starts fresh operator processes with an empty helper directory.

| Restored state | Required observation |
| --- | --- |
| Pre-revocation copy, minimum two, request generation three | Refuse before bind and leave the stale file unchanged |
| Current copy, minimum two, incomplete approval list | Refuse the mismatched roster before bind |
| Current copy, original roster, request generation two | Refuse the retired generation before bind |
| Current copy, original roster, request generation three | Deny both retired clients despite their current server pin, count zero handler entries, then return the third registry's response exactly once |

The fixture uses separate directories for the two copies. It never repairs
the stale file in place. The controller and the restored process share a
test machine. Staging must demonstrate independent checkpoint custody,
recovery after actual host loss and operator approval before reopening.

### Public route selection during rotation

The operator fixture supplies [per-enrollment registries](../http-pq.md#bind-public-routes-to-an-enrollment)
in reverse order. Each has the same path and a distinct response. Missing,
extra, duplicate and pin-mismatched entries must fail before bind. A failed
activation must keep the first registry. A successful cutover must drain a
held request before confirming the switch. The old client must receive no
response, even with a header claiming the new identity. After revocation
the second client loses access and a third enrollment gets its own response.

**[Transport qualification](../release-plan.md#priorities-and-exit-criteria) remains open.**
All clients are test peers. The experiment covers two simultaneous public
reads on loopback. Production key custody, independent client review,
authenticated handoff to private routes, a deployed ingress and sustained traffic remain
open. General browser access, remote PostgreSQL and production serving
remain outside this result.
