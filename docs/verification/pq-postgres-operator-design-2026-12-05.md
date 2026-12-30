# PostgreSQL operator trust generations

On December 5, 2026 the optional `framework-db-pq.operator` package ran authenticated queries against an owned PostgreSQL 19.0 server, rotated both the server trust anchor and the client key, and retired its old sessions. Its authority is supplied by reviewed deployment bootstrap. A plain `Framework_db.Postgres.Config.runtime` continues to accept private Unix sockets. No implicit environment setting, database URI, resolver or alternate endpoint activates the connector.

## Provisioning

Each private bundle binds a positive 63-bit sequence number, one canonical numeric unicast IPv4 address and TCP port, one exact lowercase DNS SAN, one PostgreSQL role and database, one client subject CN, separate ML-DSA-65 authority keys, a client leaf, and its DER PKCS#8 key. The operator authenticates the bundle's SHA-384 and sequence through its own deployment control plane. The socket parent and provisioning account are trusted. Install the package's helper in an administrator- or deployment-owned executable path whose ancestor directories cannot be replaced by another principal. Dedicated deployment accounts and restrictive ACLs are prerequisites. A hostile process controlling that account can also read its credential.

The installed offline packer takes private 0600 files. Before opening the output it checks the exact bundle framing, server anchor, client chain, client subject and matching private key using the same pinned native verifier as activation. Invalid credentials, including an RSA anchor or private key, yield a fixed diagnostic and leave the requested output absent. It creates a new file in a private directory with exclusive creation and prints only its approval digest. If writing the digest fails after publication, exit 3 leaves the completed file in place. Repack the same reviewed inputs under a fresh private filename and compare the two files before approving the recovered digest. Changing the target, port, identity, key or any other field changes the digest. The deployment authority must validate the expected identity and distribute the approved digest independently of the bundle.

```sh
framework-pq-pack-generation --sequence 17 \
  --address 192.0.2.23 --port 5432 --dns primary.db.example \
  --role app_reader --database app --client-cn app-reader \
  --server-ca server-ca.der --client-ca client-ca.der \
  --client-cert reader.der --client-key reader.pk8 --output /private/runtime/reader.bundle
```

At startup, reviewed OCaml bootstrap supplies the absolute installed helper, a canonical private socket parent, the expected role and database, and an inclusive sequence floor to `Framework_db_pq_operator.with_operator`. It mints a candidate with `generation ~sequence ~bundle ~sha384` and submits it with `activate`. Only the narrower `connector` and `use` go to reviewed repositories. Original callback results and helper shutdown status are reported separately. The stock driver receives a private Unix socket URI with a fixed startup identity.

The supervisor caps import at 132,096 bytes, checks link count, file ownership, permissions, framing and the independent approval, and validates both anchors, client path, subject and key correspondence before opening its private listener. After import, forked children use the in-memory snapshot. Each connection checks the actual socket address and port and freshly validates the complete presented and selected paths, DNS SAN, negotiated TLS 1.3 MLKEM768, ML-DSA-65, AES-256-GCM, PostgreSQL ALPN and the server Finished before releasing client proof. The package links the explicitly provisioned OpenSSL 3.5.10 static client archives. Compilation requires no-deprecated and no-engine headers. The client's RSA algorithms are excluded by the explicit profile and full path policy.

The certified server must separately deploy and qualify its certificate-only HBA, exact DN-to-role/database mapping, full-client-chain policy and the minimally privileged SQL grants. The disposable stock PG19 fixture loads the server guard from the earlier verification. A remote server's AuthenticationOk alone cannot attest to its operator's configuration. This package does not provision a server or install a server preload extension.

## Rotation and withdrawal

One manager admits at most two live generations. Its Eio fibers can share the connector on the originating scheduler thread. An offloaded system thread receives `Closed` on use and `Unavailable` on management operations before any pool access or revocation change. Each generation allows two relay workers, two pool connections, and two waiting checkouts. A newly authenticated checkout completes before the manager switches admissions on its Eio domain. Candidate failure preserves the active generation. New operations use the new pool immediately after the cutover. Admitted old operations may finish during a five-second grace period. The helper disallows independent CancelRequest connections and retains its 60-second authenticated connection lifetime. Closure during a transaction uses the existing driver's commit-certainty rules. No operation is retried by the manager.

