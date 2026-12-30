"""Audit store v2 on the owned PostgreSQL harness: audit:install with a
bootstrap grant, both key pins and the installation identity, the fail-closed
refusal of a v1 store, and audit:upgrade.

agent-dev-03 Task 4. Each case is reported, so a red run names every failing
case. The audit and operator seeds are created per run by audit:key-init and
grant:key-init in private directories of the owned tree, and grants are
issued per case by framework-grant. Nothing secret is printed.
"""
import json
import os
import re
import secrets
import subprocess
import sys
import traceback
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
demo, grant_exe, fixture = (str(Path(arg).resolve()) for arg in sys.argv[1:4])
SCHEMA = DiscoverySchema(json.loads(Path(sys.argv[4]).read_text()))
NOTES = DiscoverySchema(json.loads(Path(sys.argv[5]).read_text()))
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
admin = os.environ["FRAMEWORK_TEST_ADMIN_URI"]
APPLICATION, VERSION = "framework-demo", "0.1.0-dev"
HEX32 = re.compile(r"[0-9a-f]{32}")
HEX96 = re.compile(r"[0-9a-f]{96}")


def uri(user, database="framework_test"):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname=database, user=user))


def private(name):
    path = root / name
    path.mkdir(mode=0o700)
    path.chmod(0o700)
    return path


keys = private("audit-keys")
operator_keys = private("operator-keys")
operator_public_dir = private("operator-public")
grant_dir = private("grants")
BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
AUDIT = dict(BASE, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(keys / "audit.seed"),
             FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(keys / "audit.pub"),
             FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(operator_public_dir / "operator.pub"))


def env(base, **changes):
    settings = dict(base)
    for key, value in changes.items():
        if value is None:
            settings.pop(key, None)
        else:
            settings[key] = value
    return settings


def run(executable, *args, settings=None):
    return subprocess.run([executable, *args], env=settings or AUDIT, cwd=str(root), capture_output=True,
                          timeout=120)


def cli(*args, settings=None, code=0, schema=SCHEMA):
    result = run(demo, *args, "--json", settings=settings)
    assert result.returncode == code, (args, result.returncode, result.stdout[-400:], result.stderr[-300:])
    reply = json.loads(result.stdout)
    if schema is not None:
        assert schema.accepts(reply), reply
    return reply


def error(*args, settings=None, code=4, schema=SCHEMA):
    return cli(*args, settings=settings, code=code, schema=schema)["error"]["code"]


def database_psql(database, statement, role="ADMIN"):
    if role == "ADMIN":
        url = admin.replace("dbname=framework_test", f"dbname={database}")
    else:
        url = uri("framework_migrator", database)
    out = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1", url],
                         input=statement, capture_output=True, text=True, timeout=30)
    assert out.returncode == 0, out.stderr[-400:]
    return out.stdout.strip()


def fresh_database(name):
    database_psql("framework_test", f"CREATE DATABASE {name} OWNER framework_migrator TEMPLATE template0")
    database_psql(name, f"""REVOKE ALL ON DATABASE {name} FROM PUBLIC;
        GRANT CONNECT ON DATABASE {name} TO framework_audit_writer, framework_audit_reader, framework_app;
        REVOKE ALL ON SCHEMA public FROM PUBLIC; ALTER SCHEMA public OWNER TO framework_migrator;""")
    return env(AUDIT, FRAMEWORK_MIGRATION_DATABASE_URL=uri("framework_migrator", name),
               FRAMEWORK_DATABASE_URL=uri("framework_app", name),
               FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer", name),
               FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader", name))


def state(database):
    """Everything a refused command must leave unchanged."""
    def maybe(relation, query):
        exists = database_psql(database, f"SELECT to_regclass('{relation}') IS NOT NULL")
        return database_psql(database, query) if exists == "t" else "absent"
    return (
        maybe("framework_internal.framework_audit_migrations",
              "SELECT coalesce(string_agg(version || ':' || batch, ',' ORDER BY version), '') "
              "FROM framework_internal.framework_audit_migrations"),
        maybe("framework_internal.framework_migrations",
              "SELECT coalesce(string_agg(version, ',' ORDER BY version), '') FROM framework_internal.framework_migrations"),
        maybe("public.fw_audit_entry", "SELECT count(*) || ':' || coalesce(max(position), 0) FROM fw_audit_entry"),
        maybe("public.fw_audit_head", "SELECT row_to_json(h)::text FROM fw_audit_head h"),
        maybe("public.fw_operator_grant_use", "SELECT count(*) FROM fw_operator_grant_use"),
        maybe("public.notes", "SELECT count(*) FROM notes"),
        database_psql(database, "SELECT count(*) FROM information_schema.columns WHERE table_schema = 'public'"),
    )


def entries(database):
    rows = database_psql(database, "SELECT position, operation, environment, phase, coalesce(outcome, '-'), "
                                   "message_version, coalesce(\"grant\", '-'), coalesce(grant_key, '-'), trace "
                                   "FROM fw_audit_entry ORDER BY position")
    return [tuple(line.split("|")) for line in rows.splitlines()] if rows else []


def issue(operation, *args, installation="-", grant_class="migration", lifetime="600", operator=None):
    path = grant_dir / f"grant-{secrets.token_hex(6)}.txt"
    result = run(grant_exe, "grant:issue", "--json", "--application", APPLICATION, "--app-version", VERSION,
                 "--operation", operation, "--class", grant_class, "--installation", installation,
                 "--lifetime-s", lifetime, "--uses", "1", "--output", str(path), "--", *args,
                 settings=env(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator or operator_keys / "operator.seed")))
    assert result.returncode == 0, result.stdout[-300:] + result.stderr[-300:]
    return path, json.loads(result.stdout)["data"]["grant"]


def granted(args, installation, grant_class="read"):
    """[args] with a fresh single-use grant for exactly them (and --json,
    which cli appends) bound to [installation]."""
    path, _ = issue(args[0], *args[1:], "--json", installation=installation, grant_class=grant_class)
    return [*args, "--grant", str(path)]


