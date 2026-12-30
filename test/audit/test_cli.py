"""Audited demo write commands, the fatal reference and the audit operator
commands on the owned PostgreSQL harness.

Each case is reported, so a red run names every failing case. The signing seed
is created by audit:key-init into a private directory of the owned tree and is
never printed. FRAMEWORK_ENV is unset (production) unless a case sets it.
"""
import base64
import json
import os
import re
import secrets
import signal
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
demo, fixture = (str(Path(arg).resolve()) for arg in sys.argv[1:3])
grants = Path(sys.argv[3]).read_text()
SCHEMA = DiscoverySchema(json.loads(Path(sys.argv[4]).read_text()))
NOTES_V1, NOTES_V2, NOTES_V3 = (DiscoverySchema(json.loads(Path(arg).read_text())) for arg in sys.argv[5:8])
grant_exe = str(Path(sys.argv[8]).resolve())
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])

REFERENCE = re.compile(rb"\Ainternal_error: Command failed unexpectedly \(reference ([0-9a-f]{32})\)\n\Z")
FIXED = b"internal_error: Command failed unexpectedly\n"
INCOMPLETE = "audit_incomplete: Audit outcome not recorded\n"


def uri(user, database="framework_test"):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname=database, user=user))


SENTINELS = {
    "AUDIT_SENTINEL_ENV": "envsentinel" + secrets.token_hex(8),
    "AUDIT_SENTINEL_MESSAGE": "messagesentinel" + secrets.token_hex(8),
}
ARGV_SENTINEL = "argvsentinel" + secrets.token_hex(8)
PATH_SENTINEL = "pathsentinel" + secrets.token_hex(8)

keys = root / "audit-keys"
keys.mkdir(mode=0o700)
keys.chmod(0o700)
seed_path = keys / "audit.seed"
public_path = keys / "audit.pub"

BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
BASE.update(SENTINELS, OCAMLRUNPARAM="b")
# The operator key pinned by audit:install and the bootstrap grants it signs
# (agent-dev-03 audit store v2). Created per run; the seed is never printed.
operator_keys = root / "operator-keys"
operator_keys.mkdir(mode=0o700)
operator_keys.chmod(0o700)
grant_dir = root / "grants"
grant_dir.mkdir(mode=0o700)
grant_dir.chmod(0o700)
operator_public = keys / "operator.pub"
AUDIT = dict(BASE, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(seed_path), FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(public_path),
             FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(operator_public))
