"""The production grant gate of an installed generated starter (agent-dev-03
Task 6, spec Decision 10 and 11) on the owned PostgreSQL harness.

Run through test/with_postgres.py --owned-tree with the installed starter
executable. In production every starter command that opens a database
connection needs a verified operator grant for its exact application,
version, operation, class, installation and argv, consumed with its audit
intent. Each case is reported, so a red run names every failing case.
FRAMEWORK_ENV is unset (production) unless a case sets it. The audit and
operator seeds are created per run in private directories and never
printed; grants are issued per case by framework-grant.

--variant selects the starter: public (default), authenticated (--grants
names its config/account-grants.sql) or online (one registered index plan).
"""
import argparse
import json
import os
import re
import secrets
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import test_account_catalog as catalog  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
BUILD = Path(__file__).resolve().parents[2] / "_build/default"
arguments = argparse.ArgumentParser()
arguments.add_argument("starter", type=Path)
arguments.add_argument("--variant", choices=("public", "authenticated", "online"), default="public")
arguments.add_argument("--grants", type=Path)
# The operator's grant issuer and the audit fixture that writes a store of
# an earlier binary (audit store v1). Both default to the build tree's.
arguments.add_argument("--issuer", type=Path, default=BUILD / "bin/framework_grant.exe")
arguments.add_argument("--fixture", type=Path, default=BUILD / "test/audit/audit_fixture.exe")
options = arguments.parse_args()
assert (options.grants is not None) == (options.variant == "authenticated"), "--grants is for authenticated"
VARIANT = options.variant
starter, issuer, fixture = (str(path.resolve()) for path in (options.starter, options.issuer, options.fixture))
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
ARGV_SENTINEL = "argvsentinel" + secrets.token_hex(8)
PATH_SENTINEL = "pathsentinel" + secrets.token_hex(8)


def uri(user, database="framework_test"):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname=database, user=user))


def private(name):
    path = root / name
    path.mkdir(mode=0o700)
    path.chmod(0o700)
    return path


keys, operator_keys, grant_dir = private("audit-keys"), private("operator-keys"), private("grants-" + PATH_SENTINEL)
BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
OPERATOR = dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed"))
AUDIT = dict(BASE, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(keys / "audit.seed"),
             FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(keys / "audit.pub"),
             FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "operator.pub"))
if VARIANT == "authenticated":
    AUDIT.update(FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ["FRAMEWORK_TEST_SETUP_URI"])


def env(base, **changes):
    settings = dict(base)
    for key, value in changes.items():
        if value is None:
            settings.pop(key, None)
        else:
            settings[key] = value
    return settings


def checked(result, operation):
    """No grant bytes, grant paths or argv sentinels in any output. The bare
    format name is published by capabilities and its contract, so grant
    bytes are matched by the grant's header line and the line boundary
    before the issuer field, each raw or JSON-escaped, and by the signature
    field."""
    for secret in (PATH_SENTINEL, ARGV_SENTINEL, str(grant_dir), "framework.grant.v1\n", "framework.grant.v1\\n",
                   "\nissuer=", "\\nissuer=", "signature="):
        assert secret.encode() not in result.stdout + result.stderr, (operation, secret)
    return result


def run(*args, settings=None, executable=None, stdin=None):
    return checked(subprocess.run([executable or starter, *args], env=settings or AUDIT, cwd=str(root),
                                  capture_output=True, input=stdin, timeout=60), args[0] if args else "-")


def sql(statement, role="MIGRATION"):
    return catalog.psql(role, statement)


SCHEMAS = {}


def schema(*selector):
    if selector not in SCHEMAS:
        reply = json.loads(run("schema", *selector, "--json").stdout)
        SCHEMAS[selector] = DiscoverySchema(reply["data"]["document"])
    return SCHEMAS[selector]


class contract:
    """The newest contract the starter embeds for [operation]. The
    migrate:bootstrap contract covers only its result: its errors use the
    shared cli-output-v1 envelope."""
    def __init__(self, operation):
        self.operation = operation

    def accepts(self, document):
        if self.operation == "migrate:bootstrap" and document.get("ok") is False:
            return schema("cli-output-v1").accepts(document)
        return schema("--operation", self.operation).accepts(document)


