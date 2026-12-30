# Optional UTC job schedules

The optional `framework-schedule` package compiles periodic declarations for
registered standalone jobs. A declaration fixes a name, a physical slot from
1 through 64, a typed job version and an immutable codec value. The catalog
rejects duplicate names and slots. `Framework_schedule.discover` projects the
catalog in name order before opening a connection. It includes the cadence,
window, job identity and SHA-256 pin while omitting the selected payload.
Register the declaration in reviewed application startup. Keep command input
to names from this existing catalog. No schedule definition accepts process,
shell or arbitrary function input.

`every_minutes` accepts 1 through 1,440 and divides the UTC epoch minute.
An optional UTC window includes its start and excludes its stop. A start
later than its stop crosses midnight. The runner considers only the current
database minute. It skips missed ticks and does not backfill them. Maintenance
pauses the schedule and discards missed maintenance ticks. Resuming within a
due minute may dispatch that minute once. The interval declaration remains fixed to UTC. Calendars and job execution
overlap are outside this scheduler slice.

## Named-zone daily wall times

Opt in with `Framework_schedule.Timezone.find` and
`Framework_schedule.create_daily`. The built-in provider contains all 345
canonical zones and 253 `Link` aliases from the IANA 2026f default release
configuration. Use `Timezone.names ()` for canonical names,
`Timezone.aliases ()` for explicit alias mappings, and `Timezone.find` for
exact, case-sensitive lookup. For example, `UTC` resolves to `Etc/UTC`, and
`US/Eastern` resolves to `America/New_York`. Aliases share the canonical
name, offset profile, and checksum, so using an alias changes neither the
durable schedule pin nor its occurrence key. The `Etc/GMT±N` named zones
retain IANA's fixed offsets and reversed POSIX signs. `Factory` is the
release's zero-offset placeholder. Lookup reads only immutable compiled
data. It does not consult the process timezone, operating-system files,
PostgreSQL timezone settings, a subprocess or the network. The existing operator example
continues to declare only its UTC interval schedule. An application can
compile a daily declaration into its own catalog and use the same reviewed
PostgreSQL runner, receipt observer and activation rules.

Coverage is half-open from 2020-01-01 00:00 UTC through 2038-01-01 00:00 UTC.
Check `Framework_schedule.covers` before using the pure eligibility predicate.
An active runner refuses a database minute outside coverage. A receipt
observer refuses an unsupported requested minute. No extrapolation is used.
Discovery exposes the local hour and minute, canonical zone name, coverage,
provider release and SHA-256 digest, and the explicit gap and fold policies.
The catalog retains its 64-entry cap and never includes payloads. Use the
[closed schedule catalog v2 schema](schedule/schedule-catalog-v2.schema.json)
for mixed UTC and named-zone catalogs. The daily branch enumerates canonical
names only, because alias input is normalized before projection. The sample operator's existing
UTC-only v1 schema remains available through its own schema command.

A forward clock change skips a wall time with no matching UTC minute. For a
backward change, only the earliest UTC minute with the requested wall time is
eligible. Missing that first instance does not transfer eligibility to the
second instance. These rules compare real offsets, including Lord Howe's
30-minute changes and Dublin's seasonal offset reversal. The queue operation
key remains the first 32 hexadecimal digits of SHA-256 over the full compiled
schedule checksum, a colon and the selected UTC epoch minute. Daily checksums
use a separate identity domain and include the canonical zone, reviewed
transition digest, wall hour and minute, gap/fold policies, job version and
codec value. Existing UTC interval checksums retain their original encoding.
A tzdata update changes the daily declaration identity and requires reviewed
reprovisioning. Hold the existing primary row lock across dispatch and
receipt insertion, so two runners cannot queue the same eligible occurrence.

