# Generate a typed PostgreSQL repository

Run the same commands with `framework-demo` or a generated application's
executable from the project root. Use a workspace whose directories remain
under operator control while source is created.

```sh
framework-demo make:repository:preview bookmarks --table bookmarks --text-column caption --json
framework-demo make:repository bookmarks --table bookmarks --text-column caption --json
```

Preview returns the exact deterministic source for
`app/repositories/bookmarks_repository.ml`. The writer creates that file
exclusively and can create the two workspace directories. It rejects symbolic
links in the destination path and an existing file. After an interrupted write,
inspect the retained file before making another publication decision. Both
commands work offline. The compiled command registry lists preview as
`offline_read` and write as `workspace_write`. Read the matching
[schema](make-repository-output-v1.schema.json) with
`schema make-repository-output-v1 --json`.

Review the source before adding `bookmarks_repository` to the reviewed
repository library's explicit Dune modules list. The generated project uses
`app/repositories/dune`; another application may choose its own reviewed Dune
library. Register a separate typed migration with a positive bigint identity
column named `id` and one UTF-8 text column of at most 256 bytes. The text column
defaults to `body`. The template has opaque key and input types, canonical
`id_to_string` and `parse_id`, exact-key write operations, and an ordered list
of at most 50 records. Mutations join the supplied unit of work or run in a
dedicated transaction.

The template is for a shared application table. A reviewed runtime pool with
table access can read and write every row allowed by its PostgreSQL grants.
Bind that pool in reviewed composition and grant only the table, columns and
identity sequence required for the reviewed operations. Owner-private tables
need a repository that derives ownership from a verified request grant and
includes the owner predicate in reads and writes. Use the
[owner-private notes example](owner-notes.md) for that pattern. The scaffold
adds no database grants, routes, dependencies on the module, or registration.

The installed qualification compiles the exact generated repository and
explicitly registers its migration. On owned PostgreSQL it confirms the role
starts without table access, the shared-table operations work after the
operator grants them, and the same role is denied access to a separate private
table. It also checks opaque ID round trips, rollback, and ordinary view
visibility.

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/repository_scaffold/test_installed.py --profile release
```