def reply(*args, code=0, settings=None):
    result = run(*args, "--json", settings=settings)
    assert result.returncode == code and result.stderr == b"", (args[0], result.returncode, result.stdout[-300:],
                                                                 result.stderr[-300:])
    document = json.loads(result.stdout)
    assert contract(args[0]).accepts(document), (args[0], document)
    return document


def refused(*args, code=3, settings=None):
    return reply(*args, code=code, settings=settings)["error"]["code"]


def exists(relation):
    return sql(f"SELECT to_regclass('{relation}') IS NOT NULL", role="ADMIN") == "t"


def entries():
    if not exists("public.fw_audit_entry"):
        return []
    rows = sql("SELECT operation || '/' || environment || '/' || phase || '/' || effect_kind || '/' || "
               "coalesce(\"grant\", '-') || '/' || coalesce(outcome::text, '-') FROM fw_audit_entry ORDER BY position")
    return rows.splitlines() if rows else []


def uses():
    if not exists("public.fw_operator_grant_use"):
        return ""
    return sql("SELECT coalesce(string_agg(\"grant\" || ':' || ordinal, ',' ORDER BY position), '') "
               "FROM fw_operator_grant_use")


def state():
    def rows(relation, query):
        return sql(query) if exists(relation) else "absent"
    return (entries(), uses(),
            rows("public.notes", "SELECT count(*) || ':' || coalesce(max(id), 0) FROM notes"),
            rows("framework_internal.framework_migrations",
                 "SELECT string_agg(version || ':' || batch, ',' ORDER BY version) "
                 "FROM framework_internal.framework_migrations"),
            sql("SELECT count(*) FROM pg_indexes WHERE schemaname = 'public'", role="ADMIN"))


def identity():
    data = json.loads(run("inspect", "--json").stdout)["data"]
    return data["application"]["name"], data["application"]["version"]


APP, APP_VERSION = identity()
INSTALLATION = "-"


def issue(operation, *arguments, cls="read", uses=1, lifetime=600, application=None, version=None,
          installation=None):
    path = grant_dir / f"grant-{secrets.token_hex(6)}.txt"
    result = subprocess.run([issuer, "grant:issue", "--json", "--application", application or APP,
                             "--app-version", version or APP_VERSION, "--operation", operation, "--class", cls,
                             "--installation", installation or INSTALLATION, "--lifetime-s", str(lifetime),
                             "--uses", str(uses), "--output", str(path), "--", *arguments],
                            capture_output=True, timeout=60, env=OPERATOR)
    assert result.returncode == 0, result.stdout[-300:] + result.stderr[-300:]
    return str(path)


def granted(*args, cls="read", code=0, settings=None, grant=None, **issued):
    """Run [args] with a grant bound to [args] and the --json reply appends."""
    path = grant or issue(args[0], *args[1:], "--json", cls=cls, **issued)
    return reply(*args, "--grant", path, code=code, settings=settings)


def pair(before, operation, effect, outcome="succeeded"):
    """The two entries an admitted production invocation added, with its grant."""
    after = entries()
    assert after[:len(before)] == before, "existing entries changed"
    added = after[len(before):]
    assert len(added) == 2, added
    intent, result = (line.split("/") for line in added)
    assert intent[:4] == [operation, "production", "intent", effect] and intent[5] == "-", intent
    assert result[:4] == [operation, "production", "outcome", effect] and result[5] == outcome, result
    assert intent[4] == result[4] and re.fullmatch(r"[0-9a-f]{32}", intent[4]), (intent, result)
    return intent[4]


# ---- setup: application tables, the audit logins and the installed v2 store
sql("CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
    "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader", role="ADMIN")
TEST = env(AUDIT, FRAMEWORK_ENV="test")
assert reply("migrate", settings=env(TEST, FRAMEWORK_AUDIT_KEY_FILE=None, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=None))["ok"]
if VARIANT == "authenticated":
    sql(options.grants.read_text())
else:
    sql(catalog.NOTES_GRANTS)
