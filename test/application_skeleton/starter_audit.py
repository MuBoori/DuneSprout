"""Audited write commands of an installed generated starter on the owned PostgreSQL harness.

Run through test/with_postgres.py --owned-tree with the installed starter
executable and the reviewed audit-output-v4 schema. Each case is reported, so
a red run names every failing case. FRAMEWORK_ENV is unset (production)
unless a case sets it. The signing seed is created by audit:key-init in a
private directory of the owned tree and is never printed.

--variant selects the starter: public (default, the notes starter),
authenticated (local-only account:setup and the deliver-once commands it
registers; --grants names its config/account-grants.sql) or online (the
online index writes of a starter with one registered plan).
"""
import argparse
import json
import os
import re
import resource
import secrets
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_catalog as catalog  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
arguments = argparse.ArgumentParser()
arguments.add_argument("starter", type=Path)
arguments.add_argument("schema", type=Path)
arguments.add_argument("--variant", choices=("public", "authenticated", "online"), default="public")
arguments.add_argument("--grants", type=Path)
# The operator's grant issuer (framework-grant), for the bootstrap grants
# audit:install requires in production. It defaults to the build tree's.
arguments.add_argument("--issuer", type=Path,
                       default=Path(__file__).resolve().parents[2] / "_build/default/bin/framework_grant.exe")
options = arguments.parse_args()
assert (options.grants is not None) == (options.variant == "authenticated"), "--grants is for authenticated"
VARIANT = options.variant
starter = str(options.starter.resolve())
SCHEMA = DiscoverySchema(json.loads(options.schema.read_text()))
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
REFERENCE = re.compile(rb"\Ainternal_error: Command failed unexpectedly \(reference ([0-9a-f]{32})\)\n\Z")
CAPACITY = 65536
STORE = ["create_operator_audit", "provision_operator_audit", "add_audit_key_pin", "add_operator_grants"]
ARGV_SENTINEL = "argvsentinel" + secrets.token_hex(8)


def uri(user, database="framework_test"):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname=database, user=user))


keys = root / "starter-audit-keys"
keys.mkdir(mode=0o700)
keys.chmod(0o700)
seed_path = keys / "audit.seed"
public_path = keys / "audit.pub"

BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
BASE.update(OCAMLRUNPARAM="b", AUDIT_SENTINEL_ENV="envsentinel" + secrets.token_hex(8))
operator_keys = root / "starter-operator-keys"
operator_keys.mkdir(mode=0o700)
operator_keys.chmod(0o700)
OPERATOR = dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed"))
issuer = str(options.issuer.resolve())
created = subprocess.run([issuer, "grant:key-init", "--json"], env=OPERATOR, capture_output=True, timeout=60)
assert created.returncode == 0, created.stderr
operator_public = keys / "operator.pub"
operator_public.write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
operator_public.chmod(0o644)
AUDIT = dict(BASE, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(seed_path), FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(public_path),
             FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(operator_public))


def env(base, **changes):
    settings = dict(base)
    for key, value in changes.items():
        if value is None:
            settings.pop(key, None)
        else:
            settings[key] = value
    return settings


def run(*args, settings=None, cwd=None, preexec_fn=None, stdout=subprocess.PIPE):
    return subprocess.run([starter, *args], env=settings or BASE, cwd=cwd or str(root), stdout=stdout,
                          stderr=subprocess.PIPE, preexec_fn=preexec_fn, timeout=60)


def cli(*args, settings=None, code=0, cwd=None):
    result = run(*args, "--json", settings=settings, cwd=cwd)
    assert result.returncode == code, (args[0], result.returncode, result.stdout[-300:], result.stderr[-300:])
    return json.loads(result.stdout)


APP = cli("inspect")["data"]["application"]["name"]
APP_VERSION = cli("inspect")["data"]["application"]["version"]