The checked-in offsets were extracted from IANA `tzdata2026f.tar.gz`. The
[official release archive](https://data.iana.org/time-zones/releases/tzdata2026f.tar.gz)
matched the SHA-512 from the
[IANA release announcement](https://lists.iana.org/hyperkitty/list/tz-announce%40iana.org/latest?count=50):

```text
26189803c8b3e903dcc467404e2feefb7d190cb1870249a23577ce31e9dcbf187e4704e0b45c8d1366d1c501bb5b53a2e80f8e2828b2163be15e532f6acab52d
```

The archive's `version` file states `2026f`. Its
[LICENSE](../lib/schedule/tzdata-LICENSE) places the data in the public domain.
The BSD-derived files named there are absent from this extract. The release
Makefile's default `TDATA` supplies the zone and link definitions. The tool
checks that every defined name is present in the compiled set. It excludes
optional `backzone` historical reclassifications, leap-second tables,
non-IANA aliases and arbitrary POSIX timezone expressions. Existing pilot
zone checksums remain unchanged. The reviewed developer tool uses local
`zic` to expand the coverage explicitly and Python's `zoneinfo` to
interpret the normalized UTC minute offsets from the verified archive:

```sh
python3 -B lib/schedule/generate_schedule_zones.py /path/to/tzdata2026f.tar.gz
python3 -B lib/schedule/generate_schedule_zones.py /path/to/tzdata2026f.tar.gz \
  --schema docs/schedule/schedule-catalog-v2.schema.json
```

Review its output against [the checked-in table](../lib/schedule/schedule_zone_data.ml).
The [qualification fixture](../test/schedule_zoned_pg/test_zoned_postgres.py)
independently enumerates actual PostgreSQL wall-time mappings. It covers
gaps and folds, historical offset policy changes in Kazakhstan and Samoa,
Moroccan Ramadan changes, the UTC+14 and UTC−12 extremes, fractional fixed
offsets, and historical alias names. It then exercises a real worker
receipt from a schedule declared through the `UTC` alias.

### Provider size and offline measurement

The generated table is 66,379 source bytes. It stores 86 distinct offset
profiles and 1,266 transition rows, compared with 3,942 rows if each
canonical zone stored its own sequence. Canonical and alias lookup use two
bounded binary searches over the immutable name arrays at most. Timezone
pins, shared offset sets, and transition data are generated compiler
constants.

A Darwin arm64 release build with OCaml 5.5.2 measured median process
startup plus declaration at 5.279 ms for UTC and 5.432 ms for a named
alias across 25 samples each. Median in-process declaration was 4.667 µs
and 16.583 µs respectively. Five warm runs of one million mixed canonical,
alias and missing lookups had a median 88.51 ns and 2.36 minor words per
lookup. These are local offline timings under an unrelated `TZ` and an
absent `TZDIR`, with process startup including the Python subprocess call.

```sh
opam exec --root .opam-root --switch . -- dune build --profile release \
  test/schedule/timezone_bench.exe
python3 -B test/schedule/bench_timezone.py _build/default/test/schedule/timezone_bench.exe
```

## Optional worker execution exclusion

The scheduler's dispatch lock keeps duplicate runners from queueing the same
occurrence. Workers can normally execute jobs from different occurrences of
one schedule at the same time.

Use a distinct job name and version declared with
`Queue_declaration.declare_exclusive_job` to opt into one execution mutex.
Assign it a slot from 1 through 64 and use the same slot in the schedule
declaration. This policy is part of the schedule checksum. Each worker
registry admits at most one exclusive job declaration per slot. All queued
instances of that job share the mutex, including retries and submissions by
another reviewed producer. Allocate a fresh job identity when adopting this
policy, so older workers that lack the declaration cannot claim its jobs.

Apply `Queue_worker.Execution_mutex.schema` once and provision one row per
exclusive job with `Queue_worker.Execution_mutex.provision` in a reviewed
application migration. The row binds the complete job name, version and
slot. Grant the worker SELECT on the mutex columns and UPDATE only on
`owner_job`, `generation`, `floor_ms` and `expires_ms`. The scheduler and the
producer need no mutex grants. Missing rows or a changed declaration pin
prevent claims before the attempt counter advances. The installed sample
uses ordinary dispatch exclusion.

The stock queue worker claims the mutex and its job in the same transaction.
It renews both together and compares the job, generation and expiry before
recording a business receipt. A competing claim keeps its original attempt
budget. Receipt acknowledgment, rejection and retry release the mutex in
the corresponding job transaction. After a crash a replacement can claim
an expired mutex. Stale workers cannot record a receipt or release the
replacement's ownership. The mutex fences effects submitted through the
worker's transactional receipt adapter. Keep irreversible external effects
outside worker handlers that require this guarantee.

[Owned worker qualification](../test/schedule_execution/test_mutex.py)

## Weekly wall times

Use `Framework_schedule.weekly_on` with one named weekday, or use
`create_weekly` with a typed weekday set. `Days.of_list` accepts one to
seven inputs, collapses duplicates, and normalizes them to Monday through
Sunday. `Days.weekdays` selects Monday through Friday. `Days.weekends`
selects Saturday and Sunday. These are day constraints for a wall-clock
schedule. The original UTC interval constructor keeps its original cadence
and window settings. [Laravel day constraints](https://laravel.com/php/docs/13.x/scheduling#day-constraints)

```ocaml
module S = Framework_schedule

let monday_mornings ~zone ~job payload =
  S.weekly_on ~slot:3 ~name:"monday_mornings" ~zone
    ~day:S.Monday ~hour:8 ~minute:0 ~job payload
```

Weekdays follow the civil date in the selected zone, even when the resolved
UTC minute is on a different day. For example, Monday at 00:15 in
`Pacific/Kiritimati` maps to Sunday at 10:15 UTC. The named-zone gap, fold,
coverage and missed-tick policies also apply to weekly schedules. The first
UTC mapping is the only eligible mapping for an ambiguous local wall minute.

Weekly pins use their own identity domain and include the normalized
weekday names in addition to the local time and pinned zone rules. Using
the same selected days in another order produces the same pin. An eligible
weekly occurrence still uses the full declaration checksum and its selected
UTC minute as the queue key inputs. Receipts use the same selected UTC
minute and existing PostgreSQL runner lock. Existing interval and daily
pins are unchanged.

[Schedule catalog v3](schedule/schedule-catalog-v3.schema.json) includes
weekly entries with a canonical `days` array. The v2 catalog remains UTC
interval and named daily only, and the UTC operator keeps its existing
output contract.

## Monthly wall times

Use `Framework_schedule.monthly_on ~day:31` to run on the 31st in the selected timezone. Months with fewer days skip that occurrence. Use `last_day_of_month` for a job that should run every month, including on February 28 or 29. Both constructors take the same slot, name, zone, hour, minute, job and payload as a daily schedule. The pinned local calendar determines the date. A missing wall time is skipped, and a repeated wall time runs at its first occurrence.

[Catalog v4](schedule/schedule-catalog-v4.schema.json) describes monthly entries with `day` set to an integer from 1 through 31 or the string `"last"`. Selecting a different rule changes the schedule checksum, including when both rules happen to match today.

The installed release consumer checked all 6,575 UTC calendar dates from 2020 through 2037 against Python’s Gregorian calendar. PostgreSQL 15.20, 16.16, 17.12, 18.7 and 19.0 independently supplied local-date and DST expectations for the named-zone fixtures. Each server also ran two competing monthly dispatchers and a stock queue worker. The worker receipt referenced the single job selected for that month. [Installed consumer](../test/schedule/check_named_install.py) · [PostgreSQL fixture](../test/schedule_zoned_pg/test_zoned_postgres.py)

## PostgreSQL operation

Use `framework-schedule.postgres` only from reviewed application bootstrap.
Apply `Framework_schedule_postgres.schema` once through a reviewed migration,
and append one `provision` action for each declaration. Provisioned slots are
disabled. Unprovisioned slots cannot dispatch. A reviewed operator enables
a selected slot on the primary database explicitly. Keep the runner bound to
a dedicated queue producer login and keep activation and maintenance changes
under separate operator authority. A changed compiled declaration fails its
stored SHA-256 pin. All 256 bits are stored in the locked row. Allocate a new slot or plan a reviewed state migration when
changing an active identity. Preserve old receipt evidence before retiring it.
Use an independent deployment namespace if resetting database or queue history.

The runner needs its existing queue-admission and producer-adapter grants
and the following additional rights. Use separate grants for the operator
who changes `enabled` and `maintenance`.

```sql
GRANT SELECT (slot,pin_a,pin_b,pin_c,pin_d,pin_e,enabled,maintenance,last_minute,sequence),
  UPDATE (last_minute,sequence)
  ON public.fw_schedule_slots_v1 TO framework_schedule_runner;

GRANT SELECT (ring_slot,schedule_slot,minute,job_id),
  INSERT (ring_slot,schedule_slot,minute,job_id), UPDATE (minute,job_id)
  ON public.fw_schedule_receipts_v1 TO framework_schedule_runner;
```

Bind an existing typed job producer adapter and call `run` for one schedule.
Use a reviewed local timer or process supervisor to invoke this bounded turn.
The package provides no ambient loop or automatic activation. A scheduler row
lock serializes contenders on the same database. Queue admission locks next,
and the runner samples database time again after acquiring that lock. If the
minute elapsed while waiting, the turn leaves the database unchanged.
The deterministic operation ID, queue insert, producer evidence, receipt and
head advance are committed in a single transaction. Lease recovery uses
PostgreSQL transaction cleanup; no expiring application lock is stolen.
A queued job can outlive a scheduling turn. The row lock controls dispatch and
does not serialize the worker handlers for different minutes.

`Commit_unknown (Some minute)` reports the exact minute to reconcile. Use
`status` against the same primary through a fresh transaction. A `Recorded`
receipt identifies the committed job. `Not_observed` is a current observation
and requires normal operator reconciliation before authorizing another action.
A later successful turn can evict the oldest receipt after the latest 32
dispatches for that slot. `Evidence_expired` requires independent evidence.
Receipt rows stay valid after queue pruning and report scheduling, not worker
execution or a worker receipt. Each turn handles at most one dispatch; a
bounded queue and fixed ring limit persistent overhead.

[Disposable PostgreSQL qualification](../test/schedule/test_postgres.py)

## Installed operator example

Install the separate `framework-schedule-example` package for the
`framework-scheduler` executable. It contains one compiled schedule named
`sample_count`, anchored to every UTC minute. The executable does not start a
timer, enable the schedule or open a connection on discovery. Use a separate
private-socket PostgreSQL database for this example.

```sh
framework-scheduler inspect --json
framework-scheduler capabilities --json
framework-scheduler schema schedule-operator-output-v2 --json
framework-scheduler schedule:list --json
framework-scheduler migrate --pretend --json
framework-scheduler migrate --json
```

Set `FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL` to the separate migration
owner connection. Provision three different restricted logins and apply the
installed [example grants](../examples/schedule_operator/grants.sql). Supply
`FRAMEWORK_SCHEDULE_DATABASE_URL` for `framework_schedule_runner`,
`FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL` for the SELECT-only
`framework_schedule_observer`, and `FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL`
for `framework_schedule_worker`. Point each binding at the same primary
database. Only the reviewed database operator can enable the provisioned
slot with an update of `enabled` from 0 to 1 or temporarily pause it with
`maintenance`. Scheduler and worker logins cannot change either setting.

```sh
framework-scheduler schedule:run sample_count --expect-checksum "$CHECKSUM" --json
framework-scheduler schedule:status sample_count --expect-checksum "$CHECKSUM" \
  --minute "$UTC_MINUTE" --expect-installation "$INSTALLATION" --json
framework-scheduler queue:work-once --json
```

Review `CHECKSUM` from `schedule:list`. In production every database command
also needs `--grant FILE` (below), and writes require an explicit `--force`;
neither replaces separate authorization. An unset `FRAMEWORK_ENV` is production.
The force flag does not enable a disabled slot or override maintenance.
`schedule:status` validates the installation marker and reads the pinned slot
and retained receipts in one repeatable read-only snapshot on the primary.
It takes no row lock and uses no queue or migration credential.
`schedule:run` reads the marker after checking the slot in the dispatch
transaction and verifies it again before commit. A change observed during the
turn rolls back its dispatch and returns `schedule_installation_changed`. If `schedule:run` returns `commit_unknown` with a recovery object,
preserve the returned installation identifier, schedule name, checksum and
UTC minute for one fresh `schedule:status` observation. The installation pin
rejects an observer connected to an independently provisioned database.
For status outside recovery, use the installation identifier from an earlier
run report or from the reviewed migration owner’s singleton inspection.
Keep a restored copy with the same marker under the same ownership boundary
or assign it a new marker before operating it independently. Quiesce the runner
before replacing an endpoint, restoring a database, or changing the marker
and its deployment state. Recovery commands require a fresh connection to the
same installation. The CLI does not automatically invoke another turn.

Production `schedule:run --force`, `migrate --force`, `queue:work-once
--force`, `schedule:status`, `migrate --pretend` and `audit:verify` are
operator commands gated on [operator grants](grants.md): each needs
`--grant FILE`, a verified grant for that exact invocation (`write` for
`schedule:run` and `queue:work-once`, `migration` for `migrate`, `read` for
`schedule:status`, previews and `audit:verify`), consumed with its signed
audit intent; without one it is refused with `grant_required` and no effect,
and without the installed operator audit store with `audit_unavailable`.
`schedule:run` and `queue:work-once` are registered unattended, so a cron
deployment can use one grant issued with `framework-grant grant:issue
--unattended --uses 1440 --lifetime-s 86400` for a day of runs at one per
minute; the 1441st run is `grant_exhausted`. Runs append to the audit store
under its head lock with three compare-and-set attempts, so concurrent
workers on one store may see `audit_unavailable` (exit 4) after losing all
three; such a run consumed no use and ran nothing, and retrying it is safe.
`audit_unavailable` also reports an intent whose commit acknowledgement was
lost (`commit_unknown` in the store); that intent, and the use it consumes,
may have been recorded, and the body did not run. A retry is still safe for
the bound: the grant fails closed, so a lost acknowledgement wastes at most
one use and never admits more than the grant's `uses` runs. Under heavy
storage load an intent or outcome append can also time out: a timed-out
intent is `audit_unavailable` with no effect, and a timed-out outcome prints
`audit_incomplete: Audit outcome not recorded` on stderr after the body ran
(its intent and use are recorded).
The grant binds the exact argv,
so a cron entry must pass the same arguments every time. A grant in
development or test is `grant_invalid`. Install the store with
`audit:key-init` and `audit:install --force --grant FILE` (a bootstrap
grant); upgrade a store of an earlier binary with `audit:upgrade --force
--grant FILE`. See
[Generated applications and the scheduler example](audit.md#generated-applications-and-the-scheduler-example).

[Closed operator output contract](schedule/schedule-operator-output-v4.schema.json)
([v1](schedule/schedule-operator-output-v1.schema.json),
[v2](schedule/schedule-operator-output-v2.schema.json) and
[v3](schedule/schedule-operator-output-v3.schema.json) stay published, installed and served by
`schema schedule-operator-output-vN`)

Run the staged executable qualification from the repository root with the
pinned switch and disposable PostgreSQL binaries in `PG_BINDIR`:

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/schedule/check_operator_install.py --profile release
```