created = subprocess.run([grant_exe, "grant:key-init", "--json"], capture_output=True, timeout=60,
                         env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed")))
assert created.returncode == 0, created.stderr
operator_public.write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
operator_public.chmod(0o644)


def bootstrap_grant(arguments):
    """A bootstrap grant for audit:install with exactly these arguments."""
    path = grant_dir / f"bootstrap-{secrets.token_hex(6)}.txt"
    issued = subprocess.run([grant_exe, "grant:issue", "--json", "--application", "framework-demo",
                             "--app-version", "0.1.0-dev", "--operation", "audit:install", "--class", "migration",
                             "--installation", "-", "--lifetime-s", "600", "--uses", "1", "--output", str(path),
                             "--", *arguments], capture_output=True, timeout=60,
                            env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed")))
    assert issued.returncode == 0, issued.stdout[-300:] + issued.stderr[-300:]
    return path


def env(base, **changes):
    settings = dict(base)
    for key, value in changes.items():
        if value is None:
            settings.pop(key, None)
        else:
            settings[key] = value
    return settings


READ_OPERATIONS = {"notes:list", "notes:find", "db:show", "db:table", "db:columns", "db:indexes", "db:has-index",
                   "migrate:status", "migrate:index-status", "ops:status", "audit:verify"}
WRITE_OPERATIONS = {"notes:create", "notes:update", "notes:delete"}
MIGRATION_OPERATIONS = {"migrate", "migrate:rollback", "migrate:bootstrap", "migrate:index", "migrate:index-recover"}


def head_installation(settings):
    """The installation the configured store's head records, or a fixed
    unrelated identity when there is none (the gate then refuses for
    another reason first)."""
    owner = settings.get("FRAMEWORK_MIGRATION_DATABASE_URL")
    if owner and settings.get("FRAMEWORK_AUDIT_WRITER_DATABASE_URL"):
        out = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", owner],
                             input="SELECT installation FROM fw_audit_head", capture_output=True, text=True,
                             timeout=30)
        if out.returncode == 0 and re.fullmatch(r"[0-9a-f]{32}", out.stdout.strip()):
            return out.stdout.strip()
    return "0" * 32


def granted(args, settings):
    """These cases exercise the audit around production commands, which
    (agent-dev-03 Task 5) need an operator grant: each production database
    invocation gets a fresh grant for its exact argv and the store's
    installation. Writes without --force get none (their guard refuses
    first). test/grant/test_production.py covers the grant checks."""
    if settings.get("FRAMEWORK_ENV") not in (None, "production") or not args or "--grant" in args:
        return list(args)
    operation, rest = args[0], list(args[1:])
    if "--pretend" in rest or operation in READ_OPERATIONS:
        grant_class = "read"
    elif operation in MIGRATION_OPERATIONS and "--force" in rest:
        grant_class = "migration"
    elif operation in WRITE_OPERATIONS and "--force" in rest:
        grant_class = "write"
    else:
        return list(args)
    if operation == "audit:verify" and head_installation(settings) == "0" * 32:
        return list(args)
    path = grant_dir / f"case-{secrets.token_hex(6)}.txt"
    issued = subprocess.run([grant_exe, "grant:issue", "--json", "--application", "framework-demo",
                             "--app-version", "0.1.0-dev", "--operation", operation, "--class", grant_class,
                             "--installation", head_installation(settings), "--lifetime-s", "600", "--uses", "1",
                             "--output", str(path), "--", *rest], capture_output=True, timeout=60,
                            env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed")))
    if issued.returncode == 2 and b"invalid_grant_request" in issued.stdout:
        return list(args)  # no grant can bind these arguments (for example one over 1024 bytes)
    assert issued.returncode == 0, issued.stdout[-300:] + issued.stderr[-300:]
    return [operation, *rest, "--grant", str(path)]


def run(executable, *args, settings=None, cwd=None, timeout=60, grant=True):
    settings = settings or BASE
    if executable == demo and grant:
        args = granted(args, settings)
    return subprocess.run([executable, *args], env=settings, cwd=cwd or str(root),
                          capture_output=True, timeout=timeout)


def cli(*args, settings=None, code=0, cwd=None, grant=True):
    result = run(demo, *args, "--json", settings=settings, cwd=cwd, grant=grant)
    assert result.returncode == code, (args[0], result.returncode, result.stdout[-300:], result.stderr[-300:])
    return json.loads(result.stdout)


def error(*args, settings=None, code=4, grant=True):
    return cli(*args, settings=settings, code=code, grant=grant)["error"]["code"]


def sql(statement, role="ADMIN", error=None):
    return catalog.psql(role, statement, error=error)


def exists(relation):
    return sql(f"SELECT to_regclass('{relation}') IS NOT NULL") == "t"


def entries():
    if not exists("public.fw_audit_entry"):
        return []
    rows = sql("SELECT position, operation, environment, phase, coalesce(outcome,'-'), coalesce(code,'-'), "
               "coalesce(exit_status::text,'-'), trace FROM fw_audit_entry ORDER BY position")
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
    return intent[7]


failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(failure).__name__}: {str(failure)[:400]}", flush=True)
        return function
    return register


@case("production writes without audit configuration refuse with audit_unavailable and no effect")
def _():
    before = state()
    # A valid grant (checked against the configured operator key) does not
    # replace the audit: without it the write is refused before any effect.
    operator_only = env(BASE, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(operator_public))
    for args in (["migrate", "--force"], ["migrate:rollback", "--force"], ["notes:create", "--force", "body"]):
        assert error(*args, settings=operator_only) == "audit_unavailable", args
        assert error(*args, settings=operator_only, code=3, grant=False) == "grant_required", args
        assert state() == before, args
    plain = run(demo, "migrate", "--force", settings=operator_only)
    assert plain.returncode == 4 and plain.stdout == b"", plain
    assert plain.stderr == b"migrate: Operator audit unavailable; the command was not run\n", plain.stderr
    assert error("migrate", "--force", settings=env(operator_only, FRAMEWORK_ENV="production")) == "audit_unavailable"
    assert state() == before


@case("an invalid FRAMEWORK_ENV refuses a production write before any effect")
def _():
    before = state()
    for value in ("staging", ""):
        assert error("migrate", "--force", settings=env(BASE, FRAMEWORK_ENV=value), code=2) == "invalid_environment"
    assert state() == before


@case("guarded writes and generators need no audit in production; reads and dry runs refuse without it")
def _():
    before = state()
    # A production read or --pretend preview needs a grant, checked against
    # the operator public key (grant_invalid without it); a valid grant with
    # no audit store configured is refused as audit_unavailable, as a
    # granted write is (spec Decision 10, step 9), before any effect.
    operator_only = env(BASE, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(operator_public))
    for args, settings, code, grant, expected in (
            (["migrate", "--pretend"], None, 3, True, "grant_invalid"),
            (["migrate", "--pretend"], None, 3, False, "grant_required"),
            (["migrate", "--pretend"], operator_only, 4, True, "audit_unavailable"),
            (["migrate:status"], operator_only, 4, True, "audit_unavailable"),
            (["migrate"], None, 3, True, "production_guard")):
        got = error(*args, settings=settings, code=code, grant=grant)
        assert got == expected, (args, grant, got)
    assert cli("routes")["ok"] and cli("inspect")["ok"]
    with tempfile.TemporaryDirectory(dir=root) as work:
        created = cli("make:migration", "create_widgets", "--migration-version", "20261207120000", cwd=work)
        assert (Path(work) / created["data"]["path"]).is_file(), created
    assert state() == before, (state(), before)


@case("the shared read gate refuses a production read when the audit store cannot be checked")
def _():
    # Framework_audit_command.gate_read (generated applications and
    # framework-scheduler): in production a missing or invalid writer binding
    # or a failed admits probe refuses before the body, as the write gate
    # refuses; it never runs the read unchecked.
    missing_socket = root / "no-such-socket"
    missing_socket.mkdir(mode=0o700, exist_ok=True)
    unreachable = "postgresql:///?" + urlencode(dict(host=str(missing_socket), dbname="framework_test",
                                                      user="framework_audit_writer"))
    for label, settings in (("missing", env(AUDIT, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=None)),
                            ("invalid", env(AUDIT, FRAMEWORK_AUDIT_WRITER_DATABASE_URL="untrusted-config")),
                            ("unreachable", env(AUDIT, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=unreachable)),
                            ("unconfigured", BASE)):
        for environment in (None, "production"):
            settings = env(settings, FRAMEWORK_ENV=environment)
            result = run(fixture, "fixture:read", "--json", settings=settings)
            assert result.returncode == 4 and b"read ran" not in result.stdout, (label, environment, result)
            reply = json.loads(result.stdout)
            assert reply["error"]["code"] == "grant_unavailable", (label, environment, reply)
            assert b"untrusted" not in result.stdout + result.stderr
    # Development and test without an audit setting still run the read.
    for environment in ("development", "test"):
        result = run(fixture, "fixture:read", settings=env(BASE, FRAMEWORK_ENV=environment))
        assert result.returncode == 0 and result.stdout == b"read ran\n", (environment, result)


@case("audit:key-init refuses unsafe locations and creates only a private seed")
def _():
    def refused(path, expected, code=2):
        assert error("audit:key-init", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=path), code=code) == expected, path
    assert error("audit:key-init", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=None), code=2) == "missing_configuration"
    refused("audit.seed", "invalid_configuration")
    refused(str(keys) + "/../audit-keys/x.seed", "invalid_configuration")
    for mode in (0o770, 0o707, 0o755):
        loose = root / f"loose-{mode:o}"
        loose.mkdir()
        loose.chmod(mode)
        refused(str(loose / "audit.seed"), "invalid_configuration")
        assert list(loose.iterdir()) == []
    linked = root / "linked-keys"
    linked.symlink_to(keys, target_is_directory=True)
    refused(str(linked / "linked.seed"), "invalid_configuration")
    (keys / "dangling.seed").symlink_to(root / "nowhere")
    refused(str(keys / "dangling.seed"), "audit_key_exists", code=4)
    assert not (root / "nowhere").exists()
    occupied = keys / "occupied.seed"
    occupied.write_bytes(b"x" * 32)
    occupied.chmod(0o600)
    refused(str(occupied), "audit_key_exists", code=4)
    assert occupied.read_bytes() == b"x" * 32
    result = run(demo, "audit:key-init", "--json", settings=AUDIT)
    assert result.returncode == 0 and result.stderr == b"", result
    reply = json.loads(result.stdout)
    assert SCHEMA.accepts(reply), reply
    assert set(reply["data"]) == {"status", "key_id", "public_key"} and reply["data"]["status"] == "created"
    stat = seed_path.lstat()
    assert stat.st_mode & 0o7777 == 0o600 and stat.st_size == 32 and stat.st_nlink == 1
    seed = seed_path.read_bytes()
    for encoded in (seed.hex(), base64.urlsafe_b64encode(seed).decode().rstrip("="), base64.b64encode(seed).decode()):
        assert encoded.encode() not in result.stdout
    public = reply["data"]["public_key"]
    assert len(base64.urlsafe_b64decode(public + "=" * (-len(public) % 4))) == 1952
    public_path.write_text(public + "\n")
    public_path.chmod(0o644)
    assert error("audit:key-init", settings=AUDIT, code=4) == "audit_key_exists"
    assert seed_path.read_bytes() == seed