def bootstrap_grant(*arguments):
    """A bootstrap grant for audit:install with exactly these arguments."""
    path = operator_keys / f"bootstrap-{secrets.token_hex(6)}.txt"
    issued = subprocess.run([issuer, "grant:issue", "--json", "--application", APP, "--app-version", APP_VERSION,
                             "--operation", "audit:install", "--class", "migration", "--installation", "-",
                             "--lifetime-s", "600", "--uses", "1", "--output", str(path), "--", *arguments],
                            env=OPERATOR, capture_output=True, timeout=60)
    assert issued.returncode == 0, issued.stdout[-300:] + issued.stderr[-300:]
    return str(path)
COMMANDS = {command["name"]: command["effect"] for command in cli("inspect")["data"]["commands"]}
# The installation audit:install records; production grants bind it.
INSTALLATION = "0" * 32


def issue(operation, *arguments, cls="write", installation=None):
    """A single-use production grant for [operation] with exactly these
    arguments (test/application_skeleton/starter_grant.py covers the gate)."""
    path = operator_keys / f"grant-{secrets.token_hex(6)}.txt"
    issued = subprocess.run([issuer, "grant:issue", "--json", "--application", APP, "--app-version", APP_VERSION,
                             "--operation", operation, "--class", cls, "--installation",
                             installation or INSTALLATION, "--lifetime-s", "600", "--uses", "1",
                             "--output", str(path), "--", *arguments], env=OPERATOR, capture_output=True, timeout=60)
    assert issued.returncode == 0, issued.stdout[-300:] + issued.stderr[-300:]
    return str(path)


def granted(*args, cls="write", settings=None, code=0):
    """[args] in production with a grant for them and the appended --json."""
    path = issue(args[0], *args[1:], "--json", cls=cls)
    return cli(*args, "--grant", path, settings=settings, code=code)


def error(*args, settings=None, code=4):
    return cli(*args, settings=settings, code=code)["error"]["code"]


def sql(statement, role="ADMIN"):
    return catalog.psql(role, statement)


def exists(relation):
    return sql(f"SELECT to_regclass('{relation}') IS NOT NULL") == "t"


def entries():
    if not exists("public.fw_audit_entry"):
        return []
    rows = sql("SELECT position, operation, environment, phase, coalesce(outcome,'-'), coalesce(code,'-'), "
               "coalesce(exit_status::text,'-'), trace, application, coalesce(\"grant\",'-') "
               "FROM fw_audit_entry ORDER BY position")
    return [tuple(line.split("|")) for line in rows.splitlines()] if rows else []


def ledger():
    def rows(table):
        if not exists(f"framework_internal.{table}"):
            return "absent"
        return sql("SELECT coalesce(string_agg(version || ':' || batch, ',' ORDER BY version), '') "
                   f"FROM framework_internal.{table}", role="MIGRATION")
    return rows("framework_migrations"), rows("framework_audit_migrations")


def tables():
    return sql("SELECT coalesce(string_agg(schemaname || '.' || tablename, ',' ORDER BY schemaname, tablename), '') "
               "FROM pg_tables WHERE schemaname NOT IN ('pg_catalog', 'information_schema')")


def notes():
    return sql("SELECT count(*) || ':' || coalesce(max(id), 0) FROM notes") if exists("public.notes") else "absent"


def state():
    return ledger(), tables(), notes(), entries()


def new_entries(before):
    after = entries()
    assert after[:len(before)] == before, "existing entries changed"
    return after[len(before):]


def assert_pair(added, operation, outcome, code, status, environment="production"):
    assert len(added) == 2, added
    intent, result = added
    assert intent[1:7] == (operation, environment, "intent", "-", "-", "-"), intent
    assert result[1:7] == (operation, environment, "outcome", outcome, code, status), result
    assert intent[7] == result[7] and re.fullmatch(r"[0-9a-f]{32}", intent[7]), (intent, result)
    assert intent[8] == result[8] == APP, (intent, result)
    # A production invocation carries its operator grant; development and
    # test take none.
    assert intent[9] == result[9], (intent, result)
    assert (re.fullmatch(r"[0-9a-f]{32}", intent[9]) is not None) == (environment == "production"), intent
    return intent[7]


