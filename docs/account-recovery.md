# Local account recovery storage

The optional recovery schema keeps one digest-only reset slot per existing account. Each slot binds a purpose-specific 256-bit credential to the account's generation and credential revision. Issue and redemption serialize under a recovery gate, then lock the account and its slot before reading database time. The persisted database-time floor prevents a previously observed expiry from reopening after clock regression. A fresh issue supersedes the old slot. Unknown or inactive accounts produce an internal no-change result.

Redemption removes the slot and replaces the Argon2id verifier in the same transaction, advancing both account counters. Password derivation happens before database work. Existing session operations compare their stored generation with the current account generation and deny stale sessions. Expired and invalidated session rows remain subject to existing bounded retention. A commit-unknown result requires fresh observation and carries no successful redemption receipt.

The recovery migrations are registered in the owned PostgreSQL fixture manifest. The reset login requires its own private socket connection and the reviewed column grants. Keep the normal account login's rights unchanged. [Recovery grants](../config/postgresql/account-recovery-grants.sql) · [Recovery storage interface](../lib/auth/recovery/account_recovery.mli)

Run `dune build @test/recovery/store` through the pinned switch and owned PostgreSQL fixture. The test checks separate role privileges, supersession, expiry, rollback, concurrent redemption, verifier replacement and independent durable observation after a withheld COMMIT acknowledgement. [Real database fixture](../test/recovery/test_store.py)

The optional `framework-account-recovery` package couples the slot and one encrypted mail job in the same issue transaction. Mail uses a separate encryption purpose and authenticates the canonical recipient and reset digest as context. A narrowly authorized worker claims the current slot and erases its stored ciphertext in a confirmed transaction before passing a typed MIME message to an injected sender outside database work. A failed pre-handoff spawn can restore that still-current job for one further attempt. Ambiguous claim, transport outcome or interrupted dispatch cannot replay it. A fresh request replaces the old slot and its pending job.

The fixture stores and rotates two qualified encryption keys in a single disposable runtime. It verifies mail through in-memory capture, recovers from a definitely unsent local handoff, rejects altered ciphertext, and redeems the captured code without logging it. A separate loss-of-acknowledgement case verifies that a committed outbox claim cannot expose a send receipt or dispatch the same mail again.

## Opt-in browser flow

Reviewed local bootstrap can extend the normal linked account routes with `Account_recovery_browser.routes` from `framework-account-recovery.browser`. Supply the separate recovery pool, a token runtime and a distinct password runtime, the current outbox keyring, scope-bound mail authority for the worker, and the recovery admission policy. The default Kit does not link or enable these routes.

A guest obtains its anonymous cookie pair at `/login`, then visits `/forgot-password` for the same-origin recovery form. Requests use a separate durable quota and a 200 ms monotonic response floor. The public HTML response is identical for missing, ineligible, admitted and quota-exhausted accounts. The minimum response delay reduces ordinary timing differences, and exceptional storage or scheduling delays can exceed it.

The local mail directs the guest to enter the code at `/reset-password`. The code and new password travel in the POST body under the guest's exact-origin and CSRF checks. Responses avoid echoing submitted values. A separate redemption quota bounds password work. A confirmed redemption invalidates authenticated sessions across listeners, and a repeat redemption returns the same fixed invalid-code response as an expired code.

Use `@test/recovery/browser` with the pinned switch, an owned PostgreSQL cluster and a disposable Chrome profile. The fixture checks discovered declarations, exact normalized request responses, capture-only mail, both cookie lifetimes and successful login with only the replacement credential. Production key provisioning and external delivery remain separately gated. [Browser interface](../lib/account_recovery_delivery/browser/account_recovery_browser.mli) · [Native fixture](../test/recovery/test_browser.py)
