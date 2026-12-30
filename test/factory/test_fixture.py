"""Exercise the installed fixture command only on the harness-owned local cluster."""
import concurrent.futures
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment
require_owned_environment()
exe = str(Path(sys.argv[1]).resolve())
env = os.environ.copy()
assert "FRAMEWORK_FIXTURE_DATABASE_URL" not in env and "FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL" not in env
socket = Path(env["FRAMEWORK_TEST_SOCKET"])
assert socket.name == "socket" and socket.parent.name.startswith("fwpg-")
def sql(role, statement, database="framework_test"):
    return subprocess.run([env["FRAMEWORK_TEST_PSQL"], "-XAtqw", "-v", "ON_ERROR_STOP=1",
                           "-h", str(socket), "-d", database, "-U", role],
                          input=statement, text=True, capture_output=True, check=True).stdout.strip()

env["FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL"] = env["FRAMEWORK_TEST_MIGRATION_URI"]
env["FRAMEWORK_FIXTURE_DATABASE_URL"] = "postgresql:///?" + urlencode(
    dict(user="framework_fixture", dbname="framework_test", host=str(socket)))

def command(*args, extra=None, error=None):
    parameters = dict(env)
    for key, value in (extra or {}).items():
        if value is None: parameters.pop(key, None)
        else: parameters[key] = value
    result = subprocess.run([exe, *args, "--json"], env=parameters, capture_output=True,
                            timeout=30, text=True)
    assert not result.stderr, result.stderr[:250]
    value = json.loads(result.stdout)
    assert value["schema_version"] == 1 and value["operation"] == args[0], value
    if error:
        assert result.returncode and value["error"]["code"] == error, value
        return
    assert result.returncode == 0 and value["ok"], value
    return value["data"]

opts = ["seed", "library", "--seed", "11", "--parents", "2", "--children", "2"]
offline = {"FRAMEWORK_FIXTURE_DATABASE_URL":None, "FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL":None}
catalog = command("inspect", extra=offline)
assert catalog["seeds"] == ["library"] and len(catalog["migrations"]) == 1
assert catalog["migrations"][0]["version"] == "20261204060000"
assert catalog["session_advisory_locks"] == {"migrate":"exclusive","migrate --pretend":"exclusive"}
private = socket.parent / "fixture-config-check"
private.mkdir(mode=0o700)
def migration_uri(directory):
    return "postgresql:///?" + urlencode(dict(host=str(directory),dbname="framework_test",user="framework_migrator"))
env["FIXTURE_CONFIG_CHECK"] = migration_uri(private)
env["FIXTURE_CONFIG_CHECK_DIR"] = str(private)
public = socket.parent / "fixture-public"
public.mkdir()
public.chmod(0o755)
alias = socket.parent / "fixture-symlink"
alias.symlink_to(socket, target_is_directory=True)
for invalid_dir in [public, alias]:
    command("migrate","--pretend",extra={"FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL":migration_uri(invalid_dir)},
            error="invalid_configuration")
for environment in [None, "production"]:
    secretless = dict(offline, FRAMEWORK_ENV=environment)
    command(*opts, extra=secretless, error="production_guard")
    command("migrate", extra=secretless, error="production_guard")
