# Local account sign-in and sign-out

After a database restore, a snapshot can bring back sessions revoked
after the backup. Review the [offline recovery drill](verification/restore-drill.md#offline-session-reconciliation)
for the preprovisioned starter before starting any listener or worker.

The default stack includes the separately packaged `framework-auth` service. The demo enables it only with `serve --accounts` in `development` or `test` and a dedicated `FRAMEWORK_ACCOUNTS_DATABASE_URL`. Two processes may share one private Unix-socket PostgreSQL database. Each serving domain owns its token and password runtimes and its PostgreSQL pool. The ordinary controller receives only an opaque response ticket for its current request.

The HTTP listener binds request and reply to the same [origin](http-pq.md#boundary-for-a-protected-https-profile).
Account code can read only `fw-dev-session` and `fw-dev-csrf` here. Either
`__Host-fw-session` or `__Host-fw-csrf` in the Cookie header causes a denial,
including alongside a valid development pair. Forwarded headers cannot
change this profile. A new listener identity does not invalidate sessions
in a shared database. The check applies to requests within the server.

| Request | Local behavior |
| --- | --- |
| GET `/login` | A cookie-free request may allocate one anonymous session. The empty 303 sets two cookies and redirects to a clean GET `/login`. A valid anonymous pair redisplays the form. A valid authenticated pair redirects to `/account`. |
| POST `/login` | Validates the bound Origin, anonymous pair and hidden field. Independently reserves login admission, verifies the preprovisioned password, then rotates both credentials and redirects to `/account` after confirmation. |
| GET `/account` | Validates the authenticated pair, account generation and session deadlines, updates idle expiry and returns a fixed logout form. |
| POST `/logout` | Validates the exact Origin, authenticated pair and hidden field, deletes that session, and returns a 303 with both cookies expired. The following cookie-free GET may issue a fresh anonymous pair. |

Loopback cookies are host-only `fw-dev-session` and `fw-dev-csrf`, both HttpOnly, SameSite=Lax, Path=/. Ports on the same host share this cookie namespace. All intended replicas belong to one trust domain. While the disposable profile holds these cookies, use it only with trusted services on that numeric host. Another service on the host can receive both HttpOnly values in its incoming request headers when the profile visits its port. Exact-Origin POST checks govern which submissions the account listener accepts. Cookie confidentiality across services requires a separate host or another deployment boundary that isolates their cookies. The listener separately validates the exact numeric loopback authority and requires one matching bound Origin on either POST. Forms send the companion token only in the single hidden `_token` control on a clean URL with `Referrer-Policy: same-origin` and CSP `form-action 'self'`. Redirects and denials use `no-referrer`. Classified responses are `no-store`.

The first allocation and login attempt have distinct PostgreSQL admission policies. The 60-second windows allow 120 global and 20 peer allocations, and 60 global, 12 peer and 5 canonical-email login attempts. Anonymous sessions have 10-minute idle and 30-minute absolute lifetimes. Authenticated sessions have 15-minute idle and 8-hour absolute lifetimes. The cap is 256 physically retained rows across both kinds, including expired rows. A new allocation can clean up one expired candidate. Resource exhaustion can deny admission. The protected stock `/private` declaration continues to deny access.

Concurrent authenticated home reads and logout recheck the account generation and lock the session. An intervening home read can advance the session revision, observation time and idle deadline. The locked row must retain the verified session identity, both token digests, account binding, opening time and absolute deadline. A newer revision must have a strictly later observation and the expected idle deadline, capped at the absolute deadline. Both the originally verified row and the locked row must still be live at the final database time.

Home reads in the same database millisecond share the locked revision. A later touch increments the revision once. Logout deletes the locked revision and decrements occupancy in the same transaction. A missing session or incompatible change denies the request.

## Serving domains and account capacity

The demo accepts `serve --http-domains N` in development and test. The default is one serving domain. Counts from two through four start one coordinator and N serving domains behind the same loopback address. Each account worker also owns two crypto executor domains, so a four-worker account listener configures 13 domains in total. Plain routes, account v1, mixed-password reads, promotion and recent-password routes support the option. Promotion and recent-password routes retain their dedicated role checks. Enabling notices with accounts requires one domain.

The demo splits its four account connections and eight waiting checkouts by worker index. For three workers the connection limits are 2, 1 and 1, and the waiting limits are 3, 3 and 2. For four workers each gets one connection and two waiters. A busy worker can time out or reject a checkout while another worker has unused capacity. The listener shares one 32-connection HTTP limit across account workers.

All account workers in one listener share one active password operation plus two waiting, and one active token operation plus eight waiting. A password derivation uses a 64 MiB native workspace. Shutdown waits for accepted native work and cleanup before releasing the worker resources. Each connection stays with one worker through its keep-alive requests. A later connection may use another worker, which imports the cookie values into its own runtime. Session rotation, logout, revocation and admission quotas use the common PostgreSQL state.

The generated authenticated starter and its preprovisioned frontend variant also accept counts 1–4, with separate limits for the owner-notes binding. Generated registration and recovery profiles require one domain. At N > 1, account serving configures N serving domains, one coordinator and 2N executor domains, for 7, 10 or 13 configured domains at counts 2, 3 or 4. The default CLI uses its main serving domain and two executors. Idle executors and local crypto contexts increase the process footprint even while the shared cap permits only one active password workspace. The kernel may report additional runtime or library threads. [Supported matrix, observed RSS and password latency](verification/http-multicore-2026-12-05.md)


## Run a disposable demonstration

Build the executable and uninstalled preprovisioning fixture from this checkout.

```sh
opam exec --root .opam-root --switch . -- dune build examples/demo/main.exe test/account_login_setup.exe
PG_BINDIR="$PWD/.postgres/install/bin" python3 -B test/with_postgres.py /bin/sh
```

The harness gives the shell its own Unix socket and separate migration, notes, account runtime, setup and administrator roles. It removes the cluster when its child exits. Use an existing supported binaries directory as `PG_BINDIR` when the workspace-local installation is absent. The automation harness bounds its child to 180 seconds.

Inside that shell, confirm the compiled migration history and apply the fixture migrations.

```sh
_build/default/examples/demo/main.exe inspect --json
_build/default/examples/demo/main.exe migrate --pretend --json
_build/default/examples/demo/main.exe migrate --json
```

Apply the [account-runtime and account-setup grants](../config/postgresql/account-grants.sql) as the migration owner on this fixture socket. This is also the point to verify effective roles, ownership, column grants and PUBLIC. Keep old notes default grants off the new credential tables. Preserve applied migration source and checksums, and register any later change under a new migration version. [PostgreSQL grants and migration workflow](postgresql.md).

From the same shell, with the fixture setup role, preprovision one email and a disposable password.

```sh
python3 -c 'import getpass, sys, warnings; warnings.simplefilter("error", getpass.GetPassWarning); sys.stdout.buffer.write(getpass.getpass().encode("utf-8"))' |
  FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL="$FRAMEWORK_TEST_SETUP_URI" \
  _build/default/test/account_login_setup.exe 'First.Account@example.test'
```

Setup reads exact bytes from descriptor 0. Supply passwords by a private descriptor or no-echo prompt. Keep passwords, bearer values, request contents and database URLs out of terminal history, logs, source and inspection output.

Start both replicas while the harness shell is active.

```sh
export FRAMEWORK_ACCOUNTS_DATABASE_URL="$FRAMEWORK_TEST_ACCOUNT_URI"
_build/default/examples/demo/main.exe serve --accounts --port 0 &
account_a=$!
_build/default/examples/demo/main.exe serve --accounts --port 0 &
account_b=$!
trap 'kill "$account_a" "$account_b" 2>/dev/null; wait "$account_a" "$account_b" 2>/dev/null' 0
trap 'exit 0' INT TERM
wait
```

Read the reported ports from the two `LISTENING` lines. In a fresh isolated browser profile visit the first numeric loopback origin at `/login` and submit the preprovisioned credentials. Read `/account` on the second port, then return to the first port's `/account` to submit logout. Terminate the fixture shell/processes when done. The harness drops the database.

Plain `serve` keeps the same declaration catalog and starts without account services. Offline `inspect` and `routes` likewise project declarations without opening the account database. The development listener is local HTTP, and private Unix sockets are the available PostgreSQL transport under the default post-quantum/no-RSA requirement. Production web and database TCP transport require further qualification. [Offline discovery](discovery.md) · [Cryptography](cryptography.md).

## Reconcile a provisioning outcome

A confirmed setup prints `Provisioned account` and exits 0. A duplicate
prints `Account already exists` and exits 4. If PostgreSQL may have committed
but its acknowledgment is lost, the operator prints `Account setup outcome
unknown` on stderr and exits 4 with a request for fresh inspection. The
diagnostic contains no identifiers or credentials.

Use a fresh independently authorized connection to the same configured
database. Use a role authorized to read the account's current state and bind
the canonical lowercase email from the authorized request as a private
parameter. This query returns only two booleans:

```sql
SELECT count(*) = 1 AS present,
       coalesce(bool_or(active), false) AS active
FROM public.fw_accounts
WHERE email_key = $1;
```

Keep the address, passwords, verifiers, session values and database URLs out of
logs, terminal history and shared output. Presence describes current state and
cannot attribute creation to the interrupted request. If the account is absent,
confirm the target and check for overlapping operator activity before authorizing
another provisioning attempt. The setup command never automatically retries
an uncertain commit.

## Recover current session state

Confirm sign-out from the successful logout response (303 to `/login` with both cookies expired). A definite 403 means the request was denied. Load a fresh `/account` page and explicitly submit its logout form if still signed in.

A failed or interrupted response can leave a committed database effect without delivered credentials. A genuine commit-unknown result is a separate case and never produces an issue or clear receipt. Neither case runs automatic mutation retry, refunds admission or exports credentials again.

An authorized operator can stop participating writers for maintenance, compare the session gate's physical counter to all retained rows, and check whether a presently identifiable session is usable, expired, revoked or absent. Use database time and the row's account binding, active flag, generation and deadlines. An expired or revoked row can still count as retained. Reconcile a discrepant occupancy counter under exclusive maintenance before reopening. Keep bearer values out of maintenance logs and queries generated for support. The current-state projection cannot attribute absence to a particular request. An observed logout and a later expiry cleanup can both leave count 0 with the relevant row absent. After the check, the user can clear stale site data or start a fresh isolated profile and navigate to a clean `/login` to initiate a new action.

## Opt-in password rehash

The default listener, account setup, registration and password reset use the
fixed three-pass `fw-argon2id-v1` profile. The demo provides two explicit
account listener modes for a staged move to four-pass `fw-argon2id-v2`.

1. Roll out `framework-demo serve --accounts --account-passwords=mixed` to
   every listener sharing this account database. Use the ordinary private
   `FRAMEWORK_ACCOUNTS_DATABASE_URL` binding. Mixed listeners verify either
   approved profile and issue ordinary sessions without changing verifiers.
   Size every listener against the mixed-profile budget, including refused
   requests that reach password verification. [Resource measurements](verification/argon2-rehash-candidate.md#measured-on-apple-m1-pro)
2. Verify all account entry points for this database have a mixed reader,
   including fallback binaries and listeners outside the deployment being
   promoted. Provision a distinct private `framework_account_rehash` LOGIN
   with database `CONNECT` and no role memberships, ownership or DDL grants.
   Have the account migration owner install the reviewed
   [promotion grants and transition](../config/postgresql/account-rehash-grants.sql)
   on the target after the account migration. The separate operator action
   leaves the ordinary login grants and existing migration lineage intact.
3. Opt in selected listeners with
   `framework-demo serve --accounts --account-passwords=promote` and
   separately configure `FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL`.
   The promotion binding must name the dedicated login and the same database
   and private Unix socket as `FRAMEWORK_ACCOUNTS_DATABASE_URL`. All modes
   reserve the promotion login for this separate binding. A custom ordinary
   runtime login can still supply the primary binding. The promotion pool and
   database deadline limits match that primary account binding. Authenticated
   starters expose the same modes through `serve --account-passwords` and
   include `config/account-rehash-grants.sql` for the separate operator step.
   They default to v1, including with enrollment, recovery or the notes
   frontend enabled. Reviewed application bootstrap can adopt the same staged
   modes through `Account_bootstrap`.

The promotion login is trusted to attest password verification. It can read
account verifiers for sign-in and submit a canonical v2 replacement for an
eligible active v1 record through the restricted update view. PostgreSQL
compares the exact old row, constrains which columns change and permits one
transition per transaction. This role has credential-changing authority even
when used without the application, so isolate its credentials to the reviewed
promotion process. Keep passwords, verifier parameters and database connection
strings out of SQL diagnostics, application logs and support transcripts.

The listener prepares the replacement before acquiring the rotation
transaction. The locked account and anonymous session must still be current.
Promotion, the credential revision increment and session rotation commit
together. The account generation stays stable, so existing generation-bound
sessions remain valid. A revision-bound recovery request or cursor can become
stale and needs a fresh authorized request. A reset or deactivation committed
before the account lock invalidates the earlier verification. When the
credential revision has reached its maximum, a verified login can still
rotate its session with the existing verifier and revision. If two promotion
listeners verify the same credential snapshot, the second rotation sees the
changed revision and requires a fresh login. Failed and unconfirmed commits issue
no login cookies and the listener never retries a promotion automatically.
Use a fresh login with a mixed listener and reconcile only current authorized
state after interruption.

To pause promotion, redeploy promotion listeners in mixed mode and revoke their
view update access. Mixed listeners still verify credentials already written
as v2. A v1-only listener denies v2 sign-in. Keep a mixed-compatible rollback
binary available for that database. If a v1-only deployment is required again,
stop all promoters and use the separately authorized normal password recovery
or replacement workflow, which issues a fresh v1 verifier and applies its
usual session revocation. Existing v2 hashes cannot be converted into v1
hashes without a password. Ordinary setup and recovery can keep writing v1
during the mixed rollout. A later successful promotion can upgrade those
credentials again.

## Opt-in recent password confirmation

The demo can require a recent password for selected actions on an already
authenticated account. View the linked routes offline with
`framework-demo inspect --recent-password --json`. The default listener has no
recent-password routes and does not access confirmation data.

For a reviewed local deployment, provision a distinct private
`framework_account_recent` login with database `CONNECT`. Have the account
migration owner apply the separate [confirmation table and grants](../config/postgresql/account-recent-grants.sql).
Keep the ordinary account runtime setting in
`FRAMEWORK_ACCOUNTS_DATABASE_URL` and configure
`FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL` for the separate role on the same
database and private socket. Start
`framework-demo serve --accounts --recent-password` in development or test.
A mixed-reader listener can also use `--account-passwords=mixed`. The
password-promotion role and recent-password role stay separate. Startup
checks the dedicated role's receipt privileges without writing any rows.
If a required write grant is revoked after startup, a confirmation that
requires it fails without a redirect or new cookies.

Sign in and visit `/account/confirm-password` to confirm for
`/account/sign-in-email`, or `/account/confirm-session` to confirm for
`/account/session-expiry`. Each form requires the current account's password,
both signed-in cookies, the bound CSRF value and the exact request Origin.
Confirmation redirects to the linked action without changing the cookies or
touching the session's idle deadline. Both protected reads check the current
session, account generation, credential revision, registered purpose and
PostgreSQL time in the transaction that reads the value.

A confirmation lasts five minutes on its originating session. A new
confirmation replaces that session's previous purpose. Another session or
purpose needs its own confirmation. Logout and session cleanup remove the
record through the session foreign key. Session expiry denies the record even
while an expired session remains retained. A password reset or account
revocation that advances the account generation invalidates the old session
across listeners. A credential revision change also invalidates the
confirmation even when the session remains valid, including verifier
promotion. The normal account and session locks guard concurrent changes.
The receipt contains no password, verifier, bearer token or cookie value.

Reviewed applications register up to 16 distinctly named
`Account_service.Recent.Purpose` declarations with the bootstrap. Use the
same durable purpose names for the same actions across replicas. The
purpose-branded `Recent` grants reuse the scoped recipient work boundary and
check confirmation inside the same transaction as the protected operation.
The reviewed data role for such an operation needs the usual recipient
revalidation grants and read access to the confirmation table. The listener
role can attest a successful password check by writing the receipt. Keep its
credentials separate from ordinary accounts, reset, enrollment and data
roles. [Owned two-listener qualification](../test/test_account_recent.py)

## Verify

Use owned clusters and an existing Chrome or Chromium binary with Python's `websocket-client` for the explicit native gate. Set `FRAMEWORK_TEST_CHROME` if discovery does not find the intended binary. The fixture uses a new disposable browser profile and captures protocol values only in memory. Its output contains fixed outcome labels, statuses and owned endpoints. Use the commands below from the checkout root.


Before readiness, exit status 5 can report either `Account services unavailable`
or `Listener unavailable`. The account wire and browser fixtures classify
those fixed CLI diagnostics without echoing stderr. The same-source observer
also reports an allowlisted startup milestone from the current launch.
The owned wire gate checks a PostgreSQL login refusal, missing account
validation privilege, and an occupied loopback port. It verifies which
boundaries each process reached while preserving the existing teardown and
rebind checks.

```sh
opam exec --root .opam-root --switch . -- dune build @test/http_multicore_accounts/runtest @test/account_browser @test/account_transactions @test/account_wire @test/account_rehash @test/account_recent --force
opam exec --root .opam-root --switch . -- python3 -B test/test_account_install.py --profile dev
opam exec --root .opam-root --switch . -- python3 -B test/test_account_install.py --profile release
opam exec --root .opam-root --switch . -- python3 -B test/test_http_consumer.py --profile dev
opam exec --root .opam-root --switch . -- python3 -B test/test_http_consumer.py --profile release
```

The local slice covers preprovisioned login, logout, shared admission and session-backed forms. The optional generated authenticated profile adds private browser CRUD and the same local operator provisioning path. [Authenticated starter](application-skeleton.md#optional-authenticated-starter). Optional verification and reset are documented separately. MFA, general session middleware and production post-quantum transport remain open. [Qualification record](verification/account-login-2026-12-04.md).

## Opt-in two-domain account listener

A reviewed POSIX bootstrap can declare `Account_bootstrap.Paired.config`
with its private local runtime URI and aggregate database connection and
waiter limits. This mode requires exactly two token workers and two
current-profile password workers. The two listener domains each own one
worker of each kind. Configure up to 16 token waiters and four password
waiters for the pair, and reserve at least 131,072 KiB of aggregate Argon2
working memory. Each current password worker can hold 65,536 KiB. Runtime
memory, queued input, OpenSSL and allocator overhead add to process RSS.
A fixture checks the reservation against the pinned native password profile.

Call `Paired.prepare` before starting the listener and map its first and
second slots to the corresponding `Framework_http_bootstrap.Multicore`
contexts. Each factory calls `Paired.with_live` with its local environment
and domain manager, then builds and serves its own account routes inside
that callback. Odd connection and waiter remainders go to the first slot.
The two domains share PostgreSQL admission rows and session state through
their own pools. Keep the approved private database endpoint stable for
both factories. A claimed slot is consumed even when startup fails. A
fresh listener needs a fresh pair.

This composition enables preprovisioned current-profile login, session
rotation, CSRF verification and logout. The existing single-domain entry
points retain their defaults. Mixed password profiles, rehash, recent
confirmation and public deployment have separate qualification needs.
Run `dune build @test/account_domain_pools/runtest` through the pinned switch
to exercise owned PostgreSQL and POSIX loopback HTTP.
Run `dune build @test/account_domain_pools/browser` for the native Chrome
gate. It uses an owned browser profile and the same paired listener
fixture to verify form and cookie behavior, revoked sessions and graceful
pool drain.

## Opt-in sign-in flash

Run the example’s `inspect --json` command before choosing a migration or
listener operation. It reads the compiled application offline and reports the
optional migration checksum, route policies, CSRF rules and command effects.
The `preview` and `status` commands read the configured migration database.

The flash-enabled account composition records one `Signed_in` notice on the
authenticated successor in the same transaction as successful login rotation.
The notice contains a fixed code and an expiry. The browser renders the authored
status using its existing typed form. The store accepts no submitted text,
HTML, credentials or application identifiers as payloads.

`Account_browser.routes_with_login_flash` opts a reviewed application into
this behavior. The [account flash example](../examples/account_flash/main.ml)
uses the usual account routes, private PostgreSQL login and development/test
loopback transport. Start with the preprovisioned account schema. Use the
pinned switch to run the example's `preview` and `migrate` commands with the
migration login, then apply the separate grants as that owner. Start the
example with its `serve` command and only the account runtime credential. Its typed migration and grant file are also installed in
`share/framework-auth` for reviewed applications to register explicitly.
The default demo migration manifest and checksums are unchanged. Use the
extended manifest for migration operations while the flash migration is applied. Before
rolling back this extension, stop its opted-in listeners. Its `rollback`
command pins only the flash migration and removes its pending notices.
Use the example's `status --json` on a fresh connection when a migration
commit is uncertain. Its migration commands support `--help=plain` and the
standard `--json` result envelope.
[Migration](../database/migrations/m20261205030000_create_session_flash.ml) ·
[Grants](../config/postgresql/account-flash-grants.sql)

The first eligible, authenticated `GET /account` locks the live session
under the shared session gate and consumes the notice in its transaction.
Other account pages and ordinary recipient checks leave the notice pending.
Expiry is at most 30 seconds from rotation and cannot exceed the session
deadlines. The database time is checked again after flash storage work.
An eligible visit discards an expired notice without rendering it.
Logout and session removal delete the notice with the session. A fresh
anonymous session never inherits it.

A rolled-back rotation leaves the predecessor intact and creates no notice.
When a commit acknowledgement is uncertain, the browser receives no new
cookies or flash from that transaction. A later authorized read may observe
committed state. A consumed notice can be lost if its commit or HTTP response
is interrupted. The service does not replay the transaction or promise
delivery. Competing replicas can show the notice at most once.

Run `dune build @test/session_flash/runtest @test/session_flash/browser`
through the pinned switch for the owned PostgreSQL and native Chrome gates.