def install(*args, settings=None, code=0):
    """audit:install; a production --force run carries a fresh bootstrap grant."""
    settings = settings or AUDIT
    grant = []
    if "--force" in args and settings.get("FRAMEWORK_ENV", "production") == "production":
        grant = ["--grant", str(bootstrap_grant([*args, "--json"]))]
    result = run(demo, "audit:install", *args, *grant, "--json", settings=settings)
    assert result.returncode == code, (result.returncode, result.stdout[-400:], result.stderr[-300:])
    reply = json.loads(result.stdout)
    assert SCHEMA.accepts(reply), reply
    return reply


@case("audit:install refuses production without --force, misuse and unsafe logins with no effect")
def _():
    sql("CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
        "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader")
    before = state()
    assert install(code=3)["error"]["code"] == "production_guard"
    assert install("--force", settings=env(AUDIT, FRAMEWORK_ENV="staging"), code=2)["error"]["code"] == "invalid_environment"
    for setting in ("FRAMEWORK_AUDIT_WRITER_DATABASE_URL", "FRAMEWORK_AUDIT_READER_DATABASE_URL",
                    "FRAMEWORK_AUDIT_KEY_FILE", "FRAMEWORK_MIGRATION_DATABASE_URL"):
        assert install("--force", settings=env(AUDIT, **{setting: None}), code=2)["error"]["code"] == \
            "missing_configuration", setting
    for changes in ({"FRAMEWORK_AUDIT_WRITER_DATABASE_URL": uri("framework_app")},
                    {"FRAMEWORK_AUDIT_READER_DATABASE_URL": uri("framework_audit_reader", "postgres")},
                    {"FRAMEWORK_AUDIT_KEY_FILE": str(public_path)}):
        assert install("--force", settings=env(AUDIT, **changes), code=2)["error"]["code"] == \
            "invalid_configuration", changes
    assert install("--force", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=str(keys / "absent.seed")),
                   code=2)["error"]["code"] == "invalid_configuration"
    # The existing unsafe-role checks, before anything is installed.
    for grant, revoke in [
            ("CREATE TABLE audit_probe (x int); GRANT SELECT ON audit_probe TO framework_audit_writer",
             "DROP TABLE audit_probe"),
            ("GRANT framework_app TO framework_audit_reader", "REVOKE framework_app FROM framework_audit_reader"),
            ("ALTER ROLE framework_audit_writer CREATEROLE", "ALTER ROLE framework_audit_writer NOCREATEROLE")]:
        sql(grant)
        try:
            assert install("--force", code=4)["error"]["code"] == "unsafe_database_role", grant
        finally:
            sql(revoke)
    assert state() == before