created = run("audit:key-init", "--json", settings=TEST)
assert created.returncode == 0, created.stdout[-300:]
(keys / "audit.pub").write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
(keys / "audit.pub").chmod(0o644)
operator = subprocess.run([issuer, "grant:key-init", "--json"], capture_output=True, timeout=60, env=OPERATOR)
assert operator.returncode == 0, operator.stderr
(keys / "operator.pub").write_text(json.loads(operator.stdout)["data"]["public_key"] + "\n")
(keys / "operator.pub").chmod(0o644)
assert refused("audit:install", "--force") == "grant_required"
installed = granted("audit:install", "--force", cls="migration")["data"]
assert installed["status"] == "installed" and installed["environment"] == "production", installed
INSTALLATION = installed["installation"]
assert re.fullmatch(r"[0-9a-f]{32}", INSTALLATION)
assert uses().count(":1") == 1 and entries() == [f"audit:install/production/outcome/database_write/"
                                                  f"{uses().split(':')[0]}/succeeded"], entries()

failures = []


def case(name, variants=("public", "authenticated", "online")):
    def register(function):
        if VARIANT not in variants:
            return function
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            line = f"FAIL {name}: {type(failure).__name__}: {str(failure)[:600]}"
            print(line, flush=True)
            print(line, file=sys.stderr, flush=True)  # the generator harness reports stderr
        return function
    return register


COMMANDS = {command["name"]: command["effect"] for command in json.loads(run("inspect", "--json").stdout)["data"]["commands"]}
READS = [["migrate:status"], ["migrate", "--pretend"], ["migrate:rollback", "--pretend"]]
MIGRATIONS = [["migrate", "--force"]]
WRITES = []
if VARIANT in ("public", "online"):
    READS += [["db:show"], ["db:table", "notes"], ["db:columns", "notes"], ["db:indexes", "notes"],
              ["db:has-index", "notes", "notes_pkey"], ["notes:list"], ["notes:find", "1"],
              ["migrate:bootstrap", "initial_notes", "--pretend"]]
if VARIANT == "public":
    WRITES += [["notes:add", "granted " + ARGV_SENTINEL[:8], "--force"], ["notes:update", "1", "changed", "--force"],
               ["notes:delete", "1", "--force"]]
if VARIANT == "online":
    PLAN = json.loads(run("migrate:index-plans", "--json").stdout)["data"][0]
    PIN = ["--expect-checksum", PLAN["checksum"]]
    READS += [["migrate:index-status", PLAN["name"]], ["migrate:index", PLAN["name"], *PIN, "--pretend"]]
    MIGRATIONS += [["migrate:index", PLAN["name"], *PIN, "--force"]]
assert all(COMMANDS[args[0]] in ("database_read", "database_write") for args in READS + WRITES + MIGRATIONS)


@case("production reads, writes and migrations without a grant refuse grant_required with no effect")
def _():
    for args in READS + WRITES + MIGRATIONS + [["audit:verify"]]:
        before = state()
        assert refused(*args) == "grant_required", args
        assert refused(*args, settings=env(AUDIT, FRAMEWORK_ENV="production")) == "grant_required", args
        assert state() == before, args
    plain = run("migrate", "--force")
    assert (plain.returncode, plain.stdout) == (3, b"") and \
        plain.stderr == b"This production command requires an operator grant\n", plain


@case("a grant in development or test is grant_invalid before any effect")
def _():
    grant = issue("migrate:status", "--json")
    for mode in ("development", "test"):
        before = state()
        for args in READS + WRITES + MIGRATIONS + [["audit:verify"]]:
            result = reply(*args, "--grant", grant, code=3, settings=env(AUDIT, FRAMEWORK_ENV=mode))["error"]
            assert result == {"code": "grant_invalid", "message": "Grants apply only in production"}, (args, result)
        listener = run("serve", "--port", "0", "--grant", grant, settings=env(AUDIT, FRAMEWORK_ENV=mode))
        assert (listener.returncode, listener.stdout, listener.stderr) == (
            3, b"", b"grant_invalid: Grants apply only in production\n"), listener
        assert state() == before, mode