WRITES = [["migrate", "--force"], ["migrate:rollback", "--force"],
          ["migrate:bootstrap", "initial_notes", "--force"], ["notes:add", "body", "--force"],
          ["notes:update", "1", "body", "--force"], ["notes:delete", "1", "--force"]]
CLASSES = {"migrate": "migration", "migrate:rollback": "migration", "migrate:bootstrap": "migration"}

failures = []


def case(name, variant="public"):
    def register(function):
        if variant != VARIANT:
            return function
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            line = f"FAIL {name}: {type(failure).__name__}: {str(failure)[:400]}"
            print(line, flush=True)
            print(line, file=sys.stderr, flush=True)  # the generator harness reports stderr
        return function
    return register


@case("production writes without audit configuration refuse with no effect, with or without a grant")
def _():
    before = state()
    for args in WRITES:
        assert error(*args, code=3) == "grant_required", args
        assert state() == before, args
    plain = run("migrate", "--force")
    assert plain.returncode == 3 and plain.stdout == b"", plain
    assert plain.stderr == b"This production command requires an operator grant\n", plain.stderr
    assert error("notes:add", "x", "--force", settings=env(BASE, FRAMEWORK_ENV="production"), code=3) == \
        "grant_required"
    # A verified grant cannot reach an audit store that is not configured.
    unconfigured = env(BASE, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(operator_public))
    for args in WRITES:
        reply = granted(*args, cls=CLASSES.get(args[0], "write"), settings=unconfigured, code=4)
        assert reply["error"]["code"] == "audit_unavailable", (args, reply)
        assert state() == before, args


@case("every write command refuses an invalid FRAMEWORK_ENV before any effect")
def _():
    before = state()
    for args in WRITES:
        for value in ("staging", ""):
            assert error(*args, settings=env(AUDIT, FRAMEWORK_ENV=value), code=2) == "invalid_environment", args
    assert state() == before


@case("guarded refusals and generators need no audit in production; reads and dry runs refuse without it")
def _():
    before = state()
    # A production read or --pretend preview needs a grant before any effect.
    assert error("migrate", "--pretend", code=3) == "grant_required"
    assert error("migrate:status", code=3) == "grant_required"
    assert error("migrate", code=3) == "production_guard"
    assert error("notes:add", "x", code=3) == "production_guard"
    assert cli("inspect")["ok"] and cli("migrate:snapshots")["ok"]
    with tempfile.TemporaryDirectory(dir=root) as work:
        created = cli("make:migration", "create_widgets", "--migration-version", "20261207120000", cwd=work)
        assert (Path(work) / created["data"]["path"]).is_file()
    assert state() == before


@case("audit:verify documents --expect-head as an operator-retained position")
def _():
    result = run("audit:verify", "--help=plain")
    assert result.returncode == 0 and b"--expect-head=POSITION" in result.stdout, result
    assert b"SIGNATURE" not in result.stdout and b"operator-retained head position" in b" ".join(result.stdout.split())


@case("audit:key-init creates only a private seed and audit:install refuses misuse with no effect")
def _():
    assert error("audit:key-init", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=None), code=2) == "missing_configuration"
    assert error("audit:key-init", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE="audit.seed"),
                 code=2) == "invalid_configuration"
    result = run("audit:key-init", "--json", settings=AUDIT)
    assert result.returncode == 0 and result.stderr == b"", result
    reply = json.loads(result.stdout)
    assert SCHEMA.accepts(reply) and reply["data"]["status"] == "created", reply
    stat = seed_path.lstat()
    assert stat.st_mode & 0o7777 == 0o600 and stat.st_size == 32
    assert seed_path.read_bytes().hex().encode() not in result.stdout
    public_path.write_text(reply["data"]["public_key"] + "\n")
    public_path.chmod(0o644)
    assert error("audit:key-init", settings=AUDIT, code=4) == "audit_key_exists"
    sql("CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
        "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader")
    before = state()
    for args, settings, expected, code in [
            ([], AUDIT, "production_guard", 3),
            (["--force"], env(AUDIT, FRAMEWORK_ENV="staging"), "invalid_environment", 2),
            (["--force"], env(AUDIT, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=None), "missing_configuration", 2),
            (["--force"], env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=str(public_path)), "invalid_configuration", 2),
            (["--force"], env(AUDIT, FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_app")),
             "invalid_configuration", 2)]:
        granted = ["--grant", bootstrap_grant(*args, "--json")] if args else []
        reply = cli("audit:install", *args, *granted, settings=settings, code=code)
        assert SCHEMA.accepts(reply) and reply["error"]["code"] == expected, (args, reply)
    sql("GRANT framework_app TO framework_audit_reader")
    try:
        assert error("audit:install", "--force", "--grant", bootstrap_grant("--force", "--json"),
                     settings=AUDIT) == "unsafe_database_role"
    finally:
        sql("REVOKE framework_app FROM framework_audit_reader")
    assert state() == before