@case("a fresh production database installs the audit store before any audited migrate")
def _():
    before = state()
    assert before[0] == ("absent", "absent") and before[3] == [], before
    assert error("migrate", "--force", settings=AUDIT) == "audit_unavailable"
    assert state() == before
    reply = install("--force")
    data = reply["data"]
    assert [m["name"] for m in data["migrations"]] == ["create_operator_audit", "provision_demo_audit",
                                                      "add_audit_key_pin", "add_operator_grants"], data
    assert data["head"] == {"position": 1, "capacity": 4096} and re.fullmatch(r"[0-9a-f]{96}", data["key_pin"])
    assert sql("SELECT key_fingerprint FROM fw_audit_head") == data["key_pin"]
    assert ledger() == ("absent", "20261207010000:1,20261207020000:1,20261207111020:1,20261208120000:1"), ledger()
    (genesis,) = entries()
    assert genesis[:7] == ("1", "audit:install", "production", "outcome", "succeeded", "-", "0"), genesis
    assert genesis[7] == data["installation"]
    reply = cli("audit:verify", settings=AUDIT)
    assert reply["data"] == {"verified": 1, "head": {"position": 1, "capacity": 4096},
                             "installation": data["installation"]}, reply
    # Every later production migrate is audited.
    assert cli("migrate", "--force", settings=AUDIT)["ok"]
    assert_pair(new_entries([genesis]), "migrate", "succeeded", "-", "0")
    assert ledger()[0] != "absent"
    sql(catalog.NOTES_GRANTS, role="MIGRATION")


@case("audit:install refuses an installed store, even with another key")
def _():
    before = state()
    reply = install("--force", code=4)
    assert reply["error"]["code"] == "audit_store_exists", reply
    other = keys / "second.seed"
    assert cli("audit:key-init", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=str(other)))["ok"]
    assert install("--force", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=str(other)),
                   code=4)["error"]["code"] == "audit_store_exists"
    assert install(settings=env(AUDIT, FRAMEWORK_ENV="test"), code=4)["error"]["code"] == "audit_store_exists"
    assert state() == before


@case("a valid-custody seed for another key is refused before the intent with no effect")
def _():
    other = keys / "second.seed"
    assert other.exists()
    settings = env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=str(other))
    before = state()
    assert error("notes:create", "--force", "wrong key", settings=settings) == "audit_unavailable"
    assert error("migrate", "--force", settings=settings) == "audit_unavailable"
    assert error("notes:create", "wrong key", settings=env(settings, FRAMEWORK_ENV="test")) == "audit_unavailable"
    assert state() == before
    assert cli("audit:verify", settings=AUDIT)["ok"]


def database_psql(target, statement):
    admin = os.environ["FRAMEWORK_TEST_ADMIN_URI"]
    url = admin.replace("dbname=framework_test", f"dbname={target}")
    out = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1", url],
                         input=statement, capture_output=True, text=True, timeout=20)
    assert out.returncode == 0, out.stderr
    return out.stdout.strip()