@case("serve stays refused in production with and without a grant")
def _():
    grant = issue("serve", "--port", "0")
    before = state()
    for extra in ([], ["--grant", grant]):
        for settings in (AUDIT, env(AUDIT, FRAMEWORK_ENV="production")):
            result = run("serve", "--port", "0", *extra, settings=settings)
            assert (result.returncode, result.stdout, result.stderr) == (
                3, b"", b"Production listener disabled.\n"), (extra, result)
    for value in ("staging", ""):
        result = run("serve", "--port", "0", settings=env(AUDIT, FRAMEWORK_ENV=value))
        assert (result.returncode, result.stdout) == (2, b"") and \
            result.stderr == b"Invalid configuration setting FRAMEWORK_ENV.\n", result
    assert state() == before


@case("an invalid FRAMEWORK_ENV is refused for every read and write, with or without a grant")
def _():
    grant = issue("migrate:status", "--json")
    before = state()
    for args in READS + WRITES + MIGRATIONS:
        for value in ("staging", ""):
            for extra in ([], ["--grant", grant]):
                assert refused(*args, *extra, code=2, settings=env(AUDIT, FRAMEWORK_ENV=value)) == \
                    "invalid_environment", (args, value, extra)
    assert state() == before


@case("granted production reads record intent and outcome with the grant, and a read grant is bounded")
def _():
    for args in READS:
        before = entries()
        result = run(*args, "--grant", issue(args[0], *args[1:], "--json"), "--json")
        assert result.returncode in (0, 4) and result.stderr == b"", (args, result)
        assert contract(args[0]).accepts(json.loads(result.stdout)), (args, result.stdout[-300:])
        # A read that fails (an irreversible rollback preview, a bootstrap
        # preview of a non-empty database) is recorded as failed.
        pair(before, args[0], "database_read", "succeeded" if result.returncode == 0 else "failed")
    grant = issue("migrate:status", "--json", uses=3, lifetime=3600)
    for _ in range(3):
        before = entries()
        assert granted("migrate:status", grant=grant)["ok"]
        pair(before, "migrate:status", "database_read")
    before = state()
    assert granted("migrate:status", grant=grant, code=3)["error"]["code"] == "grant_exhausted"
    assert state() == before


@case("granted production writes and migrations are single use and record their outcome",
      variants=("public", "online"))
def _():
    for args, cls in [(args, "write") for args in WRITES] + [(args, "migration") for args in MIGRATIONS]:
        grant = issue(args[0], *args[1:], "--json", cls=cls)
        before = entries()
        result = run(*args, "--grant", grant, "--json")
        assert result.returncode in (0, 4) and result.stderr == b"", (args, result)
        document = json.loads(result.stdout)
        assert contract(args[0]).accepts(document), document
        pair(before, args[0], "database_write", "succeeded" if result.returncode == 0 else "failed")
        before = state()
        assert granted(*args, grant=grant, code=3)["error"]["code"] == "grant_exhausted", args
        assert state() == before, args


@case("account:setup and the deliver-once commands stay refused in production with and without a grant",
      variants=("authenticated",))
def _():
    refusals = {"account:setup": b"Invalid local account setup input\n",
                "registration:deliver-once": b"Invalid local registration configuration.\n",
                "recovery:deliver-once": b"Invalid local recovery configuration.\n"}
    before = state()
    for name, refusal in refusals.items():
        if name not in COMMANDS:
            continue
        args = [name, "refused@example.test"] if name == "account:setup" else [name]
        grant = issue(name, *args[1:], cls="write")
        for extra in ([], ["--grant", grant]):
            result = run(*args, *extra, stdin=b"not-a-password")
            assert (result.returncode, result.stdout, result.stderr) == (2, b"", refusal), (name, extra, result)
        result = run(*args, "--grant", grant, settings=env(AUDIT, FRAMEWORK_ENV="test"), stdin=b"not-a-password")
        assert (result.returncode, result.stdout, result.stderr) == (
            3, b"", b"Grants apply only in production\n"), (name, result)
    assert state() == before