@case("audit:install --force installs the pinned audit store with a signed install entry first")
def _():
    before = state()
    assert before[0] == ("absent", "absent") and before[3] == [], before
    assert error("audit:install", "--force", settings=AUDIT, code=3) == "grant_required"
    reply = cli("audit:install", "--force", "--grant", bootstrap_grant("--force", "--json"), settings=AUDIT)
    assert SCHEMA.accepts(reply), reply
    data = reply["data"]
    assert data["status"] == "installed" and [m["name"] for m in data["migrations"]] == STORE, data
    assert data["head"] == {"position": 1, "capacity": CAPACITY} and re.fullmatch(r"[0-9a-f]{96}", data["key_pin"])
    assert sql("SELECT key_fingerprint FROM fw_audit_head") == data["key_pin"]
    assert ledger()[0] == "absent" and ledger()[1].count(":1") == 4, ledger()
    (genesis,) = entries()
    assert genesis[:7] == ("1", "audit:install", "production", "outcome", "succeeded", "-", "0"), genesis
    global INSTALLATION
    INSTALLATION = data["installation"]
    verified = granted("audit:verify", cls="read", settings=AUDIT)
    assert SCHEMA.accepts(verified) and verified["data"] == {"verified": 1,
                                                             "head": {"position": 1, "capacity": CAPACITY},
                                                             "installation": data["installation"]}
    assert error("audit:install", "--force", "--grant", bootstrap_grant("--force", "--json"),
                 settings=AUDIT) == "audit_store_exists"
    assert len(entries()) == 1


@case("an audited production migrate --force and notes writes record intent then their outcome")
def _():
    before = entries()
    assert granted("migrate", "--force", cls="migration", settings=AUDIT)["ok"]
    assert_pair(new_entries(before), "migrate", "succeeded", "-", "0")
    assert ledger()[0] != "absent"
    sql(catalog.NOTES_GRANTS, role="MIGRATION")
    before, count = entries(), notes()
    assert granted("notes:add", "audited", "--force", settings=AUDIT)["ok"]
    assert notes() != count
    assert_pair(new_entries(before), "notes:add", "succeeded", "-", "0")
    before = entries()
    assert granted("notes:update", "999999", "x", "--force", settings=AUDIT, code=4)["error"]["code"] == \
        "write_conflict"
    assert_pair(new_entries(before), "notes:update", "failed", "write_conflict", "4")
    before = entries()
    assert granted("notes:add", ARGV_SENTINEL * 10, "--force", settings=AUDIT, code=2)["error"]["code"] == \
        "invalid_input"
    assert_pair(new_entries(before), "notes:add", "failed", "invalid_input", "2")
    dump = sql("SELECT coalesce(string_agg(row_to_json(e)::text, E'\\n'), '') FROM fw_audit_entry e")
    for value in (ARGV_SENTINEL, BASE["AUDIT_SENTINEL_ENV"], str(root), "postgresql", "audited"):
        assert value not in dump, "sentinel in audit entries"


