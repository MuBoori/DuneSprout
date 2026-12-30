"""Compare a reviewed baseline with normal replay on owned, private PostgreSQL databases."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import selectors
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema
from snapshot_catalog import read_catalog
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
exe, fixture = map(lambda name: str(Path(name).resolve()), sys.argv[1:])
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        "-h", str(socket), "-U", "framework_admin"]
name = "demo_initial_six"


def sql(database, statement):
    return subprocess.check_output([*psql, "-d", database, "-c", statement], text=True, timeout=12).strip()


def create(database):
    assert re.fullmatch(r"snap_[a-z_]+", database)
    sql("postgres", "CREATE DATABASE " + database + " OWNER framework_migrator TEMPLATE template0")
    sql(database, """REVOKE ALL ON SCHEMA public FROM PUBLIC; ALTER SCHEMA public OWNER TO framework_migrator;
                     GRANT USAGE ON SCHEMA public TO framework_app""")


def env(database, host=socket):
    uri = "postgresql:///?" + urlencode(dict(host=str(host), dbname=database, user="framework_migrator"))
    return dict(os.environ, FRAMEWORK_MIGRATION_DATABASE_URL=uri)


def cli(database, *args, code=0, environment=None):
    result = subprocess.run([exe, *args, "--json"], env=environment or env(database),
                            text=True, capture_output=True, timeout=20)
    assert result.returncode == code and not result.stderr, (args, result.returncode, result.stderr)
    reply = json.loads(result.stdout)
    assert reply["schema_version"] == 1 and reply["operation"] == args[0] and reply["ok"] == (code == 0)
    if args[0] == "migrate:bootstrap":
        assert (bootstrap_contract if code == 0 else error_envelope).accepts(reply)
        if code == 0:
            assert ("sql" in reply["data"]) == ("--pretend" in args)
    return reply["data"] if code == 0 else reply["error"]["code"]


# Schema lookup is offline and runs before any of the target databases exist.
bootstrap_contract = DiscoverySchema(cli("snap_demo", "schema", "migrate-bootstrap-v1")["document"])
error_envelope = DiscoverySchema(cli("snap_demo", "schema", "cli-output-v1")["document"])


def run(database, operation):
    subprocess.run([fixture, operation], env=env(database), check=True, timeout=25)


def empty(database):
    return sql(database, """SELECT to_regnamespace('framework_internal') IS NULL AND
                            NOT EXISTS (SELECT FROM pg_class WHERE relnamespace='public'::regnamespace)""") == "t"


for database in ("snap_long", "snap_replay", "snap_demo", "snap_demo_replay",
                 "snap_failure", "snap_refuse", "snap_race", "snap_unknown",
                 "snap_missing", "snap_one_shot", "snap_mixed"):
    create(database)

run("snap_failure", "drift-up")
run("snap_failure", "drift-down")
assert empty("snap_failure")
run("snap_failure", "failure")
assert empty("snap_failure")
assert cli("snap_failure", "migrate:bootstrap", name, code=3,
           environment=dict(env("snap_failure"), FRAMEWORK_ENV="production")) == "production_guard"
assert cli("snap_failure", "migrate:bootstrap", "unregistered", code=2) == "unknown_snapshot"

# A different schema, a function in an otherwise table-free namespace, a
# relation and a pre-existing framework namespace must all block admission.
for up, down in [
    ("CREATE SCHEMA other_data", "DROP SCHEMA other_data"),
    ("CREATE FOREIGN DATA WRAPPER unused NO HANDLER NO VALIDATOR", "DROP FOREIGN DATA WRAPPER unused"),
    ("CREATE LANGUAGE snapshot_language HANDLER pg_catalog.plpgsql_call_handler", "DROP LANGUAGE snapshot_language"),
    ("CREATE ACCESS METHOD snapshot_am TYPE TABLE HANDLER pg_catalog.heap_tableam_handler", "DROP ACCESS METHOD snapshot_am"),
    ("CREATE CAST (boolean AS date) WITH INOUT", "DROP CAST (boolean AS date)"),
    ("CREATE TRANSFORM FOR integer LANGUAGE SQL (TO SQL WITH FUNCTION pg_catalog.int4recv(internal))",
     "DROP TRANSFORM FOR integer LANGUAGE SQL"),
    ("ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public GRANT SELECT ON TABLES TO framework_app",
     "ALTER DEFAULT PRIVILEGES FOR ROLE framework_migrator IN SCHEMA public REVOKE SELECT ON TABLES FROM framework_app"),
    ("CREATE FUNCTION public.scratch() RETURNS integer LANGUAGE sql AS 'SELECT 1'", "DROP FUNCTION public.scratch()"),
    ("CREATE TABLE public.scratch(n integer)", "DROP TABLE public.scratch"),
    ("CREATE SCHEMA framework_internal AUTHORIZATION framework_migrator", "DROP SCHEMA framework_internal"),
    (f"CREATE SUBSCRIPTION unused CONNECTION 'host={socket} dbname=snap_refuse' PUBLICATION unused "
     "WITH (connect=false, create_slot=false, enabled=false, slot_name=NONE)", "DROP SUBSCRIPTION unused"),
]:
    sql("snap_refuse", up)
    for flags in ([], ["--pretend"]):
        assert cli("snap_refuse", "migrate:bootstrap", name, *flags, code=4) == "snapshot_target_not_empty"
    sql("snap_refuse", down)
assert empty("snap_refuse")

# This disposable database lacks a built-in namespace and contains no extra
# namespace. A forbidden-name check alone would accept it.
sql("snap_missing", "SET client_min_messages=warning; DROP SCHEMA information_schema CASCADE")
for flags in ([], ["--pretend"]):
    assert cli("snap_missing", "migrate:bootstrap", name, *flags, code=4) == "snapshot_target_not_empty"
assert empty("snap_missing")


run("snap_long", "bootstrap")
run("snap_replay", "replay")
long = read_catalog(sql, "snap_long")
assert long == read_catalog(sql, "snap_replay") and len(long["ledger"].splitlines()) == 129
assert json.loads(long["data.long_baseline"]) == {"key": 7}
for database in ("snap_long", "snap_replay"):
    run(database, "suffix")
assert read_catalog(sql, "snap_long") == read_catalog(sql, "snap_replay")
for database in ("snap_long", "snap_replay"):
    run(database, "rollback-suffix")
assert read_catalog(sql, "snap_long") == long

[discovered] = cli("snap_demo", "migrate:snapshots")
assert cli("snap_demo", "migrate:bootstrap", name, "--expect-checksum", "0"*64, code=4) == "snapshot_identity_changed"
assert empty("snap_demo")
preview = cli("snap_demo", "migrate:bootstrap", name, "--expect-checksum", discovered["checksum"], "--pretend")
assert preview["through"] == "20261204035959" and preview["migrations"] == 6
assert len(preview["sql"]) == preview["actions"] and re.fullmatch("[a-f0-9]{64}", preview["checksum"])
assert preview["checksum"] == "69887ab15ce2403f365f3dc452eb3825e58ef0051ab3145083721cc1cd850034"
for fields in ({"actions":0}, {"migrations":1025}, {"through":"invalid"}, {"checksum":"0"*63},
               {"sql":[]}, {"sql":[None]}, {"matches_manifest":True}):
    assert not bootstrap_contract.accepts({"schema_version":1, "operation":"migrate:bootstrap",
                                          "ok":True, "data":dict(preview, **fields)})
assert empty("snap_demo")
applied = cli("snap_demo", "migrate:bootstrap", name, "--expect-checksum", discovered["checksum"])
assert applied == {k: v for k, v in preview.items() if k != "sql"}
run("snap_demo_replay", "demo-replay")
demo = read_catalog(sql, "snap_demo")
assert demo == read_catalog(sql, "snap_demo_replay") and len(demo["ledger"].splitlines()) == 6
assert json.loads(demo["data.fw_session_gate"])["capacity"] == 256
assert cli("snap_demo", "migrate:bootstrap", name, code=4) == "snapshot_target_not_empty"
assert cli("snap_demo", "migrate:rollback", code=4) == "irreversible_migration"
assert read_catalog(sql, "snap_demo") == demo
for database in ("snap_demo", "snap_demo_replay"):
    assert len(cli(database, "migrate")) == 3
assert read_catalog(sql, "snap_demo") == read_catalog(sql, "snap_demo_replay")
assert [r["batch"] for r in cli("snap_demo", "migrate:status")] == [1]*6 + [2]*3

# A single normal application of all nine releases has one batch. Applying
# the six-release snapshot and later suffix is equivalent at the same cut only.
assert len(cli("snap_one_shot", "migrate")) == 9
one_shot, two_batches = read_catalog(sql, "snap_one_shot"), read_catalog(sql, "snap_demo")
assert [r["batch"] for r in cli("snap_one_shot", "migrate:status")] == [1]*9
assert {k:v for k,v in one_shot.items() if k != "ledger"} == {k:v for k,v in two_batches.items() if k != "ledger"}
assert [row.rsplit("|",1)[0] for row in one_shot["ledger"].splitlines()] == [
    row.rsplit("|",1)[0] for row in two_batches["ledger"].splitlines()]

def contender(database, *operation):
    return subprocess.run([exe, *operation, "--json"], env=env(database),
                          capture_output=True, text=True, timeout=20)

# Exercise the lock-timeout outcome deterministically before any database DDL.
with subprocess.Popen([*psql, "-d", "snap_race"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as holder:
    try:
        holder.stdin.write("SELECT true FROM pg_advisory_lock(18522069,1);\n")
        holder.stdin.flush()
        with selectors.DefaultSelector() as ready:
            ready.register(holder.stdout, selectors.EVENT_READ)
            assert ready.select(timeout=5)
        assert holder.stdout.readline().strip() == "t"
        assert cli("snap_race", "migrate:bootstrap", name, code=4) == "database_timeout"
        assert empty("snap_race")
    finally:
        holder.stdin.close()
        holder.wait(timeout=5)

with ThreadPoolExecutor(max_workers=2) as workers:
    racers = [workers.submit(contender, "snap_race", "migrate:bootstrap", name) for _ in range(2)]
    replies = sorted((r.result() for r in racers), key=lambda r: r.returncode)
assert [r.returncode for r in replies] == [0, 4]
# The loser can reach the fresh-target check after the first commit, or reach
# the migration lock's existing bounded wait while the winner is still working.
denial = json.loads(replies[1].stdout)["error"]["code"]
assert denial in {"snapshot_target_not_empty", "database_timeout"}, denial
assert cli("snap_race", "migrate:bootstrap", name, code=4) == "snapshot_target_not_empty"
assert read_catalog(sql, "snap_race") == demo
sql("snap_race", "UPDATE framework_internal.framework_migrations SET checksum=repeat('0',64) WHERE position=1")
assert cli("snap_race", "migrate:status", code=4) == "migration_drift"
assert cli("snap_race", "migrate:bootstrap", name, code=4) == "snapshot_target_not_empty"

# A normal migrate may legitimately apply the suffix after a winning bootstrap.
# Exactly one operation establishes the prefix. Observe durable rows and schema
# before issuing any further command.
with ThreadPoolExecutor(max_workers=2) as workers:
    b = workers.submit(contender, "snap_mixed", "migrate:bootstrap", name)
    m = workers.submit(contender, "snap_mixed", "migrate")
    boot, normal = b.result(), m.result()
if boot.returncode == 0:
    assert json.loads(boot.stdout)["data"] == applied
    if normal.returncode == 0:
        versions = [step["version"] for step in json.loads(normal.stdout)["data"]]
        assert versions == ["20261204040000", "20261204050000", "20261204060000"]
        assert read_catalog(sql, "snap_mixed") == two_batches
    else:
        assert normal.returncode == 4 and json.loads(normal.stdout)["error"]["code"] == "database_timeout"
        assert read_catalog(sql, "snap_mixed") == demo
else:
    assert boot.returncode == 4 and json.loads(boot.stdout)["error"]["code"] in {"database_timeout", "snapshot_target_not_empty"}
    assert normal.returncode == 0 and len(json.loads(normal.stdout)["data"]) == 9
    assert read_catalog(sql, "snap_mixed") == one_shot

# Lose only the COMMIT response, then reconcile using an independently opened
# direct client. There must be no empty-target acceptance on a retry.
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([exe, "migrate:bootstrap", name, "--json"], env=env("snap_unknown", socket.parent/"ack"),
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as process:
        try:
            assert gate.confirmed.wait(8)
            assert sql("snap_unknown", "SELECT count(*) FROM framework_internal.framework_migrations") == "6"
            gate.release.set()
            out, err = process.communicate(timeout=8)
            assert process.returncode == 4 and not err and json.loads(out)["error"]["code"] == "commit_unknown"
        finally:
            gate.release.set()
            if process.poll() is None:
                process.kill()
assert gate.selected == 1 and not gate.errors
assert read_catalog(sql, "snap_unknown") == demo
assert [r["state"] for r in cli("snap_unknown", "migrate:status")] == ["applied"]*6 + ["pending"]*3
print("Verified 129-migration snapshot/replay parity, compacted six-release schema/seeds, suffix batches, drift, rollback, competing bootstraps and lost commit acknowledgement.")
