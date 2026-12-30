# Generate a typed owner policy

Run these commands with `framework-demo` or a generated application's
executable in the reviewed project root.

```sh
framework-demo make:policy:preview owned_note --json
framework-demo make:policy owned_note --json
```

Preview returns the deterministic source for
`app/policies/owned_note_policy.ml` and the same registration instructions as
the write command. Both commands work offline. The write creates that one
file exclusively and refuses symbolic links or existing destinations.
If a write is interrupted, inspect retained source before issuing another
workspace write. `inspect --json` reports preview as an offline read and
creation as a workspace write. The compiled
[`make-policy-output-v1` contract](make-policy-output-v1.schema.json) is
available through `schema make-policy-output-v1 --json`.

Register the reviewed module explicitly in a private Dune library with
`framework-auth.service` and `framework-db`, and link it from the
authenticated application's reviewed composition. The default starter can
generate source offline. Use the authenticated profile or existing account
composition to supply recipient grants. The generator registers no routes,
repositories, database roles, or grants.

Bind `view` to an existing authenticated read grant. Bind `change` to an
existing authenticated change grant produced by the reviewed same-origin
POST and session-bound CSRF path. Supply a typed work callback that looks up
the selected record with an owner predicate using the verified owner
argument. The template checks the loaded record's owner as well. Foreign or
missing records should map to the same denial at the HTTP boundary. Project
only the fields intended for the route. A change runs in the same authorized
unit of work. Its repository must qualify the update or deletion with the
owner, key and any required revision or row-lock conditions. The template
does not add row policies inside PostgreSQL or grant a shared-table
repository authority over owner-private data.

The installed qualification generates both a default and an authenticated
starter, compiles the unchanged policy output after explicit registration,
and installs the resulting application. On an owned PostgreSQL database
the normal account listener checks two separate account sessions, denied
foreign and mismatched rows, CSRF and revocation, and an authorized revision
update. It also checks the compiler's read/change grant and ordinary-view
boundaries.

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/policy_scaffold/test_installed.py --profile release
```
