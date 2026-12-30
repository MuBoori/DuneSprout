# PostgreSQL route rate limits

The optional `framework-rate-limit` package binds a named fixed-window policy to
an exact public GET in reviewed composition. It charges the accepted
connection's direct IPv4 peer across listener processes sharing one PostgreSQL
database. The key uses the four address bytes in canonical lowercase
hexadecimal. Source ports and forwarded client headers play no part. This
profile is qualified for the development loopback listener. A proxy would be
the direct peer. General identity extraction, IPv6,
and production proxy admission have separate requirements.

Declare the policy with `Framework_rate_limit.policy`. Set an integer window
of 1 to 3,600 seconds and a per-peer quota of 1 to 1,000,000 requests per window.
The boundaries are aligned to the epoch using a checked PostgreSQL clock.
Routes using the same named policy share its peer counter.
A request can consume the last allowance before a boundary and another
allowance just after it. Route and inspection manifests report the policy,
key kind, backend and refusal statuses. Existing applications keep their
previous route and inspection schema versions. The declaration alone has no
database effects. [Example](../examples/public_rate_limit/main.ml) ·
[Discovery](discovery.md)

Generate reviewed migration actions with `Framework_rate_limit.schema`.
Register up to 32 distinct policies and declare 1 to 1,000 aggregate peer
buckets across them. A unique bounded slot enforces the storage limit.
Each transaction locks the shared gate, checks the stored declaration against
the compiled policy, prunes at most 16 expired buckets and checks the time again
before committing. If a transaction crosses a window boundary during the
reservation, it fails closed. Requests using an already allocated slot can
continue even when all slots are occupied. New peers or policies wait for
eligible expired slots or receive a fixed 503 if no slot is available.

Run the example's `migrate` command with a separate private migration URI.
Create the dedicated `framework_public_limiter` login, grant it CONNECT on the
intended database and apply the supplied grants as the migration owner. The
example's `serve` command reads the private runtime URI from
`FRAMEWORK_PUBLIC_LIMIT_DATABASE_URL`. Supply only runtime credentials to
that listener. A handler receives neither the database pool nor the peer key.
The framework compiler policy reserves limiter composition for reviewed
modules. [Runtime grants](../config/postgresql/public-rate-limit-grants.sql)

A confirmed charge is required to invoke a handler. Quota exhaustion returns
a fixed 429 with `Retry-After` rounded up to a whole second. A database failure,
capacity refusal, declaration mismatch or uncertain commit returns a fixed 503
without `Retry-After`. A lost acknowledgment can leave a durable charge.
Admission is never replayed automatically. The handler's own effects occur
after that transaction, and subsequent failures or cancellation can leave the
charge in place. Both denial replies use `Cache-Control: no-store`.

Run `dune build @test/public_rate_limit/runtest` through the pinned switch.
It exercises two real loopback listeners on an owned PostgreSQL cluster and
checks published declarations, spoofed forwarding inputs, shared quotas,
expiry, capacity, role removal and a lost admission acknowledgment.

The optional one-shot PQ listener supplies the connected IPv4 peer after
mutual authentication. The peer can authorize quota accounting independently
of browser origin. On a disposable PostgreSQL cluster,
`dune build @test/pq_rate_limit/qualification` exercises a one-request
quota across two fresh listener processes and verifies the stored bucket.
The same gate exercises a persistent loopback listener. Separate authenticated
connections share one quota even when they send different forwarding headers.
A stalled handshake leaves capacity for another connection. Rejected TLS or
Host checks leave the bucket untouched. Cancellation after handler entry
preserves the committed charge, and the next request receives 429.

## Verified account limits for protected reads

Trusted application composition can opt the owner-notes GET into account
admission. Create a policy with `Framework_rate_limit.Account.policy` and
bind it to the dedicated limiter store using
`Account_service.Recipient.read_admission ~policy (Framework_rate_limit.Account.admit store)`.
Pass the resulting admission to `Owner_notes_browser.routes_with_read_admission`.
As with the existing route, bind the account and owner-notes services through
their reviewed roles. The limiter wiring does not give a controller a store
or an account key. The protected route and its existing policy are unchanged
when using `Owner_notes_browser.routes`.

Provision `framework_account_limiter` separately and use
`Framework_rate_limit.Account.schema` to generate reviewed migration actions
for the account gate, policy declarations and bounded buckets. Apply the
[account limiter grants](../config/postgresql/account-rate-limit-grants.sql)
after migration. Configure the private socket URI with the dedicated login
and open it with `Framework_rate_limit.Account.with_postgres`. It has no
reads or writes on account, session, or owner-notes tables. The peer limit
tables, login, grants and compiled policy remain separate. Explicitly use
`fsync=on` and a synchronous commit setting that waits for local WAL flush
when charges must survive a PostgreSQL crash. A confirmed commit follows the
database's configured durability.

