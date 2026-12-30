# Single-use signed links verification, 2026-12-06

This record qualifies `routing-03` as **partial**. The single-use signed links
are qualified only on the development/test loopback listener with a private
Unix-socket PostgreSQL connection. They are not qualified for production.
[Operator documentation](../routing.md#single-use-signed-links) ·
[Design](../superpowers/specs/2026-12-06-signed-url-single-use-design.md).

## Commits

| Commit | Change |
|---|---|
| `9fb4b38` | v2 single-use links behind the restricted `framework-signed-url.internal` codec library |
| `1578d65` | Canonical single-use identifiers; shared signed-link screening |
| `70c7ece` | Durable consumption store `framework-signed-url-once`, framework migration, grants file |
| `a3ee2d1` | Replay refusal takes precedence over capacity; tighter store evidence |
| `2aaf1a6` | Real-listener qualification with independent statement counts |
| `bc17264` | Capability echo checks; shared wire helpers |
| `9cd2ec2` | Lost commit acknowledgement qualification |
| `e8c0429` | Policy restriction and trusted-module inventory for both owners |
| this commit | Benchmark, documentation, acceptance entry, CI wiring, this record |
| final review fixes | Non-vacuous claim-forgery fixture, `Unregistered_purpose` test, statement-text assertions and failure diagnostics, wider link lifetimes, test cleanup, documentation |

## Host

- macOS 26.6.2 (Darwin 25.6.0, build 25G83), Apple M4 (10 cores), 16 GiB RAM
- OCaml 5.5.2, Dune 3.25.0, Python 3.14.3
- PostgreSQL 15.20 from `.postgres/install`, on owned disposable clusters (`test/with_postgres.py`, `fsync=off`)
- All commands ran through the pinned switch (`opam exec --root .opam-root --switch . --`) with `NO_COLOR=1`

## Focused evidence

Every command below exited 0. Each ran on its own fresh owned cluster.

| Command | Result line |
|---|---|
| `dune build @test/signed_url_once/signed_url_once --force` | `Single-use store: replay, race, capacity, sweep, clock floor, grants and migration cycle verified.` |
| `dune build @test/signed_url_once/signed_url_once_wire --force` | `Single-use wire: admit, replay, forgery, HEAD, DB-time expiry, statement counts and storage failure verified admit=9 replay=8 forged-jti=0 forged-sig=0 head=0 expired=5` |
| `dune build @test/signed_url_once/signed_url_once_commit --force` | `Single-use commit ambiguity: lost acknowledgement persisted once without admission or retry (503, then 403); commit-time rollback control left the link admissible once.` |
| `python3 -B test/signed_url_once/check_installed.py --profile dev` | Native and bytecode consumers passed the wire test. The deferred owner alias was refused by the compiler, and the installed policy refused ordinary owner access. |
| `python3 -B test/signed_url_once/check_installed.py --profile release` | Native and bytecode consumers passed the wire test. The deferred owner alias compiled and the installed policy refused it. Ordinary owner access was also refused. See the intermittent failure below. |

The statement counts come from the owned cluster's server log for the runtime
role. They are independent of the code under test. Zero statements for the
forged and HEAD requests show that no SQL ran. The absence of a connection
checkout follows from the order of operations in `route_once`, not from the
statement count. A valid first use is the positive control: it shows nine
statements.

### Intermittent release-profile failure

The first `check_installed.py --profile release` run exited 1. Its installed
native listener answered the database-time expiry step of `test_wire.py` with
503 instead of 403, and the observer counted five statements, the usual count
for that step. No link was admitted. Later attempts did not reproduce it:

- the next installed release run;
- eight more consecutive installed release runs, 16 listener runs;
- 25 sequential runs of the repository's release `test_wire.py`;
- 60 runs of the same test as six parallel loops.

The cause has not been identified. The 503 statuses in the outcome table that
are consistent with five statements are a database clock below the slot floor
and a database error. This failure fails closed, but it is unexplained.

After the final review, `test_wire.py` records each request step's statement
texts. The passing expiry step logs five statements: the pool's authority
check, `BEGIN`, the gate lock, the database-clock sample and `COMMIT`. If a
step fails, the test prints the statement texts (`COMMIT` or `ROLLBACK`
separates a floor regression from a commit failure), the raw server-log window
with timestamps and process IDs, the client-measured elapsed time, host time
before and after the request, and the slot's `occupied`, `floor_ms` and
database time read right after the failure. The runtime role also logs
statement durations, and the disposable cluster logs connections and
disconnections. With and without this logging, the statement counts were the
same (`admit=9 replay=8 forged-jti=0 forged-sig=0 head=0 expired=5`).
Production code was not changed. Five release-profile runs of the wire alias
and one installed release run of each binary passed after these changes.
The original 503 has not recurred, and its cause is still open.

## Discovery

- `dune exec framework-demo -- inspect --json` produced byte-identical output
  before and after this change (`git stash -u`, then `cmp`). The single-use
  package is not registered in the demo manifest.
- `dune build @test/discovery`: exit 0, 41 tests OK with `NO_COLOR=1`. The
  documented discovery failure in the [host baseline](host-baseline-2026-12-06.md)
  appears only with a colour-capable `TERM` and `NO_COLOR` unset.

## Full gate

| Command | Exit | Failing tests |
|---|---|---|
| `dune build @all` | 0 | none |
| `dune runtest --force` | 1 | `test_crypto_pq` (`/usr/lib/libcrypto.46.dylib`), `v5_reader_floor` (`retained fixture failed to drain`) |
| `dune build --profile release @all` | 0 | none |
| `dune runtest --profile release --force` | 1 | the same two |

Both failures are accepted pre-existing host failures from the
[host baseline](host-baseline-2026-12-06.md). The baseline's Cmdliner and
discovery wording failures do not occur with `NO_COLOR=1`. All four single-use
suites and the negative-compilation fixture passed in both profiles. Release
builds print the existing `caqti_unstable` alert.

## Throughput

Command:

```bash
dune build --profile release test/signed_url_once/wire_fixture.exe test/signed_url_once/store_fixture.exe
python3 -B test/signed_url_once/benchmark.py \
  _build/default/test/signed_url_once/store_fixture.exe _build/default/test/signed_url_once/wire_fixture.exe \
  config/postgresql/signed-url-once-grants.sql
```

Each round used a fresh owned PostgreSQL 15.20 cluster (`fsync=off`) and the
release wire fixture with a runtime pool of two connections. The fixture
pre-issued 30,000 distinct links for one gate slot with capacity 65,536. The
benchmark then ran 8 closed-loop clients for 10 s, opening a new loopback TCP
connection for each request, after 16 warm-up requests. After each round, the
consumption rows and the slot's `occupied` count equalled the number of
admissions.

| Round | Admitted | Admitted/s | p50 ms | p99 ms | Non-200 |
|---|---|---|---|---|---|
| 1 | 18,274 | 1,826.6 | 3.80 | 8.35 | 0 |
| 2 | 17,933 | 1,792.6 | 3.84 | 7.89 | 0 |
| 3 | 19,377 | 1,936.6 | 3.68 | 7.71 | 0 |

The median was 1,826.6 admitted/s. No round ran out of links. Issuing 30,000
links took about 16 s per round, outside the measured window. These are short
closed-loop runs on one development machine with uncontrolled host load and
fsync disabled. Durable-storage, network, multi-slot and deployment capacity
were not measured. Consumptions on one slot serialize on its gate row by design.

## Known limitations

- Prefetching channels (mail scanners, link previews, browser prefetch) can
  consume a link before the user does. A prefetch-safe confirmation variant
  is not implemented.
- Applications must rate-limit on-demand issuance. Capacity bounds a flood but
  does not prevent it.
- Production origins, network deployment and TCP database connections remain
  open (`crypto-04`, `postgres-04`). Handlers are read-only; no business
  write joins the consumption transaction.
- The CI step for the installed consumer was added to `.github/workflows/ci.yml`.
  That remote run has not been observed.
- The intermittent release-profile 503 above remains unexplained.