`revoke ~through:n` synchronously retires affected helpers and pools and advances the inclusive sequence floor. A parked caller may still run OCaml code, while further work on its closed database lease fails. Recovery after process restart requires the operator to supply a durable floor, including any sequences it retired or revoked. The manager keeps its high-water mark in memory. Deployment-wide credential withdrawal additionally requires certificate revocation on every accepting server and retirement of existing authorized sessions. Rotating a live generation does not by itself revoke a credential elsewhere.

## Independent observations

The PG19 test held a generation-one session, replaced its bundle file, and opened a second generation-one connection that still presented the original serial. Both a wrong trust anchor and a mismatched candidate key failed to activate. It reloaded the server certificate and root, authenticated generation two, and observed both live client serials through a separate administration socket. The held old session completed; new work saw only the new serial. The same old certificate successfully authenticated under the new server root before PostgreSQL loaded its signed CRL and was subsequently rejected with a certificate-revoked server diagnostic. Explicit withdrawal removed all matching backends while the application fiber held a lease. A separate rotation kept the old fiber parked beyond five seconds and confirmed only the new session remained.

Run the focused controls serially from the checkout, with `FRAMEWORK_OPENSSL_PREFIX` pointing to the qualified client archives and the pinned project switch active. The PG19 server binaries and server-side OpenSSL build are described in the earlier [certificate verification](pq-postgres-mutual-2026-12-05.md).

```sh
dune build --root . --profile release framework-db-pq.install test/pq_postgres/generation_probe.exe
python3 -B test/pq_postgres/generation_qualify.py --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX"
python3 -B test/pq_postgres/driver_qualify.py \
  --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL" \
  --eio-probe _build/default/test/pq_postgres/driver_probe.exe \
  --generation-probe _build/default/test/pq_postgres/generation_probe.exe \
  --operator-helper _build/default/lib/db_pq/native/framework-pq-transport-helper
python3 -B test/pq_postgres/check_operator_install.py --profile dev
python3 -B test/pq_postgres/check_operator_install.py --profile release
```

Live PostgreSQL evidence used a loopback IPv4 endpoint on Darwin. The unchanged kernel peer credential algorithm has separate Linux evidence. A deployment targeting a different platform, server configuration or network requires its own operator acceptance. The framework's private-socket default and normal package dependency closure continue to work independently of this optional package.

## Installed read routing

Create a separate operator for each server. Give each operator an independently approved trust bundle, a dedicated PostgreSQL login with only the required read grants, and its own persistent revocation floor. Pass the connectors to `read_router ~primary ~standby`. Both must be open on the current Eio domain, name the same database, and use different roles. Bootstrap retains rotation and revocation authority. Repositories can consume just the typed `Postgres.Read_router.t`.

Each operation selects one connector, holds its active generation through the transaction and checks PostgreSQL recovery status before its query. A generation change affects subsequent admissions. A failed warmup preserves the old generation. Revoking one endpoint leaves the other available according to the caller's explicit consistency mode. Verify the physical replication relationship and required grants before deployment.

The installed fixture uses the installed helper and packer, separate server and client authorities, and a throwaway physical standby. It compares the standby replay LSN with the primary's flushed commit position while replay is paused, then confirms catch-up. The application observes read-only transactions under each expected login. The fixture also checks crossed credentials and network targets, warmup rejection, changed live certificate serials after each rotation, independent revocation, authorization denial, endpoint loss, and refusal of a promoted standby before its application query. The staged routing fixture independently tests loss of the read-only commit acknowledgement. The installed fixture also syncs its deployment-owned floor before revoking an active generation and restarting the operator. The replacement process refuses the formerly valid bundle before PostgreSQL logs a connection and accepts a higher generation with a different live certificate serial.

To exercise the installed router, run the installed controls above with the PG19 toolchain paths:

```sh
python3 -B test/pq_postgres/check_operator_install.py --profile release \
  --pg-bindir "$PG19_BIN" --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$PG19_SERVER_OPENSSL"
```