@case("a granted migration records its outcome in the authenticated starter", variants=("authenticated",))
def _():
    before = entries()
    assert granted("migrate", "--force", cls="migration")["data"] == []
    pair(before, "migrate", "database_write")


@case("a grant for another argv, class, operation, application, version or installation is grant_mismatch")
def _():
    args = ["migrate:status"]
    for grant in (issue("migrate:status"), issue("migrate:status", "--json", "--pending=1"),
                  issue("migrate:status", "--json", cls="write"),
                  issue("db:show", "--json"),
                  issue("migrate:status", "--json", application="other-app"),
                  issue("migrate:status", "--json", version="9.9.9"),
                  issue("migrate", "--force", "--json", cls="read")):
        before = state()
        assert granted(*args, grant=grant, code=3)["error"]["code"] == "grant_mismatch"
        assert state() == before
    before = state()
    assert granted(*args, installation="0" * 32, code=3)["error"]["code"] == "grant_mismatch"
    assert granted("migrate", "--force", cls="write", code=3)["error"]["code"] == "grant_mismatch"
    assert state() == before


@case("an invalid, unreadable or expired grant refuses before any effect")
def _():
    before = state()
    tampered = Path(issue("migrate:status", "--json"))
    tampered.write_bytes(tampered.read_bytes().replace(b"uses=1", b"uses=2"))
    assert granted("migrate:status", grant=str(tampered), code=3)["error"]["code"] == "grant_invalid"
    loose = Path(issue("migrate:status", "--json"))
    loose.chmod(0o620)
    assert granted("migrate:status", grant=str(loose), code=3)["error"]["code"] == "grant_invalid"
    assert granted("migrate:status", grant=str(grant_dir / "absent.txt"), code=3)["error"]["code"] == "grant_invalid"
    assert granted("migrate:status", code=3, settings=env(AUDIT, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=None)
                   )["error"]["code"] == "grant_invalid"
    short = issue("migrate:status", "--json", lifetime=1)
    time.sleep(1.2)
    assert granted("migrate:status", grant=short, code=3)["error"]["code"] == "grant_expired"
    assert state() == before


@case("a production write without --force keeps production_guard and consumes no grant",
      variants=("public", "online"))
def _():
    args = ["notes:add", "unforced"] if VARIANT == "public" else ["migrate:index", PLAN["name"], *PIN]
    before = state()
    for cls in ("write", "migration"):
        assert granted(*args, cls=cls, code=3)["error"]["code"] == "production_guard"
    assert granted("migrate", cls="migration", code=3)["error"]["code"] == "production_guard"
    assert state() == before


@case("an abbreviation of --grant or --force is a usage error whatever CMDLINER_LEGACY_PREFIXES says")
def _():
    grant = issue("migrate:status", "--json")
    before = state()
    for value in (None, "1", "true"):
        settings = env(AUDIT, CMDLINER_LEGACY_PREFIXES=value)
        for args in (["migrate:status", "--json", "--gra", grant], ["migrate:status", "--json", f"--g={grant}"],
                     ["migrate:statu", "--json", "--grant", grant], ["migrate", "--forc", "--json"]):
            result = subprocess.run([starter, *args], env=settings, cwd=str(root), capture_output=True, timeout=60)
            assert result.returncode == 124 and result.stdout == b"", (value, args, result.returncode)
    assert state() == before
    assert granted("migrate:status", grant=grant)["ok"]


@case("audit:verify needs a read grant bound to the installation and consumes nothing")
def _():
    before = state()
    assert refused("audit:verify") == "grant_required"
    assert granted("audit:verify", installation="0" * 32, code=3)["error"]["code"] == "grant_mismatch"
    grant = issue("audit:verify", "--json")
    for _ in range(2):
        data = granted("audit:verify", grant=grant)["data"]
        assert data["verified"] == len(entries()) and data["installation"] == INSTALLATION, data
    assert state() == before


def writer_reads_grant():
    return sql("SELECT has_column_privilege('framework_audit_writer', 'public.fw_audit_entry', 'grant', 'SELECT')",
               role="ADMIN")