command(*opts, "--force", extra=dict(offline, FRAMEWORK_ENV="staging"), error="invalid_environment")
command("preview", *opts[1:], extra=offline)
command("preview", "unknown", extra=offline, error="unknown_seed")
command("preview", "library", "--parents", "256", "--children", "1", extra=offline, error="invalid_input")
command("preview", "library", "--parents=-1", extra=offline, error="invalid_input")
command("preview", "library", "--seed=-1", extra=offline, error="invalid_input")
assert len(command("migrate", "--pretend")) == 1
assert len(command("migrate", "--force", extra={"FRAMEWORK_ENV":"production"})) == 1
assert command("migrate") == []
# Each migration binary owns a different ledger in a dedicated database.
kit = str(Path(sys.argv[4]).resolve())
kit_catalog = json.loads(subprocess.check_output([kit,"inspect","--json"], env=env))["data"]
fixture_migration, = catalog["migrations"]
kit_same_version, = (row for row in kit_catalog["migrations"] if row["version"] == fixture_migration["version"])
assert kit_same_version["checksum"] != fixture_migration["checksum"]
against_fixtures = subprocess.run([kit,"migrate","--pretend","--json"], env=env, text=True, capture_output=True)
assert against_fixtures.returncode and json.loads(against_fixtures.stdout)["error"]["code"] == "migration_drift"
sql("framework_admin", "CREATE DATABASE kit_fixture_isolation OWNER framework_migrator")
kit_uri = "postgresql:///?" + urlencode(dict(host=str(socket),user="framework_migrator",dbname="kit_fixture_isolation"))
kit_env = dict(env, FRAMEWORK_MIGRATION_DATABASE_URL=kit_uri)
assert json.loads(subprocess.check_output([kit,"migrate","--json"],env=kit_env))["ok"]
command("migrate", extra={"FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL":kit_uri}, error="migration_error")
assert sql("framework_migrator", "SELECT to_regclass('public.fixture_shelves') IS NULL", "kit_fixture_isolation") == "t"
sql("framework_admin", "CREATE ROLE framework_fixture LOGIN; GRANT CONNECT ON DATABASE framework_test TO framework_fixture;")
sql("framework_migrator", Path(sys.argv[2]).read_text())
sql("framework_migrator", "ALTER SEQUENCE fixture_shelves_id_seq RESTART WITH 70;")
assert command(*opts, "--force", extra={"FRAMEWORK_ENV":"production"}) == {"inserted":6,"existing":0}
def snapshot():
    return sql("framework_migrator", """SELECT s.id,s.fixture_key,s.title,s.archived,b.id,b.fixture_key,b.title,b.shelf_id
      FROM fixture_books b JOIN fixture_shelves s ON s.id=b.shelf_id ORDER BY s.fixture_key,b.fixture_key""")
before = snapshot()
assert before.splitlines() == [
    "70|s11_0|Shelf s11_0|f|1|s11_0_b0|Book s11_0_b0|70",
    "70|s11_0|Shelf s11_0|f|2|s11_0_b1|Book s11_0_b1|70",
    "71|s11_1|Shelf s11_1|f|3|s11_1_b0|Book s11_1_b0|71",
    "71|s11_1|Shelf s11_1|f|4|s11_1_b1|Book s11_1_b1|71",
]
assert command(*opts) == {"inserted":0,"existing":6} and before == snapshot()
command(*opts, "--state", "archived", error="seed_conflict")
assert before == snapshot()
sql("framework_migrator","INSERT INTO fixture_shelves(fixture_key,title,archived) VALUES ('s12_2','held',true);")
command("seed","library","--seed","12","--parents","3","--children","1",error="seed_conflict")
assert sql("framework_migrator", "SELECT count(*) FROM fixture_shelves WHERE fixture_key LIKE 's12_%'") == "1"
assert before == snapshot()
def race(_):
    return command("seed","library","--seed","29","--parents","4","--children","2","--state","archived")
with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
    outcomes=list(pool.map(race, range(2)))
assert sorted((r["inserted"],r["existing"]) for r in outcomes) == [(0,12),(12,0)], outcomes
assert sql("framework_migrator", "SELECT count(*) FROM fixture_shelves WHERE fixture_key LIKE 's29_%' AND archived") == "4"
assert sql("framework_migrator", "SELECT count(*) FROM fixture_books b LEFT JOIN fixture_shelves s ON s.id=b.shelf_id WHERE s.id IS NULL") == "0"
assert sql("framework_migrator","SELECT count(*) FROM fixture_shelves WHERE fixture_key='s12_2' AND title='held'") == "1"
subprocess.run([str(Path(sys.argv[3]).resolve())], check=True, timeout=15, env=env)
assert sql("framework_migrator","SELECT count(*) FROM fixture_shelves WHERE fixture_key='budget'") == "0"
assert sql("framework_fixture", "SELECT has_table_privilege(current_user,'public.fixture_shelves','DELETE,UPDATE,TRUNCATE')") == "f"
with owned_gate() as gate, concurrent.futures.ThreadPoolExecutor(max_workers=1) as executor:
    gate_uri = "postgresql:///?" + urlencode(dict(host=str(socket.parent/"ack"), dbname="framework_test", user="framework_fixture"))
    gate.armed.set()
    task = executor.submit(command, "seed", "library", "--seed", "51", "--parents", "1", "--children", "1",
                           extra={"FRAMEWORK_FIXTURE_DATABASE_URL":gate_uri}, error="commit_unknown")
    try:
        assert gate.confirmed.wait(timeout=6)
        assert sql("framework_migrator","SELECT count(*) FROM fixture_books WHERE fixture_key='s51_0_b0'") == "1"
    finally:
        gate.release.set()
    task.result(timeout=6)
    assert gate.selected == 1 and not gate.errors
print("Verified offline fixture discovery, production guards, deterministic graph replay, actual parent keys, concurrent convergence, all-or-nothing conflicts and a lost commit acknowledgement.")