@case("an incomplete install refuses audited writes until install --force resumes it")
def _():
    database = "audit_resume"
    database_psql("framework_test", f"CREATE DATABASE {database} OWNER framework_migrator TEMPLATE template0")
    database_psql(database, f"""REVOKE ALL ON DATABASE {database} FROM PUBLIC;
        GRANT CONNECT ON DATABASE {database} TO framework_audit_writer, framework_audit_reader;
        REVOKE ALL ON SCHEMA public FROM PUBLIC; ALTER SCHEMA public OWNER TO framework_migrator;""")
    settings = env(AUDIT, FRAMEWORK_MIGRATION_DATABASE_URL=uri("framework_migrator", database),
                   FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer", database),
                   FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader", database))
    stored = lambda: database_psql(database, "SELECT count(*) || ':' || coalesce(string_agg(operation || '/' "
                                             "|| phase, ',' ORDER BY position), '') FROM fw_audit_entry")
    position = lambda: database_psql(database, "SELECT position FROM fw_audit_head")
    # The install entry cannot be written after the installing commit.
    database_psql(database, f"ALTER ROLE framework_audit_writer IN DATABASE {database} "
                            "SET default_transaction_read_only = on")
    try:
        assert install("--force", settings=settings, code=4)["error"]["code"] == "audit_install_incomplete"
    finally:
        database_psql(database, f"ALTER ROLE framework_audit_writer IN DATABASE {database} "
                                "RESET default_transaction_read_only")
    assert position() == "0" and stored() == "0:"
    # The incomplete store does not verify as an empty valid chain.
    # (Asserted at the end of the case, so the resume below still runs.)
    incomplete_verify = run(demo, "audit:verify", "--json", settings=settings)
    # An audited write before the install entry is refused and takes no position.
    assert error("migrate", "--force", settings=settings) == "audit_unavailable"
    assert error("migrate", "--force", settings=env(settings, FRAMEWORK_ENV="test")) == "audit_unavailable"
    assert position() == "0" and stored() == "0:"
    # Another key cannot complete the installation.
    other = keys / "second.seed"
    assert other.exists()
    assert install("--force", settings=env(settings, FRAMEWORK_AUDIT_KEY_FILE=str(other)),
                   code=4)["error"]["code"] == "audit_store_exists"
    assert position() == "0" and stored() == "0:"
    # The rerun resumes: it appends only the install entry.
    ledger_rows = database_psql(database, "SELECT string_agg(version, ',' ORDER BY version) "
                                          "FROM framework_internal.framework_audit_migrations")
    data = install("--force", settings=settings)["data"]
    assert data["status"] == "resumed" and data["head"] == {"position": 1, "capacity": 4096}, data
    assert [m["name"] for m in data["migrations"]] == ["create_operator_audit", "provision_demo_audit",
                                                      "add_audit_key_pin", "add_operator_grants"], data
    assert database_psql(database, "SELECT string_agg(version, ',' ORDER BY version) "
                                   "FROM framework_internal.framework_audit_migrations") == ledger_rows
    assert stored() == "1:audit:install/outcome", stored()
    assert install("--force", settings=settings, code=4)["error"]["code"] == "audit_store_exists"
    verified = cli("audit:verify", settings=settings)["data"]
    assert verified == {"verified": 1, "head": {"position": 1, "capacity": 4096},
                        "installation": data["installation"]}, verified
    assert cli("migrate", "--force", settings=settings)["ok"]
    assert stored() == "3:audit:install/outcome,migrate/intent,migrate/outcome", stored()
    assert incomplete_verify.returncode == 4, incomplete_verify
    reply = json.loads(incomplete_verify.stdout)
    assert reply["error"]["code"] == "audit_install_missing" and SCHEMA.accepts(reply), reply


@case("an existing production database upgrades: audit:install, then audited migrate --force")
def _():
    database = "audit_upgrade"
    admin = os.environ["FRAMEWORK_TEST_ADMIN_URI"]
    def psql(target, statement):
        url = admin.replace("dbname=framework_test", f"dbname={target}")
        out = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1", url],
                             input=statement, capture_output=True, text=True, timeout=20)
        assert out.returncode == 0, out.stderr
        return out.stdout.strip()
    psql("framework_test", f"CREATE DATABASE {database} OWNER framework_migrator TEMPLATE template0")
    psql(database, f"""REVOKE ALL ON DATABASE {database} FROM PUBLIC;
        GRANT CONNECT ON DATABASE {database} TO framework_audit_writer, framework_audit_reader;
        REVOKE ALL ON SCHEMA public FROM PUBLIC; ALTER SCHEMA public OWNER TO framework_migrator;""")
    upgrade = env(AUDIT, FRAMEWORK_MIGRATION_DATABASE_URL=uri("framework_migrator", database),
                  FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer", database),
                  FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader", database))
    # An existing installation: the application schema without the audit store.
    applied = cli("migrate", settings=env(upgrade, FRAMEWORK_ENV="test", FRAMEWORK_AUDIT_KEY_FILE=None,
                                          FRAMEWORK_AUDIT_WRITER_DATABASE_URL=None))["data"]
    assert len(applied) == 9 and "fw_audit" not in json.dumps(applied), applied
    assert error("migrate", "--force", settings=upgrade) == "audit_unavailable"
    assert install("--force", settings=upgrade)["data"]["head"]["position"] == 1
    assert cli("migrate", "--force", settings=upgrade)["data"] == []
    count = psql(database, "SELECT count(*) || ':' || string_agg(operation || '/' || phase, ',' ORDER BY position) "
                           "FROM fw_audit_entry")
    assert count == "3:audit:install/outcome,migrate/intent,migrate/outcome", count
    assert cli("audit:verify", settings=upgrade)["data"]["verified"] == 3
    # The application ledger never records the audit store.
    status = cli("migrate:status", settings=upgrade)["data"]
    assert [row["state"] for row in status] == ["applied"] * 9 and "add_audit_key_pin" not in json.dumps(status)


@case("development and test without audit configuration run and write no entries")
def _():
    before = entries()
    test = env(BASE, FRAMEWORK_ENV="test")
    assert cli("notes:create", "unaudited", settings=test)["ok"]
    assert cli("notes:create", "unaudited", settings=env(BASE, FRAMEWORK_ENV="development"))["ok"]
    assert entries() == before


@case("a production migrate --force with the audit configured records intent then Succeeded")
def _():
    before = entries()
    assert cli("migrate", "--force", settings=AUDIT)["ok"]
    assert_pair(new_entries(before), "migrate", "succeeded", "-", "0")
    before = entries()
    count = notes()
    assert cli("notes:create", "--force", "audited", settings=AUDIT)["ok"]
    assert notes() != count
    assert_pair(new_entries(before), "notes:create", "succeeded", "-", "0")


@case("a typed failure records Failed with its code and without its message")
def _():
    before = entries()
    assert error("notes:update", "--force", ARGV_SENTINEL, "body", settings=AUDIT, code=2) == "invalid_id"
    assert_pair(new_entries(before), "notes:update", "failed", "invalid_id", "2")
    before = entries()
    # No grant can bind an argument over 1024 bytes, so production refuses
    # it before the intent; in test the audited body records invalid_input.
    assert error("notes:create", "--force", ARGV_SENTINEL * 400, settings=AUDIT, code=3) == "grant_required"
    assert new_entries(before) == []
    # The store was installed in production and refuses test-environment
    # appends; record this one against a store marked as installed in test,
    # then restore the production marking.
    before = entries()
    sql("UPDATE fw_audit_head SET installation_environment = 'test'")
    try:
        result = run(demo, "notes:create", "--force", ARGV_SENTINEL * 400, "--json",
                     settings=env(AUDIT, FRAMEWORK_ENV="test"))
    finally:
        sql("UPDATE fw_audit_head SET installation_environment = 'production'")
    assert result.returncode == 2 and json.loads(result.stdout)["error"]["code"] == "invalid_input", result.stdout[-300:]
    assert ARGV_SENTINEL.encode() not in result.stdout + result.stderr
    assert_pair(new_entries(before), "notes:create", "failed", "invalid_input", "2", environment="test")
    dump = sql("SELECT coalesce(string_agg(row_to_json(e)::text, E'\\n'), '') FROM fw_audit_entry e")
    assert ARGV_SENTINEL not in dump, "argument in audit entries"


@case("guarded writes, audit:verify and generators write no entries; granted reads and previews are audited")
def _():
    before = state()
    assert error("migrate", settings=AUDIT, code=3) == "production_guard"
    assert error("notes:create", "body", settings=AUDIT, code=3) == "production_guard"
    assert cli("audit:verify", settings=AUDIT)["ok"] and cli("inspect", settings=AUDIT)["ok"]
    with tempfile.TemporaryDirectory(dir=root) as work:
        assert cli("make:migration", "create_gadgets", "--migration-version", "20261207120001",
                   settings=AUDIT, cwd=work)["ok"]
    assert state() == before
    # A granted production read or --pretend preview records its intent and
    # outcome (spec Decision 11).
    for args in (["migrate", "--pretend"], ["notes:list"], ["migrate:status"]):
        recorded = entries()
        assert cli(*args, settings=AUDIT)["ok"], args
        assert_pair(new_entries(recorded), args[0], "succeeded", "-", "0")


@case("a full audit refuses production writes with no effect")
def _():
    sql("UPDATE fw_audit_head SET capacity = position", role="MIGRATION")
    try:
        before = state()
        assert error("notes:create", "--force", "full", settings=AUDIT) == "audit_unavailable"
        assert error("migrate", "--force", settings=AUDIT) == "audit_unavailable"
        assert state() == before
    finally:
        sql("UPDATE fw_audit_head SET capacity = 4096", role="MIGRATION")


@case("an unavailable writer refuses production writes with no effect")
def _():
    before = state()
    sql("REVOKE INSERT ON fw_audit_entry FROM framework_audit_writer", role="MIGRATION")
    try:
        assert error("notes:create", "--force", "revoked", settings=AUDIT) == "audit_unavailable"
        assert error("migrate", "--force", settings=AUDIT) == "audit_unavailable"
    finally:
        sql("GRANT INSERT ON fw_audit_entry TO framework_audit_writer", role="MIGRATION")
    for changes in ({"FRAMEWORK_AUDIT_WRITER_DATABASE_URL": None},
                    {"FRAMEWORK_AUDIT_WRITER_DATABASE_URL": uri("framework_app")},
                    {"FRAMEWORK_AUDIT_KEY_FILE": None},
                    {"FRAMEWORK_AUDIT_KEY_FILE": str(keys / "absent.seed")},
                    {"FRAMEWORK_AUDIT_KEY_FILE": str(public_path)}):
        assert error("notes:create", "--force", "x", settings=env(AUDIT, **changes)) == "audit_unavailable", changes
    assert state() == before


@case("development and test with a failing audit configuration fail closed")
def _():
    before = state()
    for mode in ("test", "development"):
        for changes in ({"FRAMEWORK_AUDIT_KEY_FILE": str(keys / "absent.seed")},
                        {"FRAMEWORK_AUDIT_WRITER_DATABASE_URL": None},
                        {"FRAMEWORK_AUDIT_KEY_FILE": None}):
            settings = env(AUDIT, FRAMEWORK_ENV=mode, **changes)
            assert error("notes:create", "x", settings=settings) == "audit_unavailable", (mode, changes)
    # A complete configuration is refused too: the store records its
    # installation environment (production here), and an append from
    # another environment writes nothing (audit store v2).
    for mode in ("test", "development"):
        assert error("notes:create", "local", settings=env(AUDIT, FRAMEWORK_ENV=mode)) == "audit_unavailable", mode
    assert state() == before


@case("a store installed in test records audited writes in test")
def _():
    database = "audit_local_test"
    database_psql("framework_test", f"CREATE DATABASE {database} OWNER framework_migrator TEMPLATE template0")
    database_psql(database, f"""REVOKE ALL ON DATABASE {database} FROM PUBLIC;
        GRANT CONNECT ON DATABASE {database} TO framework_audit_writer, framework_audit_reader;
        REVOKE ALL ON SCHEMA public FROM PUBLIC; ALTER SCHEMA public OWNER TO framework_migrator;""")
    local = env(AUDIT, FRAMEWORK_ENV="test", FRAMEWORK_MIGRATION_DATABASE_URL=uri("framework_migrator", database),
                FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer", database),
                FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader", database))
    data = install(settings=local)["data"]
    assert data["environment"] == "test" and data["head"]["position"] == 1, data
    assert cli("migrate", settings=local)["ok"]
    stored = database_psql(database, "SELECT string_agg(operation || '/' || environment || '/' || phase || '/' || "
                                     "coalesce(outcome, '-'), ',' ORDER BY position) FROM fw_audit_entry")
    assert stored == ("audit:install/test/outcome/succeeded,migrate/test/intent/-,"
                      "migrate/test/outcome/succeeded"), stored
    # Another environment is refused against the same store, with no entry.
    assert error("migrate", settings=env(local, FRAMEWORK_ENV="development")) == "audit_unavailable"
    assert database_psql(database, "SELECT count(*) FROM fw_audit_entry") == "3"
    assert cli("audit:verify", settings=local)["data"]["verified"] == 3


@case("every write command refuses an invalid FRAMEWORK_ENV before any effect")
def _():
    plan = cli("migrate:index-plans")["data"][0]
    operation = "0" * 31 + "1"
    commands = [
        ["migrate", "--force"], ["migrate:rollback", "--force"], ["migrate:bootstrap", "demo_initial_six", "--force"],
        ["migrate:index", plan["name"], "--expect-checksum", plan["checksum"], "--force"],
        ["migrate:index-recover", plan["name"], "--expect-checksum", plan["checksum"],
         "--expect-attempt", "00000000-0000-4000-8000-000000000001", "--confirm-absent", "--force"],
        ["notes:create", "--force", "x"], ["notes:update", "--force", "1", "x"], ["notes:delete", "--force", "1"],
        ["queue:submit", "--operation-id", operation, "--mode", "summary"], ["queue:prune"], ["queue:work"],
        ["queue:retry", "--job-id", "1", "--operation-id", operation],
        ["queue:forget-retry", "--job-id", "1", "--operation-id", operation],
        ["event:publish", "--event-id", "0" * 23 + "1", "--mode", "summary"],
    ]
    before = state()
    for args in commands:
        assert error(*args, settings=env(AUDIT, FRAMEWORK_ENV="staging"), code=2) == "invalid_environment", args
    assert state() == before


@case("no argv, environment value, URL, path or message reaches an audit entry")
def _():
    sentinel_dir = root / PATH_SENTINEL
    sentinel_dir.mkdir()
    settings = env(AUDIT, AUDIT_SENTINEL_URL=f"postgresql://user:{ARGV_SENTINEL}@example.test/db")
    run(demo, "notes:create", "--force", ARGV_SENTINEL, settings=settings, cwd=str(sentinel_dir))
    run(demo, "notes:update", "--force", ARGV_SENTINEL, ARGV_SENTINEL, settings=settings, cwd=str(sentinel_dir))
    run(fixture, "fixture:raise", "--force", settings=settings, cwd=str(sentinel_dir))
    dump = sql("SELECT coalesce(string_agg(row_to_json(e)::text, E'\\n'), '') FROM fw_audit_entry e")
    assert dump, "no entries to check"
    for value in [*SENTINELS.values(), ARGV_SENTINEL, PATH_SENTINEL, str(root), "postgresql", "Body must"]:
        assert value not in dump, "sentinel in audit entries"
    assert "/" not in sql("SELECT coalesce(string_agg(application||version||operation||environment||phase||"
                          "coalesce(outcome,'')||coalesce(code,'')||trace||login||key_id, ''), '') FROM fw_audit_entry")


@case("an escaped exception records Fatal and prints the matching reference")
def _():
    before = entries()
    result = run(fixture, "fixture:raise", "--force", settings=AUDIT)
    assert result.returncode == 125 and result.stdout == b"", result
    match = REFERENCE.match(result.stderr)
    assert match, result.stderr
    trace = assert_pair(new_entries(before), "fixture:raise", "fatal", "-", "125")
    assert trace == match.group(1).decode()
    assert SENTINELS["AUDIT_SENTINEL_MESSAGE"].encode() not in result.stderr


@case("without entropy the original fixed fatal line is printed and audited writes refuse")
def _():
    broken = dict(EIO_BACKEND="test_private_marker_a1")
    result = run(fixture, "fixture:raise", settings=env(BASE, FRAMEWORK_ENV="test", **broken))
    assert (result.returncode, result.stdout, result.stderr) == (125, b"", FIXED), result
    before = state()
    result = run(fixture, "fixture:raise", "--force", "--json", settings=env(AUDIT, **broken))
    assert result.returncode == 4 and json.loads(result.stdout)["error"]["code"] == "audit_unavailable", result
    assert state() == before


def waiting(settings):
    process = subprocess.Popen([fixture, "fixture:wait", "--force"], env=settings, cwd=str(root),
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    line = process.stdout.readline()
    if line != b"ready\n":
        process.kill()
        raise AssertionError(f"fixture did not start: {line!r} {process.stderr.read()[-300:]!r}")
    return process


@case("SIGTERM during an audited command records Interrupted with status 143")
def _():
    before = entries()
    process = waiting(AUDIT)
    process.send_signal(signal.SIGTERM)
    # Keep stdin open until the exit: an end of input that arrives with the signal makes the fixture's
    # own reader fail, which Console.run documents as Failed (seen with io_uring).
    process.wait(timeout=30)
    _, stderr = process.communicate(timeout=30)
    assert process.returncode == 143, (process.returncode, stderr)
    assert_pair(new_entries(before), "fixture:wait", "interrupted", "sigterm", "143")


@case("a writer revoked after intent leaves the outcome unrecorded and keeps the exit status")
def _():
    before = entries()
    process = waiting(AUDIT)
    sql("REVOKE INSERT ON fw_audit_entry FROM framework_audit_writer", role="MIGRATION")
    try:
        stdout, stderr = process.communicate(b"go\n", timeout=60)
    finally:
        sql("GRANT INSERT ON fw_audit_entry TO framework_audit_writer", role="MIGRATION")
    assert process.returncode == 0, (process.returncode, stderr)
    assert stderr.decode() == INCOMPLETE and stdout == b"", (stdout, stderr)
    added = new_entries(before)
    assert len(added) == 1 and added[0][1:4] == ("fixture:wait", "production", "intent"), added


@case("audit:verify --json reports valid, truncated and tampered chains")
def _():
    count = len(entries())
    reply = cli("audit:verify", settings=AUDIT)
    installation = entries()[0][7]
    assert SCHEMA.accepts(reply) and reply["data"] == {"verified": count, "head": {"position": count, "capacity": 4096},
                                                       "installation": installation}, reply
    plain = run(demo, "audit:verify", settings=AUDIT)
    assert plain.returncode == 0 and plain.stdout.startswith(b"audit:verify\n"), plain
    assert cli("audit:verify", "--expect-head", str(count), settings=AUDIT)["ok"]
    for args, expected, code in [
            (["--expect-head", str(count + 5)], "audit_truncated", 4),
            (["--expect-head=-1"], "invalid_expected_head", 2),
            (["--expect-head", "01"], "invalid_expected_head", 2)]:
        reply = cli("audit:verify", *args, settings=AUDIT, code=code)
        assert SCHEMA.accepts(reply) and reply["error"]["code"] == expected, reply
    for changes, expected in [({"FRAMEWORK_AUDIT_PUBLIC_KEY_FILE": None}, "missing_configuration"),
                              ({"FRAMEWORK_AUDIT_READER_DATABASE_URL": None}, "missing_configuration"),
                              ({"FRAMEWORK_AUDIT_PUBLIC_KEY_FILE": str(seed_path)}, "invalid_configuration")]:
        reply = cli("audit:verify", settings=env(AUDIT, **changes), code=2)
        assert SCHEMA.accepts(reply) and reply["error"]["code"] == expected, (changes, reply)
    # Position 1 is the install entry, 2 and 3 the first audited migrate.
    sql("UPDATE fw_audit_entry SET exit_status = 1 WHERE position = 3", role="MIGRATION")
    reply = cli("audit:verify", settings=AUDIT, code=4)
    assert SCHEMA.accepts(reply), reply
    assert reply["error"] == {"code": "audit_bad_signature", "message": "Audit chain invalid at position 3"}, reply


@case("inspect lists the audit commands with their effect kinds")
def _():
    commands = {entry["name"]: entry["effect"] for entry in cli("inspect")["data"]["commands"]}
    assert commands["audit:key-init"] == "workspace_write" and commands["audit:verify"] == "database_read", commands
    assert commands["audit:install"] == "database_write", commands
    # The audit store has its own manifest and ledger, outside the application's.
    migrations = [entry["name"] for entry in cli("inspect")["data"]["migrations"]]
    assert not {"create_operator_audit", "provision_demo_audit", "add_audit_key_pin"} & set(migrations), migrations


@case("production --force writes of every migration command reach their bodies under the audit")
def _():
    plan = cli("migrate:index-plans")["data"][0]
    attempt = "00000000-0000-4000-8000-000000000001"
    for args, outcome, code, status in [
            (["migrate:index", plan["name"], "--expect-checksum", plan["checksum"], "--force"], "succeeded", "-", "0"),
            (["migrate:index-recover", plan["name"], "--expect-checksum", plan["checksum"],
              "--expect-attempt", attempt, "--confirm-absent", "--force"], "failed", None, "4"),
            (["migrate:bootstrap", "demo_initial_six", "--force"], "failed", "snapshot_target_not_empty", "4"),
            (["migrate:rollback", "--force"], "failed", "irreversible_migration", "4")]:
        before = entries()
        result = run(demo, *args, "--json", settings=AUDIT)
        reply = json.loads(result.stdout)
        added = new_entries(before)
        expected = code or reply["error"]["code"]
        assert expected != "audit_unavailable", (args, reply)
        assert_pair(added, args[0], outcome, expected, status)
        assert str(result.returncode) == status, (args, result.returncode, reply)
    assert cli("migrate:index-status", plan["name"], settings=AUDIT)["data"]["state"] == "applied"


@case("queue and event writes keep their production refusal and write no entries")
def _():
    # Registered with the Local_only selector: the registry refuses production
    # before the body, unaudited, with the body's own envelope and message.
    operation = "0" * 31 + "2"
    before = state()
    for args, message in [
            (["queue:submit", "--operation-id", operation, "--mode", "summary"], "Queue operations require development or test"),
            (["queue:prune"], "Queue operations require development or test"),
            (["queue:work"], "Queue operations require development or test"),
            (["queue:retry", "--job-id", "1", "--operation-id", operation], "Queue operations require development or test"),
            (["queue:forget-retry", "--job-id", "1", "--operation-id", operation],
             "Queue operations require development or test"),
            (["event:publish", "--event-id", "0" * 23 + "2", "--mode", "summary"],
             "Event operations require development or test")]:
        reply = cli(*args, settings=AUDIT, code=3)
        assert reply["error"] == {"code": "production_guard", "message": message}, reply
    assert state() == before


@case("audit_unavailable is published from notes-output-v2 and the newest contract is v4")
def _():
    reply = cli("notes:create", "--force", "x", settings=env(AUDIT, FRAMEWORK_AUDIT_KEY_FILE=None), code=4)
    assert reply["error"]["code"] == "audit_unavailable", reply
    assert NOTES_V3.accepts(reply) and NOTES_V2.accepts(reply) and not NOTES_V1.accepts(reply), reply
    assert cli("schema", "--operation", "notes:create")["data"]["contract"] == "notes-output-v4"


if failures:
    raise SystemExit(f"{len(failures)} audit CLI case(s) failed: {', '.join(failures)}")
print("Audit CLI: production refusal, outcomes, fatal reference, sentinels, key creation and verification verified.")
