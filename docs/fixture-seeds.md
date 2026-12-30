# Deterministic PostgreSQL fixture seeds

The optional `framework-fixture-example` package installs the `framework-fixture` executable, the grants file, and this guide with its linked OCaml example and interfaces. Installed documentation starts at `doc/framework-fixture-example/docs/fixture-seeds.md`. Its compiled migration manifest owns two synthetic tables in a dedicated example database. The default Kit has its own manifest and database. Choose an empty fixture database when provisioning the example. Both migration engines verify the entire ledger and reject unknown entries.

## Inspect and run

`framework-fixture inspect --json` lists the compiled seed names, migration versions and checksums, row limit and command effects. `framework-fixture --help=plain` shows the commands. These two operations require no database or credentials. The prepared graph uses a numeric seed, shelf count, books per shelf and shelf state.

```sh
framework-fixture preview library --seed 11 --parents 2 --children 2 --state active --json
framework-fixture migrate --pretend --json
framework-fixture migrate --json
framework-fixture seed library --seed 11 --parents 2 --children 2 --state active --json
```

Give the migration owner its own private-socket URL in `FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL`. Provision a separate `framework_fixture` login with CONNECT to the fixture database. Apply the installed `share/framework-fixture-example/grants.sql` as the fixture table owner after migration. Set `FRAMEWORK_FIXTURE_DATABASE_URL` to the private-socket URL for the runtime login. Both adapters check that the socket directory belongs to the effective user and grants no group or other access. They recheck before connecting. The runtime adapter also checks its configured login and effective privileges. The operator controls the parent path. The role needs SELECT, limited INSERT and sequence usage. Keep the owner and other writers idle during repair or schema changes. Only the fixture login writes data during ordinary seeding.

`FRAMEWORK_ENV=test` and `development` permit locally authorized writes. Production and an unset environment require explicit operator authorization and `--force` for both seed and migration writes. An unknown environment is rejected even with the flag. The migration preview reads the ledger and holds the same exclusive session advisory lock as apply. Concurrent migration operations can wait on this lock. The seed preview is offline.

The example returns the version-one command envelope. A successful seed reports inserted and already-matching row counts. This six-row graph returns `{"inserted":6,"existing":0}` initially and `{"inserted":0,"existing":6}` on an identical repeat. Each shelf and book has a stable unique key derived from the inputs. Each child references its actual parent database identity. A previously stored row with a different title, state or parent produces `seed_conflict` and rolls back the batch. A smaller graph leaves other rows in place. A larger graph can add new matching siblings. Sequence values can have gaps after rollbacks or concurrent inserts.

After `commit_unknown`, inspect the fixture rows and relationships by stable key under separate operator authorization. The runner performs one transaction and returns the uncertain outcome to its caller.

## Register an application seed

`Framework_migrate.Factory.define` receives an explicit seed and zero-based index. Use deterministic typed callbacks without clock, ambient randomness or external effects. `Factory.state transform base` applies a typed state transition. Applying a second state transforms the output of the first. `Factory.make` materializes an ordered list. `Factory.related` passes each parent to its child factory, resets the child index per parent, and checks the size of the complete graph. Seeds range from 0 through 2147483647. The maximum graph size is 256 rows.

```ocaml
module F = Framework_migrate.Factory
module S = Framework_migrate.Seed

let shelves = F.define (fun p -> Printf.sprintf "s%Ld_%d" p.seed p.index)
let children parent = F.define (fun p -> Printf.sprintf "%s_b%d" parent p.index)
let graph seed count per_parent =
  Option.bind (F.make ~seed ~count shelves)
    (fun parents -> F.related ~seed ~parents ~per_parent children)
```

Use `Seed.row` around each reviewed repository operation. It receives `Postgres.Work.access`. It returns `Inserted id`, `Existing id` after verifying immutable content, or `Different` on a content mismatch. Use `Seed.bind` to pass an actual parent ID into child operations, and `Seed.each` to compose ordered groups. Return database failures unchanged. The runtime counts successful row actions and rolls back if the plan consumes fewer or more than it declared. The bound counts logical rows. Each registered repository controls its own SQL and work per row.

`Seed.register ~name ~prepare` takes the typed application input. Its preparation function returns either `None` for invalid input or `Some (row_count, plan)`. Collect the registrations into a `Seed.manifest`. Applications can give the registry a closed input variant if different seeds accept different parameters. Use `Seed.compose` to combine up to 64 prepared seeds in order under one commit. Each component retains its row budget and the total stays within 256 rows. A later conflict rolls back earlier components. Use `Seed.names` for discovery, `Seed.prepare` and `Seed.rows` for offline previews, and `Seed.authorize ~force` followed by `Seed.run permission ~pool` for an authorized primary write. Execution rechecks the guard, uses one Read Committed unit, and obtains a lexical runtime access. The callback contract excludes effects outside that unit. Data reconciliation belongs to each registered adapter and its real database constraints.

The complete application registration is in [library_seed.ml](../examples/fixture_seeds/library_seed.ml). The public interfaces describe the reusable [factory operations](../lib/migrate/factory.mli) and [seed runner](../lib/migrate/seed.mli).

## Verification

The release integration passed on a private PostgreSQL 15.20 cluster. A second run on PostgreSQL 17.12 exercised the separately staged Kit and fixture executables with the installed grants. Each binary refused the other manifest’s ledger. The combined PostgreSQL 19.0 run also passed the factory, tenant, keyset and counted pagination gates. The fixture verifies same-key concurrency, rollback of earlier rows after a later mismatch and independent observation after a lost commit acknowledgement. The source checkout includes the integration gate in `test/factory/test_fixture.py`.