@case("an escaped exception records Fatal and the fatal line carries its trace")
def _():
    def capped():
        signal.signal(signal.SIGXFSZ, signal.SIG_IGN)
        resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))

    before = entries()
    with tempfile.TemporaryFile() as stdout:
        grant = issue("notes:add", "fatal", "--force", "--json")
        result = run("notes:add", "fatal", "--force", "--grant", grant, "--json", settings=AUDIT, preexec_fn=capped,
                     stdout=stdout)
        stdout.seek(0)
        written = stdout.read()
    assert result.returncode == 125 and written == b"", (result.returncode, result.stderr)
    match = REFERENCE.match(result.stderr)
    assert match, result.stderr
    trace = assert_pair(new_entries(before), "notes:add", "fatal", "-", "125")
    assert trace == match.group(1).decode()


@case("guarded refusals and generators write no entries; granted reads and dry runs record a read pair")
def _():
    before = state()
    assert error("migrate", settings=AUDIT, code=3) == "production_guard"
    assert error("notes:add", "x", settings=AUDIT, code=3) == "production_guard"
    assert granted("audit:verify", cls="read", settings=AUDIT)["ok"] and cli("inspect", settings=AUDIT)["ok"]
    with tempfile.TemporaryDirectory(dir=root) as work:
        assert cli("make:migration", "create_gadgets", "--migration-version", "20261207120001",
                   settings=AUDIT, cwd=work)["ok"]
    assert state() == before
    for args in (["migrate", "--pretend"], ["notes:list"], ["migrate:status"]):
        before = entries()
        assert granted(*args, cls="read", settings=AUDIT)["ok"], args
        assert_pair(new_entries(before), args[0], "succeeded", "-", "0")


@case("a full or unavailable audit refuses production writes with no effect")
def _():
    sql("UPDATE fw_audit_head SET capacity = position", role="MIGRATION")
    try:
        before = state()
        assert granted("notes:add", "full", "--force", settings=AUDIT, code=4)["error"]["code"] == \
            "audit_unavailable"
        assert granted("migrate", "--force", cls="migration", settings=AUDIT, code=4)["error"]["code"] == \
            "audit_unavailable"
        assert state() == before
    finally:
        sql(f"UPDATE fw_audit_head SET capacity = {CAPACITY}", role="MIGRATION")
    before = state()
    for changes in ({"FRAMEWORK_AUDIT_WRITER_DATABASE_URL": None},
                    {"FRAMEWORK_AUDIT_WRITER_DATABASE_URL": uri("framework_app")},
                    {"FRAMEWORK_AUDIT_KEY_FILE": None},
                    {"FRAMEWORK_AUDIT_KEY_FILE": str(keys / "absent.seed")}):
        assert granted("notes:add", "x", "--force", settings=env(AUDIT, **changes), code=4)["error"]["code"] == \
            "audit_unavailable", changes
    assert state() == before


@case("development and test without audit configuration run and write no entries")
def _():
    before = entries()
    for mode in ("test", "development"):
        assert cli("notes:add", "unaudited", settings=env(BASE, FRAMEWORK_ENV=mode))["ok"]
    assert entries() == before
    stale = state()
    for mode in ("test", "development"):
        settings = env(AUDIT, FRAMEWORK_ENV=mode, FRAMEWORK_AUDIT_KEY_FILE=str(keys / "absent.seed"))
        assert error("notes:add", "x", settings=settings) == "audit_unavailable", mode
    # A complete configuration is refused too: the store records its
    # installation environment (production here), and an append from
    # another environment writes nothing (audit store v2).
    for mode in ("test", "development"):
        assert error("notes:add", "local", settings=env(AUDIT, FRAMEWORK_ENV=mode)) == "audit_unavailable", mode
    assert state() == stale
    assert granted("audit:verify", cls="read", settings=AUDIT)["data"]["verified"] == len(entries())



