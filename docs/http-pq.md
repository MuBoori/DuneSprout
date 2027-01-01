# Optional mutual post-quantum HTTP transport

The optional package has reviewed one-shot and persistent bootstraps for
ordinary public typed HTTP routes. Its initial operating scope is IPv4 loopback in the explicit
development and test environments. Ordinary applications keep using the
`framework-http` facade.

The bootstrap requires a canonical DNS identity, an explicit port, an absolute
helper path, and separate private credential and work directories. It checks
the registry's compiled bindings and rejects browser, signed, protected and
mutation bindings before listener or process setup. The native verifier owns
its only network socket and establishes the same pinned mutual PQ profile as
the loopback qualification. On the post-handshake side, the framework admits
only one bounded, bodyless request whose Host uses the same DNS name and the
bound port.

The installed native helper and its bootstrap have one build identity. Before
execution, the bootstrap snapshots up to 32 MiB of executable bytes into a
fresh, private directory and verifies them against the embedded helper digest. The helper and its
supervisor use two inherited pipes. The pipe protocol carries one complete
request head and one prepared close-framed response. The helper obtains the
client IPv4 address and source port from the accepted socket. It sends those
six bytes on the private request pipe after mutual TLS authentication.
A route configured with the optional PostgreSQL public rate limiter shares
its direct-IP quota across listener processes. Forwarded headers do not
select a bucket. The only application
entry point uses the existing scoped HTTP dispatcher. It confers no account
or browser authority.

The persistent rate-limit fixture verifies successive requests share the
actual IPv4 quota even when forwarding fields change. TLS and Host refusals,
and a stalled connection before dispatch, leave the quota untouched. An
admitted handler cancelled by its deadline retains its committed charge
without authorizing a later request. [PostgreSQL quota fixture](../test/pq_rate_limit/check.py)

The package qualifies installed loopback behavior. Production ingress,
deployment on independent hosts, browser HTTPS authority and the Secure-cookie
profile remain future qualification stages. [Transport profile](verification/pq-http-loopback-2026-12-05.md)

## Configure the reviewed bootstrap

Build or install `framework-http-pq` with the qualified OpenSSL 3.5.10+ds.1 prefix
set in `FRAMEWORK_OPENSSL_PREFIX`. It links the helper against static TLS
archives from that prefix. The installed executable is
`lib/framework-http-pq/framework-pq-http-helper` under the install prefix.
The record under `share/framework-http-pq/provenance-v1.json` contains SHA-256
digests for the executable, build helper, verifier source, certificate policy
header, and both OpenSSL archives. The executable digest also binds the
reviewed OCaml bootstrap to its own build's helper. The compiler, OpenSSL and
system headers beyond the named policy header, and OS dependencies have
separate provenance. The [outbound HTTPS client](outbound.md) has its own
helper, build record and digest under the same rules; the two are not
interchangeable.

Supply absolute paths with real directory components to
`Framework_http_pq_bootstrap.configuration`. The dedicated work and
credential directories must be owned by the serving user and accessible only
to that user. Their ancestors and the helper's ancestors must be owned by
root or the serving user and protected from unrelated writers. A root-owned
sticky directory such as the real system temporary directory is allowed.
The serving user and the selected installation are part of the trusted local
bootstrap. Keep the work directory on a trusted local filesystem.

Place the following owner-only regular files in the credential directory.

| File | Contents |
| --- | --- |
| `server-root.der` | Directly issuing self-signed server trust root |
| `server.der` | Server leaf with exactly the configured DNS SAN and serverAuth |
| `server.pk8` | Matching unencrypted DER PKCS#8 key |
| `client-root.der` | Separate directly issuing self-signed client trust root |
| `client.der` | Enrolled client leaf with clientAuth |

All certificate keys and signatures must use ML-DSA-65. The independent client
must trust the server root and verify the configured server name. The server
admits only the selected client certificate and pinned issuing root. TLS uses
pure MLKEM768, ML-DSA-65 authentication, TLS 1.3, the AES-256-GCM SHA-384
cipher suite and HTTP/1.1 ALPN. Session tickets, PSK and early data are disabled.

