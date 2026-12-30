# Verified local registration

The optional registration store keeps a pending address separate from account credentials. Starting registration stores a purpose-bound digest and encrypted verification mail job together. A pending row has no password. The mailbox holder supplies a new password during verification, so someone who starts registration for another address cannot choose that account's password.

The registration runtime uses a separate login with only narrow account insert rights and no verifier read or account update rights. Verified redemption consumes the pending credential and inserts the active account and immutable verified-email timestamp in one transaction. An existing account always wins the unique-key race. The database gate bounds pending rows to 256 and uses a persisted database-time floor. Codes expire after fifteen minutes. Subsequent operations remove expired rows in batches of up to eight.

The worker erases the stored ciphertext in a confirmed claim before sending. It can restore a still-current job once after a definitely pre-handoff failure. An ambiguous claim or handoff leaves no retry path for that claim. A fresh request supersedes the pending credential and its old job. [Store interface](../lib/auth/registration/account_registration.mli) · [Role grants](../config/postgresql/account-registration-grants.sql)

Both migrations are registered in the owned test manifest. The real PostgreSQL fixture checks the separate role, encryption and one-use lifecycle, concurrent activation, expiry, immutable verification evidence, and unknown acknowledgement. [Store test](../test/registration/test_store.py)

## Opt-in browser application

Install `framework-account-registration` and register both source migrations in the reviewed application's compiled manifest. Apply them with the migration role, then provision the distinct private Unix-socket login shown in the role grants. Create the registration and admission services with that pool. Bind distinct token and password runtimes and load a dedicated registration mail keyring in reviewed bootstrap. All registration listeners and workers that share a database use the same active key and compatible previous keys. A separately scoped worker calls `dispatch_one` with its typed mail sender. The native fixture uses only an owned in-process capture.

Link the four declarations returned by `Account_registration_browser.routes` through `Account_browser.routes_with`. The existing login page issues anonymous browser cookies. Registration and verification forms require the anonymous grant, and their POSTs also require the exact origin and matching CSRF token. `/register` accepts an email only. The mailbox holder enters the code and confirms a password of at least 12 bytes at `/verify-email`. Codes belong in the POST body. Active accounts can use ordinary sign-in after verified redemption.

Request and verify have independent PostgreSQL quotas. Requests allow 30 globally, 8 per peer and 3 per canonical address per 60-second window. Verification allows 24 globally and 8 per peer. The request response uses the same body and a 200 ms minimum for eligibility, quota and storage outcomes. This floor does not equalize timing above 200 ms. A request that stages mail reports the same browser result as a request for an existing account.

The default Kit keeps registration unlinked. This flow verifies a new address at enrollment. Preprovisioned accounts retain their existing lifecycle. The native gate `dune build @test/registration/browser` uses an owned PostgreSQL cluster, a disposable Chrome profile and two local listeners. [Browser interface](../lib/account_registration_service/browser/account_registration_browser.mli) · [Native fixture](../test/registration/test_browser.py)

## Generate the local profile

`framework-new private-notes --authenticated --registration` includes the
registration routes and both existing migrations in a generated authenticated
project. The default and `--authenticated` profiles retain their existing
behavior. The generated registration profile includes a closed inspect v11
manifest. It declares the explicit worker effect as `database_write_local_mail`
and embeds that matching schema.

Use distinct private-socket logins for accounts, notes, provisioning,
registration and the mail worker. The registration pool must target the same
database as the account pool. Apply the generated SQL grants with an
independent migration role. The delivery-only login can inspect account
existence and claim or release sealed pending mail. It cannot create accounts,
write verifiers or reserve registration admission.

Run `registration:key-init` with `FRAMEWORK_REGISTRATION_KEY_FILE` pointing to
an unused canonical absolute path in an owned directory with permissions 0700.
The qualified provider writes a 32-byte key to a new file with permissions
0600 and prints only its status. Keep the key file in place and private while
listeners and workers share pending deliveries. The generated profile uses one
active key. Arrange key rotation separately with independently authorized
operator coordination and pending mail resolution.

The listener uses `FRAMEWORK_REGISTRATION_DATABASE_URL`, the private key
file and a validated `FRAMEWORK_REGISTRATION_FROM` mailbox. It commits sealed
jobs without a sender. The separate `registration:deliver-once` invocation
uses `FRAMEWORK_REGISTRATION_WORKER_DATABASE_URL`, the key and sender settings,
and requires `FRAMEWORK_REGISTRATION_LOCAL_CAPTURE` plus
`FRAMEWORK_REGISTRATION_CAPTURE_DIR`. Use a trusted owned capture executable
and a private working directory. The worker supports development and test and
passes one message on stdin through the bounded no-shell local adapter. It
reports only fixed dispositions. Keep capture files private and use a capture
that makes no network calls. An uncertain claim or handoff requires a fresh
authorized inspection before deciding on further action.

The installed qualification builds the generated application in a separate
prefix and runs two native browser profiles on an owned PostgreSQL cluster.
It measures the sealed pending state before delivery, invokes only the local
capture worker, activates both accounts with the captured codes and verifies
their private notes remain separate. It also exercises preprovisioned
sign-in. [Installed qualification](../test/application_skeleton/test_registration.py)

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/application_skeleton/test_registration.py --profile release
```