def install_store(environment=None):
    """Create the seed and the audit logins, then install the pinned store.

    The store records its installation environment: production (the
    default, with a bootstrap grant) or the given development or test mode,
    where no grant is used and only that environment can append."""
    result = run("audit:key-init", "--json", settings=AUDIT)
    assert result.returncode == 0 and result.stderr == b"", result
    public_path.write_text(json.loads(result.stdout)["data"]["public_key"] + "\n")
    public_path.chmod(0o644)
    sql("CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
        "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader")
    if environment is None:
        reply = cli("audit:install", "--force", "--grant", bootstrap_grant("--force", "--json"), settings=AUDIT)
    else:
        reply = cli("audit:install", settings=env(AUDIT, FRAMEWORK_ENV=environment))
    assert SCHEMA.accepts(reply) and reply["data"]["status"] == "installed", reply
    assert reply["data"]["environment"] == (environment or "production"), reply
    global INSTALLATION
    INSTALLATION = reply["data"]["installation"]
    assert [entry[1] for entry in entries()] == ["audit:install"], entries()


def outcome(*args, settings):
    """Run one JSON command and return its exit status and envelope code."""
    result = run(*args, "--json", settings=settings)
    reply = json.loads(result.stdout)
    return result.returncode, "-" if reply["ok"] else reply["error"]["code"]


INVALID_ENVIRONMENT = b"Invalid configuration setting FRAMEWORK_ENV.\n"
SETUP_REFUSAL = b"Invalid local account setup input\n"
DELIVERY_REFUSAL = {"registration:deliver-once": b"Invalid local registration configuration.\n",
                    "recovery:deliver-once": b"Invalid local recovery configuration.\n"}
DELIVERIES = sorted(name for name in DELIVERY_REFUSAL if name in COMMANDS)


def accounts():
    return sql("SELECT count(*) FROM fw_accounts") if exists("public.fw_accounts") else "absent"


def local(*args, settings, address=None):
    """Run a text-only local write; account:setup reads a fresh password on stdin."""
    settings = dict(settings, FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])
    secret = secrets.token_urlsafe(24).encode()
    result = subprocess.run([starter, *args, *([address] if address else [])], env=settings, cwd=str(root),
                            input=secret, capture_output=True, timeout=60)
    assert secret not in result.stdout + result.stderr
    return result.returncode, result.stdout, result.stderr


def setup(address, settings):
    return local("account:setup", settings=settings, address=address)


@case("the authenticated starter migrates in test without audit configuration", variant="authenticated")
def _():
    assert set(COMMANDS) >= {"account:setup", *DELIVERIES} and COMMANDS["account:setup"] == "database_write"
    assert all(COMMANDS[name] == "database_write_local_mail" for name in DELIVERIES)
    assert cli("migrate", settings=env(BASE, FRAMEWORK_ENV="test"))["ok"]
    sql(options.grants.read_text(), role="MIGRATION")
    assert accounts() == "0" and entries() == []


@case("local-only writes refuse production and an invalid FRAMEWORK_ENV with no effect", variant="authenticated")
def _():
    before = state(), accounts()
    for settings in (BASE, AUDIT, env(AUDIT, FRAMEWORK_ENV="production")):
        assert setup("refused@example.test", settings) == (2, b"", SETUP_REFUSAL)
        for name in DELIVERIES:
            assert local(name, settings=settings) == (2, b"", DELIVERY_REFUSAL[name]), name
    for value in ("staging", ""):
        settings = env(AUDIT, FRAMEWORK_ENV=value)
        assert setup("refused@example.test", settings) == (2, b"", INVALID_ENVIRONMENT), value
        for name in DELIVERIES:
            assert local(name, settings=settings) == (2, b"", INVALID_ENVIRONMENT), (name, value)
    assert (state(), accounts()) == before


@case("local-only writes are audited in the store's test environment and refused from another",
      variant="authenticated")