Validate the compiled registry with `public_routes` before calling `serve_one`.
The bootstrap requires `FRAMEWORK_ENV=development` or `FRAMEWORK_ENV=test`.
Choose port zero for an ephemeral listener. The readiness callback receives
the actual port. The client sends one origin-form request to numeric IPv4
loopback with the configured DNS name in SNI and the exact DNS and port in
Host. Accept, language preference and asset validator headers can reach
ordinary public routing. The connection ends after one response.

The native accept wait and subsequent connection each have a 2.5-second
deadline. Input is at most 4,096 bytes and 99 header fields. Requests can
declare zero bytes of body. Transfer coding, Expect and Upgrade are refused.
The completed HTTP frame sent over the pipe is limited to 8,192 bytes. The
trusted application remains responsible for handler and renderer memory and
CPU, and for cooperative cancellation. The native TLS BIO has 64 KiB per side
and ciphertext is capped at 128 KiB per direction. The helper supervisor
also has a seven-second bound after local executable preparation. On
cancellation the request closes and the switch kills and reaps the helper
before removing the verified executable snapshot.

A successful call delivered one complete response, including a
framework-rendered error if applicable. A timeout or refusal grants no
authority to retry arbitrary handler effects. `Cleanup_failed` can be reported
after response delivery.

## Run a bounded listener

Use `serve` with the same configuration and compiled public routes, an
explicit `max_connections` between one and eight, and a stop promise. Each
invocation verifies one private executable snapshot. Before binding, the native
preflight validates the certificate and key files and seals the four public
certificate identities. Each admitted peer gets a new process with the accepted
socket and its own inherited pipes. The child checks both connected IPv4
endpoints and the exact local port, revalidates the credentials against the
startup seal, and verifies the TLS session before handing off HTTP. Fixed
`serve` takes one enrollment for its lifetime. Use the scoped operator for a
reviewed live cutover.

The admission bound applies to live accepted connections, including
handshake, typed handler and response work. The bootstrap requests a kernel
backlog of the same size. The operating system manages that pending TCP queue,
and a TCP connection can complete before the bootstrap accepts it. Each
accepted connection gets a 2.5-second deadline, including process startup.
The listener accepts successive connections, with one HTTP request and one
close-framed response per TLS connection. The per-request head, reply and BIO
limits are the same as for `serve_one`.

Resolving the stop promise seals admission, cancels active cooperative
requests and reaps their child processes before removing the executable
snapshot. An individual peer refusal, I/O reset, timeout or output refusal
releases its slot. A changed enrollment or unexpected helper control failure
stops the listener. One native process per accepted connection keeps TLS and
verification state isolated and adds process startup to the connection cost.
The executable hash is computed once per listener, and the listener owns
no browser scope.

## Rotate or revoke an approved enrollment

`Operator.with_operator` verifies one executable snapshot and takes an immutable
list of up to sixteen approved generations. Each approval names a positive
sequence, its own owner-only credential directory, and two lowercase SHA-256
pins. Use the SHA-256 of the four concatenated raw certificate digests in this
order for `certificate_sha256`. Compute each inner digest from the canonical
DER certificate bytes.

1. `server.der`
2. `server-root.der`
3. `client.der`
4. `client-root.der`

Use the SHA-256 of the enrolled client's DER SubjectPublicKeyInfo for
`client_key_sha256`. A different certificate carrying an already approved
public key cannot form a distinct enrollment. Sequences, directories,
certificate seals, and enrolled client keys must each be distinct within
the approved roster. Preflight validates the real certificate chain and
server key and checks both pins before publication. Each connection loads
and verifies the exact published enrollment again.

Call `activate` for the initial sequence before opening `Operator.serve`.
A later activation preflights and publishes another approved higher
sequence on the same listener. Failed preflight leaves the old active
generation available. At most one candidate preflights at a time, and a
candidate rechecks the floor before publication. The operator fences dispatch
and output on the active
generation. Cutover cancels old cooperative handlers and terminates their
TLS children, and waits for cleanup before returning success. An old TLS
connection with an incomplete HTTP request also loses its connection.