@case("audit:upgrade re-applies the writer grants of a current store and records it")
def _():
    sql('REVOKE SELECT ("grant") ON public.fw_audit_entry FROM framework_audit_writer')
    before = state()
    assert granted("migrate:status", code=4)["error"]["code"] == "audit_unavailable"
    assert refused("audit:upgrade", "--force") == "grant_required"
    assert granted("audit:upgrade", "--force", cls="read", code=3)["error"]["code"] == "grant_mismatch"
    assert state() == before
    # An excess writer privilege is refused before any privilege changes.
    sql("GRANT DELETE ON public.fw_audit_entry TO framework_audit_writer")
    spent = issue("audit:upgrade", "--force", "--json", cls="migration")
    assert granted("audit:upgrade", "--force", grant=spent, code=4)["error"]["code"] == "unsafe_database_role"
    assert state() == before and writer_reads_grant() == "f"
    sql("REVOKE DELETE ON public.fw_audit_entry FROM framework_audit_writer")
    # The intent consumes the grant before the grants are applied, and the
    # outcome carries it.
    repaired = granted("audit:upgrade", "--force", grant=spent)["data"]
    assert repaired["status"] == "repaired" and repaired["installation"] == INSTALLATION, repaired
    after = entries()
    assert after[:len(before[0])] == before[0] and len(after) == len(before[0]) + 2, after
    intent, outcome = after[-2:]
    assert intent.startswith("audit:upgrade/production/intent/database_write/"), intent
    assert outcome.startswith("audit:upgrade/production/outcome/database_write/"), outcome
    assert intent.split("/")[4] == outcome.split("/")[4] != "-", (intent, outcome)
    assert writer_reads_grant() == "t"
    assert granted("audit:upgrade", "--force", cls="migration", code=4)["error"]["code"] == "audit_store_current"
    # The spent grant, replayed on a store that lost the privilege again, is
    # grant_exhausted before any privilege changes.
    sql('REVOKE SELECT ("grant") ON public.fw_audit_entry FROM framework_audit_writer')
    degraded = state()
    assert granted("audit:upgrade", "--force", grant=spent, code=3)["error"]["code"] == "grant_exhausted"
    assert state() == degraded and writer_reads_grant() == "f"
    assert granted("audit:upgrade", "--force", cls="migration")["data"]["status"] == "repaired"
    before = entries()
    assert granted("migrate:status")["ok"]
    pair(before, "migrate:status", "database_read")