def _():
    install_store("test")
    count = int(accounts())
    before = entries()
    assert setup("audited0@example.test", env(AUDIT, FRAMEWORK_ENV="test")) == (0, b"Provisioned account\n", b"")
    assert_pair(new_entries(before), "account:setup", "succeeded", "-", "0", environment="test")
    assert int(accounts()) == count + 1
    # A store installed in test takes no development entry (audit store v2).
    before = state(), accounts()
    assert setup("audited1@example.test", env(AUDIT, FRAMEWORK_ENV="development"))[0] == 4
    assert (state(), accounts()) == before
    for name in DELIVERIES:
        before = entries()
        assert local(name, settings=env(AUDIT, FRAMEWORK_ENV="test")) == (2, b"", DELIVERY_REFUSAL[name])
        assert_pair(new_entries(before), name, "failed", "command_failed", "2", environment="test")
    before = state(), accounts()
    for settings in (AUDIT, env(AUDIT, FRAMEWORK_ENV="staging")):
        assert setup("refused@example.test", settings)[0] == 2
        for name in DELIVERIES:
            assert local(name, settings=settings)[0] == 2, name
    assert (state(), accounts()) == before
    before = entries()
    assert setup("unaudited@example.test", env(BASE, FRAMEWORK_ENV="test"))[0] == 0
    assert entries() == before and int(accounts()) == count + 2, accounts()
    assert cli("audit:verify", settings=env(AUDIT, FRAMEWORK_ENV="test"))["data"]["verified"] == len(entries())


@case("online index writes refuse an invalid FRAMEWORK_ENV first and production without a grant", variant="online")
def _():
    global PLAN, PIN
    (plan,) = cli("migrate:index-plans")["data"]
    PLAN, PIN = plan["name"], ("--expect-checksum", plan["checksum"])
    assert COMMANDS["migrate:index"] == COMMANDS["migrate:index-recover"] == "database_write"
    recover = ("migrate:index-recover", PLAN, *PIN, "--expect-attempt", "00000000-0000-0000-0000-000000000000",
               "--confirm-absent", "--force")
    before = state()
    for args in (("migrate:index", PLAN, *PIN, "--force"), ("migrate:index", "nosuch", "--force"), recover):
        for value in ("staging", ""):
            assert outcome(*args, settings=env(AUDIT, FRAMEWORK_ENV=value)) == (2, "invalid_environment"), (
                args, value)
        assert outcome(*args, settings=BASE) == (3, "grant_required"), args
    assert state() == before


@case("online index writes are audited in production with the audit configured", variant="online")
def _():
    install_store()
    before = entries()
    assert granted("migrate", "--force", cls="migration", settings=AUDIT)["ok"]
    assert_pair(new_entries(before), "migrate", "succeeded", "-", "0")
    before = entries()
    assert granted("migrate:index", PLAN, *PIN, "--pretend", cls="read", settings=AUDIT)["data"]["state"] == "ready"
    assert_pair(new_entries(before), "migrate:index", "succeeded", "-", "0")
    before = state()
    assert outcome("migrate:index", PLAN, *PIN, settings=AUDIT) == (3, "production_guard")
    assert state() == before
    before = entries()
    applied = granted("migrate:index", PLAN, *PIN, "--force", cls="migration", settings=AUDIT)["data"]
    assert applied["state"] == "applied" and sql(f"SELECT to_regclass('public.{PLAN}') IS NOT NULL") == "t"
    assert_pair(new_entries(before), "migrate:index", "succeeded", "-", "0")
    before = entries()
    recover = ("migrate:index-recover", PLAN, *PIN, "--expect-attempt", "00000000-0000-0000-0000-000000000000",
               "--confirm-absent", "--force")
    status, code = outcome(*recover, "--grant", issue(*recover, "--json", cls="migration"), settings=AUDIT)
    assert status != 0 and code != "audit_unavailable", (status, code)
    assert_pair(new_entries(before), "migrate:index-recover", "failed", code, str(status))
    assert granted("audit:verify", cls="read", settings=AUDIT)["data"]["verified"] == len(entries())


if failures:
    raise SystemExit(f"{len(failures)} generated {VARIANT} starter audit case(s) failed: {', '.join(failures)}")
print({"public": "Generated starter audit: production refusal, install, outcomes, fatal reference and local runs "
                 "verified.",
       "authenticated": "Generated authenticated starter audit: local-only writes refused in production and an "
                        "invalid environment, audited in test and development.",
       "online": "Generated online index audit: invalid environment first, production refused without audit and "
                 "audited with it."}[VARIANT])