`revoke ~through` raises the inclusive floor, closes admission for
affected generations and waits for their cleanup. With no active enrollment,
the listener closes new accepted sockets before TLS. A higher approved
generation can restore service on the same socket. Cancellation cannot
recall bytes already authorized for delivery or effects the application has
committed. Management uses the operator's Eio scheduler thread. A route in
that operator's request scope cannot manage its own enrollment. A peer cleanup
failure seals the operator. Later management calls cannot confirm clean
withdrawal or activate another generation, and scope completion reports
`Cleanup_failed`.

### Bind public routes to an enrollment

`Operator.serve` shares one public route registry across rotations. To change
the registry when the enrolled client changes, call `Operator.serve_enrolled`
after the initial activation. For a roster with two generations, admit each
registry with `public_routes` and pass both bindings from the trusted bootstrap.

```ocaml
let serve_clients operator ~primary ~replacement ~primary_routes
    ~replacement_routes ~stop ~on_listening =
  Framework_http_pq_bootstrap.Operator.serve_enrolled operator
    [primary, primary_routes; replacement, replacement_routes]
    ~max_connections:2 ~stop ~on_listening
```

Supply each approved generation exactly once in any order. The sequence,
credential directory, certificate seal and client key pin must all match.
An incomplete or different roster returns `Invalid_roster` before binding.
Only one generation is active at a time. The connection uses that generation
for both the helper and the registry. Dispatch requires an authenticated
request from the helper and a still-active generation. Request headers cannot
select another registry. A failed activation leaves the current routes in place.

This development and test listener accepts public GET and HEAD routes only.
Enrollment grants no account session or browser authority. Keep private
forms off this listener.

### External floor

`Operator.with_operator` stores its high-water and revocation floor only in memory.
The reviewed startup boundary requires a trusted, externally supplied
`revoked_through` value. Startup refuses an absent floor. Use zero for a new
deployment with no retired generations. To protect restart across a crash,
durably advance the trusted floor for the generations you intend to retire
before an activation or revocation. A failed activation can then require
recovery with another approved higher generation after restart. Preserve
approval history when extending the roster and keep retired client keys out
of new approvals. A sequence floor only rejects sequences and cannot
authenticate a replacement roster. Deployment-wide certificate withdrawal
requires corresponding controls at other accepting endpoints.

### Retained floor on one host

`Operator.with_retained_operator` is an opt-in development and test scope.
It uses the same verified helper, public read routes and loopback listener.
Production and unset environments remain refused. A generation at or below
the retained floor cannot activate, even on a fresh process.

1. Choose a dedicated private directory outside application backups,
   credentials and helper snapshots. Use trusted ancestors and a local
   filesystem. Assign this ingress a stable independent identifier of
   64 lowercase hexadecimal characters. Keep the current retirement
   checkpoint in separate operator custody.
2. Build a descriptor with `Operator.retained_floor ~directory ~authority ~minimum`.
   The minimum is the independently trusted inclusive lower bound. Zero
   applies only where the authority has no prior retirements.
3. For a **new** authority, `Operator.initial_floor_record floor ~dns_name ~approved`
   returns the initial bytes. An authorized operator must provision them
   exactly once in a new `revocations-v1` regular file, mode 0600, under
   the effective user. Startup never creates, resets or repairs this file.
   The record binds the authority, DNS name and ordered list of sequences,
   certificate seals and client key pins. Reordering the list is harmless.
   Adding or replacing an approval requires a separately reviewed migration
   preserving the retirement checkpoint and key history.
4. Pass `~floor` instead of `~revoked_through` to the retained scope.
   Use the existing activation, serve and revocation calls inside it.
   Activating sequence N durably retires through N minus one after the
   candidate passes preflight. Revoking through N durably retires N too.
   Each advance appends one record, syncs and reads it back before the
   operation can succeed. Older or equal requests never lower the floor.