Only the active, verified account grant on the request fiber supplies its
database binding and positive bigint key. The limiter URI must use the same
configured private socket directory, effective port and database name as the
account service, with its own dedicated login. Another database or socket
path returns 503 before reserving quota or reading notes. A stale, malformed,
or unverified cookie pair cannot select a bucket. Headers, query values, direct
peer and the request's claimed account identity never participate. A confirmed
charge is required before looking up notes or rendering the protected form.
The subsequent repository read performs its own authorization and session
checks. Quota denial
is 429 with checked `Retry-After`. Missing, full, or unavailable storage and
uncertain commit return 503 without a retry hint or account key. A charge may
already be stored when a commit acknowledgment is lost.

Inspect v27 and routes v14 publish `verified_account` as the key kind on the
protected GET. Existing peer-only and ordinary applications retain their
older schema versions. The account profile applies only after authentication
and does not replace login throttling. Production ingress qualification
remains separate.

Use `dune build @test/account_rate_limit/runtest` to check the loopback fixture
or run `python3 -B test/account_rate_limit/check_installed.py --profile release`
through the pinned switch with owned PostgreSQL binaries. These gates use
authenticated requests to native and bytecode listener processes sharing
one PostgreSQL store. They exercise quota, spoofed
identity, bounded capacity, expiry, storage refusal and lost acknowledgment.
The installed probe builds the owner-notes extension from staged framework
packages and checks that ordinary application compilation policy refuses the
composition authority.

## Verified tenant limits for shared notes

The optional `framework-kit.shared_tenant_notes` example registers
`GET /account/tenant-notes/{tenant}` through the existing shared-account
repository. Register the shared tenant authority once and add the example's
`Shared_tenant_notes.actions` in a reviewed migration. Apply the shared
tenant role provisioning and the example's SELECT-only grants under the migration
owner, then bind the data and issuer pools through `Shared_tenant_notes.bind`.
[Shared-account tenant roles and membership](tenant-postgresql.md#one-shared-data-login-for-verified-account-members)

Use `Framework_rate_limit.Tenant.policy` and `Tenant.schema` to provision the
separate tenant limiter tables. Create the `framework_tenant_limiter` login,
grant it CONNECT to the intended database and apply the
[tenant quota grants](../config/postgresql/tenant-rate-limit-grants.sql).
Open its private URI with `Tenant.with_postgres`. Compose
`Account_service.Shared_tenant.read_admission ~policy (Framework_rate_limit.Tenant.admit store)`
with `Shared_tenant_notes.routes_with_read_admission`. The ordinary
`Shared_tenant_notes.routes` entry point keeps its existing membership and row
policy checks with no quota. Account, peer and tenant limiter roles and tables
are independent.

The canonical numeric path segment selects a requested tenant. The scoped
membership grant supplies the actual quota identity only after verifying the
account, membership, registered relation and row-policy shape. The key is
the provisioned deployment UUID and the authorized positive local tenant
ID. Hosts, forwarding headers, session cookie strings, role OIDs and
account IDs do not select the bucket. Users with membership in the same
tenant share it. Distinct deployment UUIDs give independent counters even
when local IDs match. For a separately operated clone or restore, provision
its own UUID and reviewed role bindings before serving traffic. Copies left
under the same UUID deliberately share the quota namespace. An ordinary
application cannot construct the key. A retained identity refuses outside
the owning fiber and live tenant callback.

The charge runs after the existing membership locks and relation pin
and before the query returning a note. The typed limiter starts on a
separate pool. Its commit holds only limiter-table locks, and its
tables do not refer to tenant or account tables. Thus even on a colocated
database the application takes account and membership locks before the quota
gate, with no opposite acquisition path. Those authorization locks are
held while waiting for the bounded limiter operation. A denial can still
commit the ordinary authorized session accounting. An uncertain limiter
commit can retain a charge without publishing any note. Durability across
crashes requires the same PostgreSQL fsync and synchronous local WAL flush
settings as the account limiter.

Inspect v28 and routes v15 declare the protected numeric route and
`verified_tenant` key without publishing the namespace or bucket IDs. The
owned test runs two independent shared-account databases with equal local
IDs and one quota store colocated with the first authority. It also verifies
membership refusal and revocation, same-tenant sharing by distinct accounts,
spoofed identities, concurrent quota-gate waits, accurate `Retry-After`,
expiry and fail-closed storage refusal. Run
`dune build @test/tenant_rate_limit/runtest` or
`python3 -B test/tenant_rate_limit/check_installed.py --profile release`
through the pinned switch with owned PostgreSQL binaries.
