# Migration history at the 1,024-entry limit

Two release runs of `68fef8f` used separate PostgreSQL 19.0 clusters with fsync enabled and a private Unix socket. The framework and server ran on the same Apple M1 Pro running macOS 27.2. Concurrent development and qualification processes shared the machine.

| Timed operation | Run 1 | Run 2 |
| --- | ---: | ---: |
| Apply a batch of 1,023 migrations | 16.265 s | 5.882 s |
| Roll back all 1,024 migrations | 7.025 s | 3.181 s |

The first batch creates an empty table and then renames it 1,022 times. The fixture verifies every version, checksum and batch, applies a final rename separately, and checks the full reverse rollback preview. Each timed rollback includes the 1,023 reverse renames and the final table drop. After rollback, all 1,024 entries must be pending.

The monotonic timer surrounds each migrator call. It includes the transaction, catalog checks, physical ledger lock, history revalidation and actual DDL for each migration. Cluster setup, status verification, the final forward rename and rollback preview are outside the two timers. These are batch wall times on a shared host. Backfills, index builds over populated tables and production storage have different costs.

## Reproduce

Activate the pinned switch and qualified native dependencies from the [development guide](../development.md), then run from the checkout. Set `PG19_BIN` to the qualified PostgreSQL 19.0 binary directory.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release test/test_migrations.exe
PG_BINDIR="$PG19_BIN" python3 -B test/with_postgres.py --expect-server 19.0 --fsync \
  _build/default/test/test_migrations.exe test 'real database' 17
```

The Alcotest output directory printed at the end contains the two timings in `real database.017.output`. [Fixture source](../../test/test_migrations.ml)