The journal is bounded to 64 KiB. The scope rechecks file identity, contents
and custody during management changes. It holds an exclusive advisory
record lock and allows only one retained scope per process. Keep the file
exclusive to this operator. On Linux, [closing another descriptor for the
same file can release process locks](https://man7.org/linux/man-pages/man2/fcntl_locking.2.html).
The file and its parent are [synced separately](https://man7.org/linux/man-pages/man2/fsync.2.html)
at startup. Control-plane disk operations are synchronous on the operator
thread. They can delay concurrent requests on a slow device. There is no
journal I/O on the request path.

**Recovery.** A busy authority refuses a competing operator. Missing,
damaged, mismatched or stale state refuses startup. If a running operator
reports `Floor_unconfirmed`, it retires all peers and refuses further
management. Treat the last write as uncertain. Keep admission closed,
inspect a trusted copy, reconcile against the independent retirement
checkpoint and obtain approval before recovery. Never truncate, silently
fall back to the in-memory API or retry an uncertain write.

The SHA-256 chain detects damaged or reordered records. A valid older
prefix may still verify. Protect the operator identity and use an
independent minimum after any restore, rollback or suspected tampering.
The journal cannot defend against a compromised writer, a rollback of both
sources of state or revocation at a different accepting endpoint.

## Verify the package

Use the pinned switch and qualified OpenSSL prefix. The acceptance script
stages the prerequisite packages, builds and installs only the optional
transport against those prerequisites, and runs external native and bytecode
consumers on owned loopback.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/http_pq/check_installed.py \
  --openssl-prefix /absolute/path/to/pinned/openssl --profile release --jobs 1
```

Installed tests cover the native build digests, opaque configuration and
registry types, and ordinary compile-policy refusal of direct and aliased
bootstrap access in both modes. The bytecode consumer exercises mutual TLS,
typed response delivery, peer and Host refusal, and cleanup on cancellation.
The full native matrix covers the signed DNS identity,
PQ negotiation, framing and response budgets, malformed input, private
materials, missing or mismatched executable, and helper cleanup on handler
cancellation. The external native listener test also covers successive clients,
concurrent admission, independent slow peers, executable snapshot continuity,
an active stop and same-port rebind. The external bytecode listener
accepts successive clients and releases an active request at stop.
The native operator fixture exercises authenticated cutover, failed candidate
preflight, active revocation, certificate reissuance with a reused client key,
and restart with the supplied floor. An injected child release failure
qualifies the sticky cleanup result. Native and bytecode consumers verify
foreign scheduler rejection and rotate and revoke live enrolled peers.

The concurrency fixture holds a candidate after its real enrollment helper
succeeds. Revoking through the candidate's sequence prevents publication.
Cancelling activation during warmup leaves the old peer active. Once the new
generation has been published, cancelling the caller waits for old-peer cleanup
and leaves the new generation active. Each scenario checks which credential
can complete a subsequent request on the same port.
[Installed acceptance](../test/http_pq/check_installed.py)

The installed bytecode startup watchdog observes the private helper copy until
it becomes executable after digest verification. It allows six seconds without
copy progress, eight seconds for a status after verification, and at most 24
seconds overall. These are fixture limits. The normal transport and handler
deadlines still apply. The wrong-DNS probe must report zero handler calls and
credential refusal without readiness on a reserved loopback port. The same
port and a valid enrollment must report bind refusal. Pausing an owned bytecode
probe during snapshot copying crossed the previous 12-second deadline and
still produced the correct refusal. Earlier timeouts lacked phase diagnostics,
so their cause remains unknown.

## Boundary for a protected HTTPS profile

Browser dispatch requires the same [listener identity](../lib/http/browser_origin.mli)
on the request and its reply scope. Only the IPv4 loopback HTTP listener
currently supplies one. A second bind at the same address has a different
identity. Unbound input, a connected peer alone and a render-only reply
scope all fail before the account frame opens. Ingress checks the binding
again when lending input fields. POST also needs the exact Origin.

The account reader and writer share the profile's two reserved cookie
names. A cookie from the other profile invalidates the pair. The protected
writer is exercised in isolation, without admitting a browser request.
The public PQ reader still supplies no browser origin.

A future transport can mint a private HTTPS origin witness only after
verified TLS and exact HTTP authority admission. Trusted browser bootstrap
would use that witness to open the existing protected reply scope and pass
inputs to account admission. The existing session, CSRF and same-origin checks
would still decide account authority. Configuration and forwarded headers
would supply no substitute for the HTTPS origin witness.

That extension needs wire evidence for the Secure cookie attributes and
exact HTTPS origin, plus a browser capable of establishing the same pinned
transport profile. Account tests must cover stale credentials, replay and
cross-origin refusal, with a mutation sentinel. The bounded local listener
still needs deployment qualification with independent hosts, certificate
lifecycle and production operations.