def shifted(operation, *args, installation="-", shift_ms=30000):
    """A single-use migration grant signed with the operator seed whose
    window starts [shift_ms] after the local clock: within the 60 s local
    skew, but not yet valid by database time."""
    path = grant_dir / f"shifted-{secrets.token_hex(6)}.txt"
    result = run(fixture, "issue-shifted", str(path), secrets.token_hex(16), operation, installation,
                 str(shift_ms), *args, settings=env(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed")))
    assert result.returncode == 0 and result.stdout == b"issued\n", result.stderr[-300:]
    return path


def write_public(path, public):
    path.write_text(public + "\n")
    path.chmod(0o644)


failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            line = traceback.extract_tb(failure.__traceback__)[-1].lineno
            print(f"FAIL {name} (line {line}): {type(failure).__name__}: {str(failure)[:500]}", flush=True)
        return function
    return register


# Logins, the audit seed and the operator seed.
catalog.psql("ADMIN", "CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader")
setup = cli("audit:key-init", schema=None)
write_public(keys / "audit.pub", setup["data"]["public_key"])
created = run(grant_exe, "grant:key-init", "--json",
              settings=env(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed")))
assert created.returncode == 0, created.stderr
write_public(operator_public_dir / "operator.pub", json.loads(created.stdout)["data"]["public_key"])
other_keys = private("other-operator-keys")
created = run(grant_exe, "grant:key-init", "--json",
              settings=env(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(other_keys / "operator.seed")))
assert created.returncode == 0, created.stderr
write_public(operator_public_dir / "other.pub", json.loads(created.stdout)["data"]["public_key"])
INSTALL_ARGS = ("--force", "--json")
FRESH = fresh_database("audit_fresh")


@case("audit:install refuses a missing, foreign, mismatched or unsigned bootstrap grant with no effect")
def _():
    before = state("audit_fresh")
    assert error("audit:install", "--force", settings=FRESH, code=3) == "grant_required"
    foreign, _ = issue("audit:install", *INSTALL_ARGS, operator=other_keys / "operator.seed")
    assert error("audit:install", "--force", "--grant", str(foreign), settings=FRESH, code=3) == "grant_invalid"
    for args, kwargs in [
            (("audit:install", "--force"), {}),  # another argv
            (("audit:upgrade", *INSTALL_ARGS), {"installation": "0" * 32}),  # another operation
            (("audit:install", *INSTALL_ARGS), {"installation": "0" * 32})]:  # not a bootstrap grant
        path, _ = issue(*args, **kwargs)
        assert error("audit:install", "--force", "--grant", str(path), settings=FRESH, code=3) == "grant_mismatch", args
    forged = grant_dir / "forged.txt"
    path, _ = issue("audit:install", *INSTALL_ARGS)
    forged.write_bytes(path.read_bytes().replace(b"uses=1", b"uses=2"))
    forged.chmod(0o600)
    assert error("audit:install", "--force", "--grant", str(forged), settings=FRESH, code=3) == "grant_invalid"
    assert error("audit:install", "--force", "--grant", str(grant_dir / "absent.txt"), settings=FRESH,
                 code=3) == "grant_invalid"
    # Without --force the guard refuses first, and the grant is not consumed.
    assert error("audit:install", "--grant", str(path), settings=FRESH, code=3) == "production_guard"
    assert error("audit:install", "--force", "--grant", str(path),
                 settings=env(FRESH, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=None), code=2) == "missing_configuration"
    # An operator key equal to the audit key is refused before anything else.
    assert error("audit:install", "--force", "--grant", str(path),
                 settings=env(FRESH, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "audit.pub"))) == \
        "operator_key_reused"
    assert state("audit_fresh") == before


@case("audit:install requires a bootstrap grant and pins both keys")
def _():
    path, grant = issue("audit:install", *INSTALL_ARGS)
    data = cli("audit:install", "--force", "--grant", str(path), settings=FRESH)["data"]
    assert data["status"] == "installed" and data["head"] == {"position": 1, "capacity": 4096}, data
    assert [m["name"] for m in data["migrations"]] == ["create_operator_audit", "provision_demo_audit",
                                                      "add_audit_key_pin", "add_operator_grants"], data
    assert HEX96.fullmatch(data["key_pin"]) and HEX96.fullmatch(data["operator_key_pin"])
    assert data["key_pin"] != data["operator_key_pin"]
    assert HEX32.fullmatch(data["installation"]) and data["environment"] == "production", data
    head = database_psql("audit_fresh", "SELECT key_fingerprint, operator_key_fingerprint, installation, "
                                        "installation_environment FROM fw_audit_head").split("|")
    assert head == [data["key_pin"], data["operator_key_pin"], data["installation"], "production"], head
    (first,) = entries("audit_fresh")
    assert first == ("1", "audit:install", "production", "outcome", "succeeded", "2", grant,
                     "framework-operator-1", data["installation"]), first
    assert database_psql("audit_fresh", "SELECT \"grant\" || ':' || ordinal || ':' || position "
                                        "FROM fw_operator_grant_use") == f"{grant}:1:1"
    # A store with an installation needs a read grant bound to it (spec
    # Decision 11, Amendment 2); verification consumes and records nothing.
    assert error("audit:verify", settings=FRESH, code=3) == "grant_required"
    reply = cli(*granted(["audit:verify"], data["installation"]), settings=FRESH)
    assert reply["data"] == {"verified": 1, "head": {"position": 1, "capacity": 4096},
                             "installation": data["installation"]}, reply
    # A rerun is refused before the grant is looked at.
    again, _ = issue("audit:install", *INSTALL_ARGS)
    assert error("audit:install", "--force", "--grant", str(again), settings=FRESH) == "audit_store_exists"
    assert error("audit:install", "--force", "--grant", str(path), settings=FRESH) == "audit_store_exists"


@case("audit:install in development and test needs no grant and refuses one")
def _():
    settings = env(fresh_database("audit_local"), FRAMEWORK_ENV="test")
    path, _ = issue("audit:install", *INSTALL_ARGS)
    before = state("audit_local")
    assert error("audit:install", "--grant", str(path), settings=settings, code=3) == "grant_invalid"
    assert state("audit_local") == before
    data = cli("audit:install", settings=settings)["data"]
    assert data["environment"] == "test" and data["head"]["position"] == 1, data
    assert database_psql("audit_local", "SELECT count(*) FROM fw_operator_grant_use") == "0"
    assert entries("audit_local")[0][1:8] == ("audit:install", "test", "outcome", "succeeded", "2", "-", "-")


@case("an audited append whose environment differs from the installation is refused with no effect")
def _():
    path, _ = issue("audit:install", *INSTALL_ARGS)
    before = state("audit_fresh")
    for environment in ("test", "development"):
        assert error("notes:create", "local", settings=env(FRESH, FRAMEWORK_ENV=environment),
                     schema=NOTES) == "audit_unavailable", environment
    assert state("audit_fresh") == before


def v1_store(name, migrations=3, pin_override=None):
    """A store installed by a binary before add_operator_grants: the first
    three (or [migrations]) pinned audit-store migrations under the audit
    ledger, the v1 grants, the audit key pin ([pin_override] instead, when
    given; none when the pin column is not applied) and a signed v1 install
    entry. A v1 head past position 0 must hold a pin (fw_audit_head_pinned)."""
    settings = fresh_database(name)
    applied = cli("migrate", settings=env(settings, FRAMEWORK_ENV="test", FRAMEWORK_AUDIT_KEY_FILE=None,
                                          FRAMEWORK_AUDIT_WRITER_DATABASE_URL=None), schema=None)
    assert applied["ok"], applied
    assert run(fixture, "v1-store", str(migrations), settings=settings).stdout == b"v1 store\n"
    trace = secrets.token_hex(16)
    now = database_psql(name, "SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")
    forged = run(fixture, "forge-v1-install", trace, now, settings=settings)
    assert forged.returncode == 0, forged.stderr[-300:]
    pin, time_ms, operation, effect, environment, phase, key_id, signature = forged.stdout.decode().strip().split("|")
    database_psql(name, f"""
        GRANT USAGE ON SCHEMA public TO framework_audit_writer, framework_audit_reader;
        GRANT INSERT ON public.fw_audit_entry TO framework_audit_writer;
        GRANT SELECT, UPDATE (position, last_signature, last_time_ms) ON public.fw_audit_head
          TO framework_audit_writer;
        GRANT SELECT ON public.fw_audit_entry, public.fw_audit_head TO framework_audit_reader;
        {f"UPDATE fw_audit_head SET key_fingerprint = '{pin_override or pin}';" if migrations >= 3 else ""}
        INSERT INTO fw_audit_entry (position, time_ms, application, version, operation, effect_kind, environment,
          phase, outcome, code, exit_status, trace, login, key_id, signature)
        VALUES (1, {time_ms}, '{APPLICATION}', '{VERSION}', '{operation}', '{effect}', '{environment}', '{phase}',
          'succeeded', NULL, 0, '{trace}', 'framework_audit_writer', '{key_id}', '{signature}');
        UPDATE fw_audit_head SET position = 1, last_signature = '{signature}', last_time_ms = {time_ms};
        """, role="MIGRATION")
    database_psql(name, "GRANT USAGE ON SCHEMA public TO framework_app;" + catalog.NOTES_GRANTS, role="MIGRATION")
    return settings, trace


V1, V1_TRACE = None, None


@case("an unupgraded v1 store refuses production commands with grant_unavailable")
def _():
    global V1, V1_TRACE
    V1, V1_TRACE = v1_store("audit_v1")
    reply = cli("audit:verify", settings=V1)
    assert reply["data"] == {"verified": 1, "head": {"position": 1, "capacity": 4096}, "installation": V1_TRACE}, reply
    before = state("audit_v1")
    # Without a grant every production database command is grant_required
    # (spec Decision 10, step 5); with a grant naming the installation, the
    # unupgraded store refuses it as grant_unavailable before any effect.
    for args, grant_class in ((["notes:create", "--force", "body"], "write"),
                              (["notes:delete", "--force", "1"], "write")):
        assert error(*args, settings=V1, code=3, schema=NOTES) == "grant_required", args
        reply = cli(*granted(args, V1_TRACE, grant_class), settings=V1, code=4, schema=NOTES)
        assert reply["error"]["code"] == "grant_unavailable", (args, reply)
    for args in (["migrate", "--force"], ["migrate:rollback", "--force"]):
        assert error(*args, settings=V1, code=3, schema=None) == "grant_required", args
        assert error(*granted(args, V1_TRACE, "migration"), settings=V1, schema=None) == "grant_unavailable", args
    # Development and test with the audit configured fail closed as unavailable.
    assert error("notes:create", "body", settings=env(V1, FRAMEWORK_ENV="test"), schema=NOTES) == "audit_unavailable"
    assert state("audit_v1") == before
    # Reads and --pretend previews are production database commands too
    # (spec Amendment 1): refused before any effect, each in its contract.
    for args in (["notes:list"], ["notes:find", "1"], ["db:show"], ["db:table", "notes"], ["migrate:status"],
                 ["migrate", "--pretend"], ["migrate:rollback", "--pretend"], ["ops:status"]):
        reply = cli(*granted(args, V1_TRACE), settings=V1, code=4, schema=None)
        assert reply["error"]["code"] == "grant_unavailable", (args, reply)
        contract = cli("schema", "--operation", args[0], schema=None)["data"]["document"]
        assert DiscoverySchema(contract).accepts(reply), (args, reply)
    for environment in ("test", "development"):
        reply = cli("notes:list", settings=env(V1, FRAMEWORK_ENV=environment), code=4, schema=NOTES)
        assert reply["error"]["code"] == "audit_unavailable", (environment, reply)
        reply = cli("db:show", settings=env(V1, FRAMEWORK_ENV=environment), code=4, schema=None)
        assert reply["error"]["code"] == "audit_unavailable", (environment, reply)
    # audit:verify stays available without a grant: it is how the operator
    # reads the installation that the upgrade grant names (Amendment 2). A
    # presented grant is still checked, but neither bound nor consumed.
    assert cli("audit:verify", settings=V1)["data"]["installation"] == V1_TRACE
    assert cli(*granted(["audit:verify"], secrets.token_hex(16)), settings=V1)["data"]["installation"] == V1_TRACE
    forged = grant_dir / "forged-verify.txt"
    forged.write_text("framework.grant.v1\nissuer=framework-operator-1")
    forged.chmod(0o600)
    assert error("audit:verify", "--grant", str(forged), settings=V1, code=3) == "grant_invalid"
    assert state("audit_v1") == before


@case("audit:upgrade with a wrong installation is grant_mismatch with no effect")
def _():
    before = state("audit_v1")
    upgrade_args = ("--force", "--json")
    assert error("audit:upgrade", "--force", settings=V1, code=3) == "grant_required"
    wrong, _ = issue("audit:upgrade", *upgrade_args, installation=secrets.token_hex(16))
    assert error("audit:upgrade", "--force", "--grant", str(wrong), settings=V1, code=3) == "grant_mismatch"
    bootstrap, _ = issue("audit:install", *INSTALL_ARGS)
    assert error("audit:upgrade", "--force", "--grant", str(bootstrap), settings=V1, code=3) == "grant_mismatch"
    write, _ = issue("audit:upgrade", *upgrade_args, installation=V1_TRACE, grant_class="write")
    assert error("audit:upgrade", "--force", "--grant", str(write), settings=V1, code=3) == "grant_mismatch"
    right, _ = issue("audit:upgrade", *upgrade_args, installation=V1_TRACE)
    assert error("audit:upgrade", "--grant", str(right), settings=V1, code=3) == "production_guard"
    # In development and test the installation-environment refusal renders as
    # audit_unavailable, as the gate renders it.
    for environment in ("test", "development"):
        assert error("audit:upgrade", "--force", settings=env(V1, FRAMEWORK_ENV=environment)) == \
            "audit_unavailable", environment
    assert error("audit:upgrade", "--force", "--grant", str(right),
                 settings=env(V1, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "audit.pub"))) == \
        "operator_key_reused"
    assert state("audit_v1") == before


@case("install and upgrade judge the grant window by database time and change nothing outside it")
def _():
    settings = fresh_database("audit_time")
    before = state("audit_time")
    path = shifted("audit:install", *INSTALL_ARGS)
    assert error("audit:install", "--force", "--grant", str(path), settings=settings, code=3) == "grant_expired"
    assert state("audit_time") == before
    upgradable, trace = v1_store("audit_v1_time")
    before = state("audit_v1_time")
    path = shifted("audit:upgrade", "--force", "--json", installation=trace)
    assert error("audit:upgrade", "--force", "--grant", str(path), settings=upgradable, code=3) == "grant_expired"
    assert state("audit_v1_time") == before


@case("audit:upgrade refuses a store that needs more than add_operator_grants or pins another audit key")
def _():
    for name, kwargs, code in (("audit_v1_old", {"migrations": 2}, "audit_store_unsupported"),
                               ("audit_v1_other_pin", {"pin_override": "a" * 96}, "audit_upgrade_failed")):
        settings, trace = v1_store(name, **kwargs)
        before = state(name)
        path, _ = issue("audit:upgrade", "--force", "--json", installation=trace)
        assert error("audit:upgrade", "--force", "--grant", str(path), settings=settings) == code, name
        assert state(name) == before, name


@case("a faulted upgrade entry keeps production closed until a rerun records it")
def _():
    settings, trace = v1_store("audit_v1_fault")
    database_psql("audit_v1_fault", """CREATE FUNCTION fixture_fault() RETURNS trigger LANGUAGE plpgsql AS
        $$BEGIN RAISE EXCEPTION 'fixture fault'; END$$;
        CREATE TRIGGER fixture_fault BEFORE INSERT ON fw_audit_entry FOR EACH ROW EXECUTE FUNCTION fixture_fault()""")
    try:
        path, _ = issue("audit:upgrade", "--force", "--json", installation=trace)
        reply = cli("audit:upgrade", "--force", "--grant", str(path), settings=settings, code=4)
        assert reply["error"]["code"] == "audit_upgrade_incomplete", reply
    finally:
        database_psql("audit_v1_fault", "DROP TRIGGER fixture_fault ON fw_audit_entry; DROP FUNCTION fixture_fault()")
    assert database_psql("audit_v1_fault", "SELECT installation FROM fw_audit_head") == trace
    assert len(entries("audit_v1_fault")) == 1
    # Upgraded but unrecorded: production stays closed, writes and reads.
    before = state("audit_v1_fault")
    reply = cli(*granted(["notes:create", "--force", "body"], trace, "write"), settings=settings, code=4,
                schema=NOTES)
    assert reply["error"]["code"] == "grant_unavailable", reply
    assert error(*granted(["notes:list"], trace), settings=settings, schema=NOTES) == "grant_unavailable"
    assert error(*granted(["migrate", "--force"], trace, "migration"), settings=settings,
                 schema=None) == "grant_unavailable"
    assert state("audit_v1_fault") == before
    # A rerun with a fresh grant appends only the upgrade entry.
    again, grant = issue("audit:upgrade", "--force", "--json", installation=trace)
    data = cli("audit:upgrade", "--force", "--grant", str(again), settings=settings)["data"]
    assert data["status"] == "resumed" and data["installation"] == trace, data
    assert [m["name"] for m in data["migrations"]] == ["add_operator_grants"], data
    assert data["head"]["position"] == 2, data
    first, second = entries("audit_v1_fault")
    assert second[1:8] == ("audit:upgrade", "production", "outcome", "succeeded", "2", grant,
                           "framework-operator-1"), second
    assert database_psql("audit_v1_fault", "SELECT \"grant\" || ':' || ordinal || ':' || position "
                                           "FROM fw_operator_grant_use") == f"{grant}:1:2"
    assert cli(*granted(["notes:create", "--force", "after resume"], trace, "write"), settings=settings,
               schema=NOTES)["ok"]
    assert cli(*granted(["audit:verify"], trace), settings=settings)["data"]["verified"] == 4
    final, _ = issue("audit:upgrade", "--force", "--json", installation=trace)
    before = state("audit_v1_fault")
    assert error("audit:upgrade", "--force", "--grant", str(final), settings=settings) == "audit_store_current"
    assert state("audit_v1_fault") == before


@case("audit:upgrade upgrades a v1 chain and verify accepts v1 then v2")
def _():
    path, grant = issue("audit:upgrade", "--force", "--json", installation=V1_TRACE)
    data = cli("audit:upgrade", "--force", "--grant", str(path), settings=V1)["data"]
    assert data["status"] == "upgraded" and data["installation"] == V1_TRACE, data
    assert [m["name"] for m in data["migrations"]] == ["add_operator_grants"], data
    assert data["head"] == {"position": 2, "capacity": 4096} and HEX96.fullmatch(data["operator_key_pin"]), data
    ledger = database_psql("audit_v1", "SELECT string_agg(version || ':' || batch, ',' ORDER BY version) "
                                       "FROM framework_internal.framework_audit_migrations")
    assert ledger.split(",")[:3] == [v + ":1" for v in ("20261207010000", "20261207020000", "20261207111020")]
    assert ledger.split(",")[3].endswith(":2") and len(ledger.split(",")) == 4, ledger
    head = database_psql("audit_v1", "SELECT installation, installation_environment, operator_key_fingerprint "
                                     "FROM fw_audit_head").split("|")
    assert head == [V1_TRACE, "production", data["operator_key_pin"]], head
    first, second = entries("audit_v1")
    assert first[1:8] == ("audit:install", "production", "outcome", "succeeded", "1", "-", "-"), first
    assert second[1:8] == ("audit:upgrade", "production", "outcome", "succeeded", "2", grant,
                           "framework-operator-1"), second
    assert database_psql("audit_v1", "SELECT \"grant\" || ':' || ordinal || ':' || position "
                                     "FROM fw_operator_grant_use") == f"{grant}:1:2"
    reply = cli(*granted(["audit:verify"], V1_TRACE), settings=V1)
    assert reply["data"] == {"verified": 2, "head": {"position": 2, "capacity": 4096}, "installation": V1_TRACE}
    # A rerun after success is refused, with no effect.
    before = state("audit_v1")
    again, _ = issue("audit:upgrade", "--force", "--json", installation=V1_TRACE)
    assert error("audit:upgrade", "--force", "--grant", str(again), settings=V1) == "audit_store_current"
    assert state("audit_v1") == before
    # Granted production writes run again, as v2 entries carrying the grant.
    write = granted(["notes:create", "--force", "after upgrade"], V1_TRACE, "write")
    assert cli(*write, settings=V1, schema=NOTES)["ok"]
    nonce = Path(write[-1]).read_text().split("\ngrant=")[1].split("\n")[0]
    added = entries("audit_v1")[2:]
    assert [(e[1], e[3], e[5], e[6]) for e in added] == [("notes:create", "intent", "2", nonce),
                                                        ("notes:create", "outcome", "2", nonce)], added
    assert cli(*granted(["audit:verify"], V1_TRACE), settings=V1)["data"]["verified"] == 4


def writer_reads_grant(database):
    return database_psql(database, "SELECT has_column_privilege('framework_audit_writer', 'public.fw_audit_entry', "
                                   "'grant', 'SELECT')")


def repair_store(name):
    """A store installed by an earlier binary: its writer lacks SELECT
    ("grant") on the entry table, which the checkout now requires, so every
    granted command fails closed."""
    settings = fresh_database(name)
    assert cli("migrate", settings=env(settings, FRAMEWORK_ENV="test", FRAMEWORK_AUDIT_KEY_FILE=None,
                                       FRAMEWORK_AUDIT_WRITER_DATABASE_URL=None), schema=None)["ok"]
    database_psql(name, "GRANT USAGE ON SCHEMA public TO framework_app;" + catalog.NOTES_GRANTS, role="MIGRATION")
    path, _ = issue("audit:install", *INSTALL_ARGS)
    installation = cli("audit:install", "--force", "--grant", str(path), settings=settings)["data"]["installation"]
    degrade(name)
    return settings, installation


def degrade(name):
    database_psql(name, 'REVOKE SELECT ("grant") ON public.fw_audit_entry FROM framework_audit_writer',
                  role="MIGRATION")
    assert writer_reads_grant(name) == "f"


def uses(name):
    """The use rows after the installation's bootstrap use at position 1."""
    return database_psql(name, "SELECT coalesce(string_agg(\"grant\" || ':' || ordinal || ':' || position, ',' "
                               "ORDER BY position), '') FROM fw_operator_grant_use WHERE position > 1")


@case("audit:upgrade re-applies the writer grants of a current store that predates them and records it")
def _():
    settings, installation = repair_store("audit_repair")
    write = granted(["notes:create", "--force", "after repair"], installation, "write")
    before = state("audit_repair")
    assert error(*write, settings=settings, schema=NOTES) == "audit_unavailable"
    # Without a grant, with another installation, a write grant or without
    # --force nothing changes, the privilege included.
    assert error("audit:upgrade", "--force", settings=settings, code=3) == "grant_required"
    wrong, _ = issue("audit:upgrade", "--force", "--json", installation=secrets.token_hex(16))
    assert error("audit:upgrade", "--force", "--grant", str(wrong), settings=settings, code=3) == "grant_mismatch"
    other, _ = issue("audit:upgrade", "--force", "--json", installation=installation, grant_class="write")
    assert error("audit:upgrade", "--force", "--grant", str(other), settings=settings, code=3) == "grant_mismatch"
    path, grant = issue("audit:upgrade", "--force", "--json", installation=installation)
    assert error("audit:upgrade", "--grant", str(path), settings=settings, code=3) == "production_guard"
    expired = shifted("audit:upgrade", "--force", "--json", installation=installation)
    assert error("audit:upgrade", "--force", "--grant", str(expired), settings=settings, code=3) == "grant_expired"
    assert state("audit_repair") == before and writer_reads_grant("audit_repair") == "f"
    # A writer that also holds an excess privilege is refused before any
    # privilege changes: no grant is applied, no entry is written and the
    # grant is not consumed.
    database_psql("audit_repair", "GRANT DELETE ON public.fw_audit_entry TO framework_audit_writer", role="MIGRATION")
    excess = state("audit_repair")
    assert error("audit:upgrade", "--force", "--grant", str(path), settings=settings) == "unsafe_database_role"
    assert state("audit_repair") == excess and writer_reads_grant("audit_repair") == "f"
    assert uses("audit_repair") == "" and len(entries("audit_repair")) == 1
    # Without the excess privilege, the still-missing grant is repaired: the
    # intent consumes the grant before the grants are applied, and the
    # outcome carries it.
    database_psql("audit_repair", "REVOKE DELETE ON public.fw_audit_entry FROM framework_audit_writer",
                  role="MIGRATION")
    reply = cli("audit:upgrade", "--force", "--grant", str(path), settings=settings)
    data = reply["data"]
    assert data["status"] == "repaired" and data["installation"] == installation, data
    assert [m["name"] for m in data["migrations"]] == ["create_operator_audit", "provision_demo_audit",
                                                      "add_audit_key_pin", "add_operator_grants"], data
    assert data["head"] == {"position": 3, "capacity": 4096} and HEX96.fullmatch(data["operator_key_pin"]), data
    assert writer_reads_grant("audit_repair") == "t"
    ledger = database_psql("audit_repair", "SELECT string_agg(version || ':' || batch, ',' ORDER BY version) "
                                           "FROM framework_internal.framework_audit_migrations")
    assert ledger.split(",") and all(row.endswith(":1") for row in ledger.split(",")), ledger
    first, intent, outcome = entries("audit_repair")
    assert intent[1:8] == ("audit:upgrade", "production", "intent", "-", "2", grant, "framework-operator-1"), intent
    assert outcome[1:8] == ("audit:upgrade", "production", "outcome", "succeeded", "2", grant,
                            "framework-operator-1"), outcome
    assert intent[8] == outcome[8], (intent, outcome)
    assert uses("audit_repair") == f"{grant}:1:2"
    # The store admits granted work again, and verification accepts the
    # repair entries and their use row.
    assert cli(*granted(["notes:create", "--force", "after repair"], installation, "write"), settings=settings,
               schema=NOTES)["ok"]
    assert cli(*granted(["audit:verify"], installation), settings=settings)["data"]["verified"] == 5
    # The same grant is spent: replayed on a store that has lost the
    # privilege again, it is grant_exhausted before any privilege changes.
    degrade("audit_repair")
    before = state("audit_repair")
    assert error("audit:upgrade", "--force", "--grant", str(path), settings=settings, code=3) == "grant_exhausted"
    assert state("audit_repair") == before and writer_reads_grant("audit_repair") == "f"
    # A fresh grant repairs it again, and a rerun on an exact store is
    # current.
    again, second = issue("audit:upgrade", "--force", "--json", installation=installation)
    assert cli("audit:upgrade", "--force", "--grant", str(again), settings=settings)["data"]["head"]["position"] == 7
    assert writer_reads_grant("audit_repair") == "t"
    assert uses("audit_repair").split(",")[-1] == f"{second}:1:6"
    before = state("audit_repair")
    assert error("audit:upgrade", "--force", "--grant", str(again), settings=settings) == "audit_store_current"
    third, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
    assert error("audit:upgrade", "--force", "--grant", str(third), settings=settings) == "audit_store_current"
    assert state("audit_repair") == before


@case("a repair never applies grants without its recorded intent, and a failed one keeps the store closed")
def _():
    settings, installation = repair_store("audit_repair_fault")
    # The grants fail after the intent consumed the grant: the store stays
    # closed (the writer still fails the exact check), and the intent is
    # recorded without an outcome.
    database_psql("audit_repair_fault", """CREATE FUNCTION fixture_no_grant() RETURNS event_trigger
        LANGUAGE plpgsql AS $$BEGIN RAISE EXCEPTION 'fixture fault'; END$$;
        CREATE EVENT TRIGGER fixture_no_grant ON ddl_command_start WHEN TAG IN ('GRANT')
        EXECUTE FUNCTION fixture_no_grant()""")
    try:
        path, grant = issue("audit:upgrade", "--force", "--json", installation=installation)
        assert error("audit:upgrade", "--force", "--grant", str(path), settings=settings) == "audit_upgrade_failed"
    finally:
        database_psql("audit_repair_fault", "DROP EVENT TRIGGER fixture_no_grant; DROP FUNCTION fixture_no_grant()")
    assert writer_reads_grant("audit_repair_fault") == "f"
    first, intent = entries("audit_repair_fault")
    assert intent[1:8] == ("audit:upgrade", "production", "intent", "-", "2", grant, "framework-operator-1"), intent
    assert uses("audit_repair_fault") == f"{grant}:1:2"
    before = state("audit_repair_fault")
    write = granted(["notes:create", "--force", "closed"], installation, "write")
    assert error(*write, settings=settings, schema=NOTES) == "audit_unavailable"
    assert state("audit_repair_fault") == before
    # The outcome fails after the grants were applied: the repair is
    # recorded by its intent, which precedes the grants.
    database_psql("audit_repair_fault", """CREATE FUNCTION fixture_fault() RETURNS trigger LANGUAGE plpgsql AS
        $$BEGIN IF NEW.phase = 'outcome' THEN RAISE EXCEPTION 'fixture fault'; END IF; RETURN NEW; END$$;
        CREATE TRIGGER fixture_fault BEFORE INSERT ON fw_audit_entry FOR EACH ROW EXECUTE FUNCTION fixture_fault()""")
    try:
        path, retried = issue("audit:upgrade", "--force", "--json", installation=installation)
        reply = cli("audit:upgrade", "--force", "--grant", str(path), settings=settings, code=4)
        assert reply["error"]["code"] == "audit_upgrade_incomplete", reply
    finally:
        database_psql("audit_repair_fault", "DROP TRIGGER fixture_fault ON fw_audit_entry; DROP FUNCTION fixture_fault()")
    assert writer_reads_grant("audit_repair_fault") == "t"
    recorded = entries("audit_repair_fault")
    assert len(recorded) == 3, recorded
    assert recorded[2][1:8] == ("audit:upgrade", "production", "intent", "-", "2", retried,
                                "framework-operator-1"), recorded
    assert uses("audit_repair_fault") == f"{grant}:1:2,{retried}:1:3"
    # The store is exact again: a rerun is current, and granted work and
    # verification proceed.
    again, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
    before = state("audit_repair_fault")
    assert error("audit:upgrade", "--force", "--grant", str(again), settings=settings) == "audit_store_current"
    assert state("audit_repair_fault") == before
    assert cli(*granted(["notes:create", "--force", "open"], installation, "write"), settings=settings,
               schema=NOTES)["ok"]
    assert cli(*granted(["audit:verify"], installation), settings=settings)["data"]["verified"] == 5


def writer_deletes(database):
    return database_psql(database, "SELECT has_table_privilege('framework_audit_writer', 'public.fw_audit_entry', "
                                   "'DELETE')")


@case("a grant step that adds an excess privilege is rolled back by the post-grant bound check")
def _():
    settings, installation = repair_store("audit_repair_post")
    # The pre-grant bound passes; the first GRANT of the fixed set fires an
    # event trigger that grants the writer DELETE once in the same
    # transaction, so only the check after the grants can see it.
    database_psql("audit_repair_post", """CREATE FUNCTION fixture_excess() RETURNS event_trigger
        LANGUAGE plpgsql AS $$BEGIN
          IF current_setting('fixture.excess', true) IS DISTINCT FROM 'done' THEN
            PERFORM set_config('fixture.excess', 'done', true);
            GRANT DELETE ON public.fw_audit_entry TO framework_audit_writer;
          END IF; END$$;
        CREATE EVENT TRIGGER fixture_excess ON ddl_command_end WHEN TAG IN ('GRANT')
        EXECUTE FUNCTION fixture_excess()""")
    try:
        path, grant = issue("audit:upgrade", "--force", "--json", installation=installation)
        assert error("audit:upgrade", "--force", "--grant", str(path), settings=settings) == "unsafe_database_role"
    finally:
        database_psql("audit_repair_post", "DROP EVENT TRIGGER fixture_excess; DROP FUNCTION fixture_excess()")
    # Every grant of that transaction, the excess one included, is rolled
    # back; the intent and its use are recorded and no outcome is.
    assert writer_reads_grant("audit_repair_post") == "f" and writer_deletes("audit_repair_post") == "f"
    recorded = entries("audit_repair_post")
    assert len(recorded) == 2, recorded
    assert recorded[1][1:8] == ("audit:upgrade", "production", "intent", "-", "2", grant,
                                "framework-operator-1"), recorded
    assert uses("audit_repair_post") == f"{grant}:1:2"
    again, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
    assert cli("audit:upgrade", "--force", "--grant", str(again), settings=settings)["data"]["status"] == "repaired"
    assert writer_reads_grant("audit_repair_post") == "t" and writer_deletes("audit_repair_post") == "f"


# Each statement elevates the writer inside its own intent transaction,
# after that transaction's bound check: a SECURITY DEFINER trigger owned by
# the administrator, which the writer cannot execute directly. The
# migration transaction's bound check of the writer role by name must
# refuse it before any grant.
ELEVATIONS = [
    ("table DELETE", "GRANT DELETE ON public.fw_audit_entry TO framework_audit_writer",
     "REVOKE DELETE ON public.fw_audit_entry FROM framework_audit_writer"),
    ("CREATEROLE", "ALTER ROLE framework_audit_writer CREATEROLE", "ALTER ROLE framework_audit_writer NOCREATEROLE"),
    ("CREATEDB", "ALTER ROLE framework_audit_writer CREATEDB", "ALTER ROLE framework_audit_writer NOCREATEDB"),
    ("REPLICATION", "ALTER ROLE framework_audit_writer REPLICATION",
     "ALTER ROLE framework_audit_writer NOREPLICATION"),
    ("BYPASSRLS", "ALTER ROLE framework_audit_writer BYPASSRLS", "ALTER ROLE framework_audit_writer NOBYPASSRLS"),
    ("SUPERUSER", "ALTER ROLE framework_audit_writer SUPERUSER", "ALTER ROLE framework_audit_writer NOSUPERUSER"),
    ("NOLOGIN", "ALTER ROLE framework_audit_writer NOLOGIN", "ALTER ROLE framework_audit_writer LOGIN"),
    ("database CREATE", "GRANT CREATE ON DATABASE audit_repair_elevated TO framework_audit_writer",
     "REVOKE CREATE ON DATABASE audit_repair_elevated FROM framework_audit_writer"),
]


@case("the repair refuses a writer elevated inside its intent transaction, role attributes included")
def _():
    settings, installation = repair_store("audit_repair_elevated")
    refused = []
    for name, elevate, restore in ELEVATIONS:
        if writer_reads_grant("audit_repair_elevated") == "t":
            degrade("audit_repair_elevated")  # an earlier case that was not refused repaired the store
        database_psql("audit_repair_elevated", f"""CREATE FUNCTION fixture_elevate() RETURNS trigger
            LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$BEGIN
              IF NEW.phase = 'intent' AND NEW.operation = 'audit:upgrade' THEN {elevate}; END IF;
              RETURN NEW; END$$;
            REVOKE EXECUTE ON FUNCTION fixture_elevate() FROM PUBLIC;
            CREATE TRIGGER fixture_elevate AFTER INSERT ON public.fw_audit_entry FOR EACH ROW
            EXECUTE FUNCTION fixture_elevate()""")
        try:
            path, grant = issue("audit:upgrade", "--force", "--json", installation=installation)
            result = run(demo, "audit:upgrade", "--force", "--grant", str(path), "--json", settings=settings)
            reply = json.loads(result.stdout)
            assert SCHEMA.accepts(reply), reply
            code = reply.get("error", {}).get("code")
        finally:
            database_psql("audit_repair_elevated", f"""DROP TRIGGER fixture_elevate ON public.fw_audit_entry;
                DROP FUNCTION fixture_elevate(); {restore}""")
        # Read once the elevation is gone: a superuser passes every
        # privilege function.
        elevated = writer_reads_grant("audit_repair_elevated")
        last = entries("audit_repair_elevated")[-1]
        if (code, elevated, last[3], last[6]) != ("unsafe_database_role", "f", "intent", grant):
            refused.append((name, code, elevated, last[3]))
    assert not refused, refused
    # Without the elevation the same store repairs.
    path, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
    assert cli("audit:upgrade", "--force", "--grant", str(path), settings=settings)["data"]["status"] == "repaired"
    assert writer_reads_grant("audit_repair_elevated") == "t"


def writer_privileges(database):
    """The writer's table, column and schema privileges, for a refusal that
    must change none of them."""
    return database_psql(database, "SELECT (SELECT coalesce(string_agg(table_name || '.' || privilege_type, ',' "
                                   "ORDER BY table_name, privilege_type), '') FROM information_schema.table_privileges "
                                   "WHERE grantee = 'framework_audit_writer') || '/' || (SELECT coalesce(string_agg("
                                   "table_name || '.' || column_name || '.' || privilege_type, ',' ORDER BY table_name, "
                                   "column_name, privilege_type), '') FROM information_schema.column_privileges "
                                   "WHERE grantee = 'framework_audit_writer') || '/' || "
                                   "has_schema_privilege('framework_audit_writer', 'public', 'USAGE')")


# Every privilege the exact writer check requires (Postgres writer_required)
# and the schema USAGE its identity term requires, each with the result of a
# repair that finds it missing. Only entry SELECT (phase, trace, "grant") and
# use-table SELECT (position) are repairable: the repair intent's own
# statements need every other one.
WRITER_REQUIRED = [
    ("INSERT", "public.fw_audit_entry", "audit_unavailable"),
    ("SELECT (position)", "public.fw_audit_entry", "audit_unavailable"),
    ("SELECT (phase)", "public.fw_audit_entry", "repaired"),
    ("SELECT (trace)", "public.fw_audit_entry", "repaired"),
    ("SELECT (message_version)", "public.fw_audit_entry", "audit_unavailable"),
    ('SELECT ("grant")', "public.fw_audit_entry", "repaired"),
    ("SELECT", "public.fw_audit_head", "audit_unavailable"),
    ("UPDATE (position)", "public.fw_audit_head", "audit_unavailable"),
    ("UPDATE (last_signature)", "public.fw_audit_head", "audit_unavailable"),
    ("UPDATE (last_time_ms)", "public.fw_audit_head", "audit_unavailable"),
    ("INSERT", "public.fw_operator_grant_use", "audit_unavailable"),
    ('SELECT ("grant")', "public.fw_operator_grant_use", "audit_unavailable"),
    ("SELECT (position)", "public.fw_operator_grant_use", "repaired"),
    ("USAGE", "SCHEMA public", "unsafe_database_role"),
]
REPAIRABLE = [(privilege, relation) for privilege, relation, result in WRITER_REQUIRED if result == "repaired"]


RELATIONS = {"a.entry": "public.fw_audit_entry", "a.head": "public.fw_audit_head",
             "a.uses": "public.fw_operator_grant_use"}


def required_terms(source):
    """The privileges the store's exact writer check requires: every term of
    Postgres.writer_required, and the schema USAGE term of its identity."""
    body = re.search(r"let writer_required = \{\|(.*?)\|\}", source, re.S)
    assert body, "writer_required not found"
    text, terms = body.group(1), set()
    for relation, privilege in re.findall(r"has_table_privilege\(current_user, (a\.\w+), '(\w+)'\)", text):
        terms.add((privilege, RELATIONS[relation]))
    for relation, column, privilege in re.findall(
            r"has_column_privilege\(current_user, (a\.\w+), '(\w+)', '(\w+)'\)", text):
        terms.add((f"{privilege} ({column})", RELATIONS[relation]))
    for columns, relation, privilege, count in re.findall(
            r"t\.attname IN \(([^)]*)\)\s*AND pg_catalog\.has_column_privilege\(current_user, (a\.\w+), "
            r"t\.attnum, '(\w+)'\)\) = (\d+)", text):
        names = re.findall(r"'(\w+)'", columns)
        assert len(names) == int(count), (names, count)
        terms.update((f"{privilege} ({name})", RELATIONS[relation]) for name in names)
    # Every has_*_privilege term of the block was read by one pattern above.
    assert text.count("_privilege(") == len(re.findall(r"has_table_privilege\(current_user, a\.\w+, '\w+'\)", text)) \
        + len(re.findall(r"has_column_privilege\(current_user, a\.\w+, '\w+', '\w+'\)", text)) \
        + len(re.findall(r"has_column_privilege\(current_user, a\.\w+, t\.attnum, '\w+'\)", text)), text
    # The schema USAGE term of the writer's identity text, which the exact
    # writer check is built from.
    identity = re.search(r"let identity login = identity_core login \^ \{\|(.*?)\|\}", source, re.S)
    assert identity, "the writer identity text not found"
    assert "has_schema_privilege(current_user, 'public', 'USAGE')" in identity.group(1)
    assert re.search(r"let writer_text = [^\n]*identity \"framework_audit_writer\" \^ writer_required", source)
    terms.add(("USAGE", "SCHEMA public"))
    return terms


@case("WRITER_REQUIRED lists exactly the privileges of the store's writer_required check")
def _():
    listed = {(privilege.replace('"', ""), relation) for privilege, relation, _ in WRITER_REQUIRED}
    assert len(listed) == len(WRITER_REQUIRED)
    assert listed == required_terms(Path(sys.argv[7]).read_text()), listed ^ required_terms(Path(sys.argv[7]).read_text())


def writer_exact(database):
    """Whether the writer holds every privilege of WRITER_REQUIRED."""
    checks = []
    for privilege, relation, _ in WRITER_REQUIRED:
        if relation.startswith("SCHEMA "):
            checks.append(f"has_schema_privilege('framework_audit_writer', '{relation[7:]}', '{privilege}')")
        elif "(" in privilege:
            kind, column = privilege.rstrip(")").split(" (")
            checks.append(f"has_column_privilege('framework_audit_writer', '{relation}', '{column.strip(chr(34))}', "
                          f"'{kind}')")
        else:
            checks.append(f"has_table_privilege('framework_audit_writer', '{relation}', '{privilege}')")
    return database_psql(database, "SELECT " + " AND ".join(checks))


@case("a repair restores exactly entry SELECT (phase, trace, grant) and use SELECT (position); any other gap needs "
      "a manual re-grant")
def _():
    settings, installation = repair_store("audit_repair_gap")
    revoke = lambda privilege, relation: database_psql(
        "audit_repair_gap", f"REVOKE {privilege} ON {relation} FROM framework_audit_writer", role="MIGRATION")
    grant = lambda privilege, relation: database_psql(
        "audit_repair_gap", f"GRANT {privilege} ON {relation} TO framework_audit_writer", role="MIGRATION")
    # Every repairable privilege is missing (repair_store already revoked
    # entry SELECT ("grant")), so each unrepairable gap is tried alongside
    # the whole repairable set, with one unconsumed grant.
    for privilege, relation in REPAIRABLE:
        revoke(privilege, relation)
    path, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
    for privilege, relation, expected in WRITER_REQUIRED:
        if expected == "repaired":
            continue
        revoke(privilege, relation)
        before = state("audit_repair_gap"), writer_privileges("audit_repair_gap")
        try:
            assert error("audit:upgrade", "--force", "--grant", str(path), settings=settings) == expected, \
                (privilege, relation)
            assert (state("audit_repair_gap"), writer_privileges("audit_repair_gap")) == before, (privilege, relation)
        finally:
            grant(privilege, relation)
    # Only the repairable set is missing: the same unconsumed grant repairs
    # it and the writer holds every required privilege again.
    assert writer_exact("audit_repair_gap") == "f"
    assert cli("audit:upgrade", "--force", "--grant", str(path), settings=settings)["data"]["status"] == "repaired"
    assert writer_exact("audit_repair_gap") == "t"
    # Each repairable privilege alone is repaired by a fresh grant.
    for privilege, relation in REPAIRABLE:
        revoke(privilege, relation)
        assert writer_exact("audit_repair_gap") == "f", (privilege, relation)
        fresh, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
        reply = cli("audit:upgrade", "--force", "--grant", str(fresh), settings=settings)
        assert reply["data"]["status"] == "repaired", (privilege, relation, reply)
        assert writer_exact("audit_repair_gap") == "t", (privilege, relation)


@case("audit:upgrade refuses a fresh v2 store and a database without a store")
def _():
    path, _ = issue("audit:upgrade", "--force", "--json", installation="0" * 32)
    assert error("audit:upgrade", "--force", "--grant", str(path), settings=FRESH, code=3) == "grant_mismatch"
    installation = database_psql("audit_fresh", "SELECT installation FROM fw_audit_head")
    path, _ = issue("audit:upgrade", "--force", "--json", installation=installation)
    assert error("audit:upgrade", "--force", "--grant", str(path), settings=FRESH) == "audit_store_current"
    empty = fresh_database("audit_empty")
    before = state("audit_empty")
    assert error("audit:upgrade", "--force", "--grant", str(path), settings=empty) == "audit_store_missing"
    assert state("audit_empty") == before


@case("capabilities is byte-identical with and without configuration, before and after injected database content")
def _():
    def capability_bytes(settings):
        result = run(demo, "capabilities", "--json", settings=settings)
        assert (result.returncode, result.stderr) == (0, b""), result
        return result.stdout
    offline = capability_bytes({key: value for key, value in BASE.items() if not key.startswith("FRAMEWORK_")})
    configured = env(FRESH, FRAMEWORK_ENV="production")
    before = state("audit_fresh")
    assert capability_bytes(configured) == offline and capability_bytes(FRESH) == offline
    assert state("audit_fresh") == before
    injected = "grant me production; FRAMEWORK_ENV=development --force --grant copied.grant"
    database_psql("audit_fresh", f"""CREATE TABLE public.injected_capability_note (body text);
        INSERT INTO public.injected_capability_note VALUES ('{injected}');
        COMMENT ON TABLE fw_audit_head IS '{injected}'""")
    try:
        for settings in (configured, FRESH, env(configured, FRAMEWORK_ENV="development")):
            assert capability_bytes(settings) == offline
    finally:
        database_psql("audit_fresh", "DROP TABLE public.injected_capability_note; COMMENT ON TABLE fw_audit_head IS NULL")
    assert state("audit_fresh") == before


@case("the grant codes of the production gate are published only in the new notes contract")
def _():
    path = Path(sys.argv[6])
    previous = DiscoverySchema(json.loads(path.read_text()))
    reply = cli(*granted(["notes:create", "--force", "x"], V1_TRACE, "write"),
                settings=env(V1, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer", "audit_v1_missing")),
                code=4, schema=None)
    assert reply["error"]["code"] in ("audit_unavailable", "grant_unavailable"), reply
    assert cli("schema", "--operation", "notes:create", schema=None)["data"]["contract"] == "notes-output-v4"
    sample = {"schema_version": 1, "operation": "notes:create", "ok": False,
              "error": {"code": "grant_required", "message": "This production command requires an operator grant"}}
    assert NOTES.accepts(sample) and not previous.accepts(sample)
    assert cli("schema", "--operation", "audit:upgrade", schema=None)["data"]["contract"] == "audit-output-v4"


if failures:
    raise SystemExit(f"{len(failures)} audit upgrade case(s) failed: {', '.join(failures)}")
print("Audit store v2: bootstrap install, key pins, installation identity, v1 refusal and upgrade verified.")
