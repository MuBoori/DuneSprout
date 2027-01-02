# Owner-private notes

The reviewed notes example links a private screen at `/account/notes` into the same browser stack as sign-in and logout. A signed-in owner can list, add, edit and delete their notes. The HTML forms resolve named route targets and use the session's CSRF token. Each write checks the exact Origin and returns a clean redirect after a confirmed commit. The screen escapes stored note text, and its private responses use the existing cache and content security policies.

Notes are single-line UTF-8 entries of up to 160 bytes. Each owner can keep ten. Edit and delete require the revision shown in the form. Missing, stale and other-owner selections return the same forbidden response. The example uses a single account as the owner of each resource. [Routes](../examples/owner_notes/owner_notes_browser.mli) · [Repository](../examples/owner_notes/owner_notes.mli)

The dedicated `framework_owner_notes` login uses a separate pool from sign-in. Point both pools at the same private socket directory, port and database name. Omitting the port selects 5432, the same target as an explicit port of 5432. Recipient grants refuse a different configured database before invoking the repository. Its column grants allow the account library to lock and recheck live authorization, and allow the repository to modify note content and revisions. It cannot change an existing note's owner, read password verifiers or issue sessions. The reviewed repository obtains the owner from the live grant in the same transaction as the query and explicitly includes that owner in every predicate. Direct SQL executed with the reviewed notes login can see all note rows, so keep that login and the pool within reviewed bootstrap and repository code. [Role grants](../config/postgresql/owner-notes-grants.sql)

## Protected note forms

Create and update use a typed form with the repository's
`Owner_notes.max_body_bytes` limit. A note can contain 160 ASCII bytes
or 80 copies of `é` (U+00E9). The server rejects a 161st byte, even a
trailing space, before writing. The update and delete selectors must be
canonical positive decimal 64-bit integers. Ownership comes from the
session. Delete uses the compact form, as it needs only the selectors.

The last valid update advances the revision to `9223372036854775807`.
The page then shows the escaped note as read-only and keeps Delete.
The same successor check controls the Save form and the update operation.
A direct update at that revision returns 403 and leaves the row unchanged.

Check the update declaration offline with the installed CLI.

```sh
dsprout --check-recipient-form --extended --field id:19 --field revision:19 --field body:160 --json
```

The command checks the declared field sizes. The repository checks note
content, ownership and revision. Other [compact forms](validation.md#larger-protected-forms)
keep their 64-byte limit.

## Composition for an authenticated starter

The example keeps the repository and route extension together in a private Dune library. The optional `dsprout new NAME --authenticated` profile uses this composition:

1. Register a reviewed resource migration in the generated application's migration manifest. Apply it with the migration role, then grant the resource login the exact table and account-lock columns used by the typed operations.
2. Open the data pool with the configured login and pass it to the resource routes. Compose the resource extension through `Account_browser.routes_with` in reviewed bootstrap. Keep login, optional registration and session handling on their own bindings. Route registration remains explicit.
3. Run `@test/owner_notes/runtest` for the [compiler checks](../test/owner_notes/test_owner_contract.py) and [form limits](../test/owner_notes/test_form_limits.ml). The compiler must reject a read grant for every write. The form tests cover decoded byte limits from 0 through 256, including multibyte input.
4. Attach owned tests like the example's `@test/owner_notes/browser` gate. It compiles the route manifest, signs in two native browser profiles, starts with distinct PostgreSQL roles, tests simultaneous writes, and attempts cross-owner mutations and revoked requests. [Native fixture](../test/owner_notes/test_browser.py)

The default generated application continues to use the public notes starter. Select the authenticated profile explicitly. [Application generator](application-skeleton.md)