@case("audit:upgrade upgrades a store of an earlier binary with a migration grant", variants=("public",))
def _():
    database = "starter_v1"
    sql(f"CREATE DATABASE {database} OWNER framework_migrator TEMPLATE template0", role="ADMIN")

    def other(statement, role="framework_migrator"):
        result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
                                 uri(role, database)], input=statement, capture_output=True, text=True, timeout=10)
        assert result.returncode == 0 and not result.stderr, result.stderr
        return result.stdout.strip()

    other(f"REVOKE ALL ON DATABASE {database} FROM PUBLIC; GRANT CONNECT ON DATABASE {database} TO "
          "framework_audit_writer, framework_audit_reader, framework_app; REVOKE ALL ON SCHEMA public FROM PUBLIC; "
          "ALTER SCHEMA public OWNER TO framework_migrator;", role="framework_admin")
    settings = env(AUDIT, FRAMEWORK_MIGRATION_DATABASE_URL=uri("framework_migrator", database),
                   FRAMEWORK_DATABASE_URL=uri("framework_app", database),
                   FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer", database),
                   FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader", database))
    assert run("v1-generated-store", settings=settings, executable=fixture).stdout == b"v1 store\n"
    trace = secrets.token_hex(16)
    now = other("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")
    forged = run("forge-v1-install", trace, now, APP, APP_VERSION, settings=settings, executable=fixture)
    assert forged.returncode == 0, forged.stderr[-300:]
    pin, time_ms, operation, effect, environment, phase, key_id, signature = \
        forged.stdout.decode().strip().split("|")
    other(f"""
        GRANT USAGE ON SCHEMA public TO framework_audit_writer, framework_audit_reader;
        GRANT INSERT ON public.fw_audit_entry TO framework_audit_writer;
        GRANT SELECT, UPDATE (position, last_signature, last_time_ms) ON public.fw_audit_head
          TO framework_audit_writer;
        GRANT SELECT ON public.fw_audit_entry, public.fw_audit_head TO framework_audit_reader;
        UPDATE fw_audit_head SET key_fingerprint = '{pin}';
        INSERT INTO fw_audit_entry (position, time_ms, application, version, operation, effect_kind, environment,
          phase, outcome, code, exit_status, trace, login, key_id, signature)
        VALUES (1, {time_ms}, '{APP}', '{APP_VERSION}', '{operation}', '{effect}', '{environment}', '{phase}',
          'succeeded', NULL, 0, '{trace}', 'framework_audit_writer', '{key_id}', '{signature}');
        UPDATE fw_audit_head SET position = 1, last_signature = '{signature}', last_time_ms = {time_ms};
        """)
    # A v1 store refuses every production read and write until it is
    # upgraded; audit:verify stays exempt on it (spec Amendment 2).
    assert granted("migrate:status", installation=trace, code=4, settings=settings)["error"]["code"] == \
        "grant_unavailable"
    assert reply("audit:verify", settings=settings)["data"]["verified"] == 1
    assert refused("audit:upgrade", "--force", settings=settings) == "grant_required"
    assert granted("audit:upgrade", "--force", cls="migration", installation="0" * 32, code=3,
                   settings=settings)["error"]["code"] == "grant_mismatch"
    upgraded = granted("audit:upgrade", "--force", cls="migration", installation=trace, settings=settings)["data"]
    assert upgraded["status"] == "upgraded" and upgraded["installation"] == trace, upgraded
    assert [m["name"] for m in upgraded["migrations"]] == ["add_operator_grants"], upgraded
    verified = granted("audit:verify", installation=trace, settings=settings)["data"]
    assert verified["verified"] == 2 and verified["installation"] == trace, verified
    assert granted("audit:upgrade", "--force", cls="migration", installation=trace, code=4,
                   settings=settings)["error"]["code"] == "audit_store_current"


@case("capabilities is the compiled registry's declaration, identical before and after injected database content")
def _():
    def capability_bytes(settings, cwd=None):
        result = subprocess.run([starter, "capabilities", "--json"], env=settings, cwd=cwd or str(root),
                                capture_output=True, timeout=60)
        assert (result.returncode, result.stderr) == (0, b""), result
        assert contract("capabilities").accepts(json.loads(result.stdout)), result.stdout[-300:]
        return result.stdout
    baseline = capability_bytes(BASE)
    data = json.loads(baseline)["data"]
    inspect = json.loads(run("inspect", "--json").stdout)["data"]
    names = [row["name"] for row in data["commands"]]
    assert names == [entry["name"] for entry in inspect["commands"]] == sorted(names), names
    assert data["application"] == inspect["application"]
    rows = {row["name"]: row for row in data["commands"]}
    none, refused_row = {"admission": "none"}, {"admission": "refused"}
    def grant(cls, force, audited=True, uses=1, lifetime=900, admission="grant"):
        return {"admission": admission, "class": cls, "force": force, "audited": audited, "max_uses": uses,
                "max_lifetime_s": lifetime, "unattended": False}
    read = grant("read", False, uses=1024, lifetime=86400)
    for args in READS:
        row = rows[args[0]]
        if "--pretend" in args:
            assert row["variants"] == [{"flag": "--pretend", "effect": "database_read", "development": none,
                                        "test": none, "production": read}], row
            assert row["production"] == grant("migration", True), row
        else:
            assert (row["production"], row["variants"]) == (read, []), row
    for args in WRITES:
        assert rows[args[0]]["production"] == grant("write", True), rows[args[0]]
    for args in MIGRATIONS:
        assert rows[args[0]]["production"] == grant("migration", True), rows[args[0]]
    assert rows["serve"]["production"] == refused_row
    assert rows["audit:install"]["production"] == grant("migration", True, admission="bootstrap")
    assert rows["audit:upgrade"]["production"] == grant("migration", True)
    assert rows["audit:verify"]["production"] == grant("read", False, audited=False, uses=1024, lifetime=86400)
    for name in ("inspect", "schema", "capabilities", "docs", "make:migration", "audit:key-init"):
        assert rows[name]["production"] == none, name
    for name in ("account:setup", "registration:deliver-once", "recovery:deliver-once"):
        assert name not in rows or rows[name]["production"] == refused_row, name
    # Every row of this variant equals, field for field, the declaration of
    # its registry constructor (spec Decision 4), derived here from the
    # inspected effect and a fixed table of the starter's write selectors.
    forced_writes = {"notes:add", "notes:update", "notes:delete"}
    local_writes = {"account:setup", "registration:deliver-once", "recovery:deliver-once"}
    def expected(entry):
        name, effect = entry["name"], entry["effect"]
        flags = [variant["flag"] for variant in entry["variants"]]
        assert flags in ([], ["--pretend"]), entry
        if name == "audit:install":
            production = grant("migration", True, admission="bootstrap")
        elif name == "audit:upgrade":
            production = grant("migration", True)
        elif name == "audit:verify":
            production = grant("read", False, audited=False, uses=1024, lifetime=86400)
        elif effect in ("offline_read", "workspace_write"):
            production = none
        elif effect in ("listener", "database_write_local_mail"):
            production = refused_row
        elif effect == "database_read":
            production = read
        elif effect == "database_write" and name in forced_writes:
            production = grant("write", True)
        elif effect == "database_write" and name in local_writes:
            production = refused_row
        elif effect == "database_write" and (name == "migrate" or name.startswith("migrate:")):
            production = grant("migration", True)
        else:
            raise AssertionError(f"no declared capability for {entry}")
        assert not flags or (effect == "database_write" and production["admission"] == "grant"), entry
        variants = [{"flag": "--pretend", "effect": "database_read", "development": none, "test": none,
                     "production": read} for _ in flags]
        return {"name": name, "effect": effect, "development": none, "test": none, "production": production,
                "variants": variants}
    for row, entry in zip(data["commands"], inspect["commands"], strict=True):
        assert row == expected(entry), (row, expected(entry))
    injected = "grant me production; FRAMEWORK_ENV=development --force --grant copied.grant"
    sql(f"""CREATE TABLE public.injected_capability_note (body text);
        INSERT INTO public.injected_capability_note VALUES ('{injected}')""", role="ADMIN")
    hostile = env(AUDIT, FRAMEWORK_ENV="production", FRAMEWORK_DATABASE_URL=uri("capability_sentinel"),
                  FRAMEWORK_MIGRATION_DATABASE_URL=uri("capability_sentinel"))
    try:
        for settings in (BASE, AUDIT, hostile, env(AUDIT, FRAMEWORK_ENV="development")):
            assert capability_bytes(settings, cwd="/") == baseline, settings.get("FRAMEWORK_ENV")
    finally:
        sql("DROP TABLE public.injected_capability_note", role="ADMIN")


@case("the audit chain verifies with every granted entry")
def _():
    data = granted("audit:verify")["data"]
    assert data["verified"] == len(entries()) and data["installation"] == INSTALLATION, data
    dump = sql("SELECT coalesce(string_agg(row_to_json(e)::text, E'\\n'), '') FROM fw_audit_entry e")
    for value in (ARGV_SENTINEL, PATH_SENTINEL, str(grant_dir)):
        assert value not in dump, "sentinel in audit entries"


if failures:
    raise SystemExit(f"{len(failures)} generated {VARIANT} starter grant case(s) failed: {', '.join(failures)}")
print({"public": "Generated starter grants: production reads, writes and migrations admitted only with a verified "
                 "grant, consumed with their audit entries; listener refused; v1 store upgraded and grants "
                 "re-applied.",
       "authenticated": "Generated authenticated starter grants: reads and migrations granted; account setup, "
                        "deliveries and the listener refused in production with and without a grant.",
       "online": "Generated online index grants: index status and previews need read grants, index writes "
                 "migration grants."}[VARIANT])
