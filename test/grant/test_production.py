"""The demo production gate (agent-dev-03 Task 5, spec Decision 10 and 11).

In production every demo invocation that opens a database connection needs
a verified operator grant for its exact application, version, operation,
class, installation and argv, consumed atomically with its audit intent.
Each case is reported, so a red run names every failing case. The audit and
operator seeds are created per run and never printed; grants are issued per
case by framework-grant (and, for windows the issuer cannot produce, by the
audit fixture). FRAMEWORK_ENV is unset (production) unless a case sets it.
"""
import hashlib
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "signed_url_once"))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "outbound"))
import test_account_catalog as catalog  # noqa: E402
import statements  # noqa: E402
import fixture as outbound_fixture  # noqa: E402
from build_c import resolve_prefix  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
demo, fixture, grant_exe, audit_fixture = (str(Path(arg).resolve()) for arg in sys.argv[1:5])
monitor_grants = Path(sys.argv[5]).read_text()
outbound_helper, openssl_prefix = Path(sys.argv[6]).resolve(), sys.argv[7]
process_guard, guard_fixture, demo_program = (Path(arg).resolve() for arg in sys.argv[8:11])
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])

ROLES = ("framework_app", "framework_migrator", "framework_monitor", "framework_audit_writer",
         "framework_audit_reader")
catalog.psql("ADMIN", "CREATE ROLE framework_monitor LOGIN; CREATE ROLE framework_audit_writer LOGIN; "
             "CREATE ROLE framework_audit_reader LOGIN; GRANT CONNECT ON DATABASE framework_test TO "
             "framework_monitor, framework_audit_writer, framework_audit_reader")
statements.enable("framework_app", diagnostics=True)
SESSION = re.compile(r"user=(" + "|".join(ROLES) + r")\b")


def uri(user):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname="framework_test", user=user))


def private(name):
    path = root / name
    path.mkdir(mode=0o700)
    path.chmod(0o700)
    return path


ARGV_SENTINEL = "argvsentinel" + secrets.token_hex(8)
PATH_SENTINEL = "pathsentinel" + secrets.token_hex(8)
keys, operator_keys, grant_dir = private("audit-keys"), private("operator-keys"), private("grants-" + PATH_SENTINEL)
OPERATOR_SEED = str(operator_keys / "operator.seed")
BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
AUDIT = dict(BASE, FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
             FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"],
             FRAMEWORK_MONITOR_DATABASE_URL=uri("framework_monitor"),
             FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(keys / "audit.seed"),
             FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(keys / "audit.pub"),
             FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "operator.pub"))


def env(base, **changes):
    settings = dict(base)
    for key, value in changes.items():
        if value is None:
            settings.pop(key, None)
        else:
            settings[key] = value
    return settings


def run(*args, settings=None, executable=None, timeout=60):
    return subprocess.run([executable or demo, *args], env=settings or AUDIT, cwd=str(root), capture_output=True,
                          timeout=timeout)


def sql(statement, role="MIGRATION"):
    return catalog.psql(role, statement)


SCHEMAS = {}


def contract(operation):
    """The newest contract the demo publishes for [operation]."""
    if operation not in SCHEMAS:
        reply = json.loads(run("schema", "--operation", operation, "--json").stdout)
        SCHEMAS[operation] = DiscoverySchema(reply["data"]["document"])
    return SCHEMAS[operation]


def checked(result, operation):
    """No grant bytes, grant paths or argv sentinels in any output."""
    for secret in (PATH_SENTINEL, ARGV_SENTINEL, str(grant_dir), "framework.grant.v1", "signature="):
        assert secret.encode() not in result.stdout + result.stderr, (operation, secret)
    return result


def reply(*args, code=0, settings=None, executable=None):
    result = checked(run(*args, "--json", settings=settings, executable=executable), args[0])
    assert result.returncode == code and result.stderr == b"", (args[0], result.returncode, result.stdout[-300:],
                                                                 result.stderr[-300:])
    document = json.loads(result.stdout)
    assert contract(args[0]).accepts(document), (args[0], document)
    return document


def refused(*args, code=3, settings=None):
    return reply(*args, code=code, settings=settings)["error"]["code"]


def observed(*args, settings=None, executable=None):
    result, error, _, window = statements.capture(lambda: run(*args, settings=settings, executable=executable))
    if error is not None:
        raise error
    return checked(result, args[0]), [line for line in statements.without_earlier_sessions(window)
                                      if SESSION.search(line)]


def sessions_of(lines, *roles):
    return [line for line in lines if any(f"user={role}" in line for role in roles)]


def entries():
    return sql("SELECT coalesce(string_agg(concat_ws('/', operation, phase, effect_kind, coalesce(\"grant\", '-'), "
               "coalesce(grant_key, '-'), coalesce(outcome::text, '-')), ',' ORDER BY position), '') "
               "FROM fw_audit_entry")


def uses():
    return sql("SELECT coalesce(string_agg(\"grant\" || ':' || ordinal, ',' ORDER BY position), '') "
               "FROM fw_operator_grant_use")


def state():
    return (entries(), uses(), sql("SELECT count(*) FROM notes"),
            sql("SELECT count(*) FROM framework_internal.framework_migrations"),
            sql("SELECT count(*) FROM pg_indexes WHERE indexname = 'notes_online_body'"))


# ---- setup: application tables, monitor grants and the installed audit store
# Every compiled application migration but the last is applied, one pinned
# step at a time (test environment, unaudited), so the bound migrate grant
# below has a pending migration to apply. The last one (no demo case reads
# its table) is applied by that case.
MIGRATIONS = json.loads(run("inspect", "--json").stdout)["data"]["migrations"]
for migration in MIGRATIONS[:-1]:
    catalog.cli("migrate", "--expect-version", migration["version"], "--expect-checksum", migration["checksum"],
                executable=demo)
sql(catalog.NOTES_GRANTS)
sql(monitor_grants)
created = run("audit:key-init", "--json", settings=env(AUDIT, FRAMEWORK_ENV="test"))
assert created.returncode == 0, created.stdout[-300:]
(keys / "audit.pub").write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
(keys / "audit.pub").chmod(0o644)
issued = subprocess.run([grant_exe, "grant:key-init", "--json"], capture_output=True, timeout=60,
                        env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=OPERATOR_SEED))
assert issued.returncode == 0, issued.stderr
(keys / "operator.pub").write_text(json.loads(issued.stdout)["data"]["public_key"] + "\n")
(keys / "operator.pub").chmod(0o644)


def issue(operation, *arguments, cls="read", uses=1, lifetime=600, application="framework-demo",
          version="0.1.0-dev", installation=None, seed=None):
    path = grant_dir / f"grant-{secrets.token_hex(6)}.txt"
    result = subprocess.run([grant_exe, "grant:issue", "--json", "--application", application,
                             "--app-version", version, "--operation", operation, "--class", cls,
                             "--installation", installation or INSTALLATION, "--lifetime-s", str(lifetime),
                             "--uses", str(uses), "--output", str(path), "--", *arguments],
                            capture_output=True, timeout=60, env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=seed or OPERATOR_SEED))
    assert result.returncode == 0, result.stdout[-300:] + result.stderr[-300:]
    return str(path)


INSTALLATION = "-"
bootstrap = issue("audit:install", "--force", "--json", cls="migration", installation="-")
installed = run("audit:install", "--force", "--grant", bootstrap, "--json")
assert installed.returncode == 0, installed.stdout[-300:]
INSTALLATION = json.loads(installed.stdout)["data"]["installation"]
sql(monitor_grants)  # now with the audit columns the monitor reads
assert re.fullmatch(r"[0-9a-f]{32}", INSTALLATION)

failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(failure).__name__}: {str(failure)[:600]}", flush=True)
        return function
    return register


PLAN = json.loads(run("migrate:index-plans", "--json").stdout)["data"][0]
READS = [["notes:list"], ["db:show"], ["migrate:status"], ["ops:status"], ["migrate", "--pretend"]]
WRITES = [(["notes:create", "--force", "granted"], "write"), (["migrate", "--force"], "migration"),
          (["migrate:index", PLAN["name"], "--expect-checksum", PLAN["checksum"], "--force"], "migration")]


@case("production reads without a grant refuse grant_required before any session")
def _():
    for args in READS + [["audit:verify"]]:
        before = state()
        result, sessions = observed(*args, "--json")
        assert result.returncode == 3, (args, result.returncode, result.stdout[-300:])
        assert json.loads(result.stdout)["error"]["code"] == "grant_required", (args, result.stdout[-300:])
        # audit:verify reads the head identity on its reader login first
        # (Amendment 2); no runtime, migration or monitor session opens.
        unexpected = sessions_of(sessions, "framework_app", "framework_migrator", "framework_monitor",
                                 *(() if args[0] == "audit:verify" else ("framework_audit_writer",
                                                                         "framework_audit_reader")))
        assert unexpected == [], (args, unexpected[:3])
        if args[0] == "audit:verify":
            # The pre-refusal read is observed: at least one reader session.
            assert sessions_of(sessions, "framework_audit_reader"), (args, sessions[:3])
        assert state() == before, args


@case("production writes and migrations without a grant refuse grant_required with no change")
def _():
    for args, _ in WRITES:
        before = state()
        result, sessions = observed(*args, "--json")
        assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_required", (
            args, result.stdout[-300:])
        assert sessions == [], (args, sessions[:3])
        assert state() == before, args


@case("a granted production read records intent and outcome with the grant and is single use")
def _():
    for args in READS:
        grant = issue(args[0], *args[1:], "--json")
        before = entries()
        assert reply(*args, "--grant", grant)["ok"], args
        added = entries()[len(before):].lstrip(",").split(",")
        nonce = Path(grant).read_text().split("\ngrant=")[1].split("\n")[0]
        assert added == [f"{args[0]}/intent/database_read/{nonce}/framework-operator-1/-",
                         f"{args[0]}/outcome/database_read/{nonce}/framework-operator-1/succeeded"], (args, added)
        after = state()
        assert refused(*args, "--grant", grant) == "grant_exhausted", args
        assert state() == after, args


@case("migrate --force requires a migration grant bound to --expect-version and --expect-checksum")
def _():
    # The compiled manifest's last two migrations: the last is still pending
    # (setup), so the admitted invocation applies exactly it.
    previous, last = MIGRATIONS[-2:]
    assert sql(f"SELECT count(*) FROM framework_internal.framework_migrations WHERE version = '{last['version']}'") \
        == "0", "the last migration is pending"

    def pinned(migration, checksum=None):
        return ["migrate", "--expect-version", migration["version"], "--expect-checksum",
                checksum or migration["checksum"], "--force"]
    target = pinned(last)
    grant = issue(*target, "--json", cls="migration")
    before = state()
    # Another version or checksum than the grant names (each varied alone),
    # the unpinned migrate and the same argv under a write-class grant:
    # grant_mismatch, no effect.
    for args, presented in ((pinned(previous), grant), (pinned(previous, last["checksum"]), grant),
                            (pinned(last, "0" * 64), grant), (["migrate", "--force"], grant),
                            (target, issue(*target, "--json", cls="write"))):
        assert refused(*args, "--grant", presented) == "grant_mismatch", args
        assert state() == before, args
    # The bound migration grant is admitted once: it applies the pending
    # migration (ok, exit 0), its intent and outcome carry the issued nonce,
    # and the second run is grant_exhausted with no effect.
    nonce = Path(grant).read_text().split("\ngrant=")[1].split("\n")[0]
    document = reply(*target, "--grant", grant)
    assert document["ok"] is True, document
    assert [step["version"] for step in document["data"]] == [last["version"]], document
    added = entries()[len(before[0]):].lstrip(",").split(",")
    assert added == [f"migrate/intent/database_write/{nonce}/framework-operator-1/-",
                     f"migrate/outcome/database_write/{nonce}/framework-operator-1/succeeded"], added
    assert sql(f"SELECT count(*) FROM framework_internal.framework_migrations WHERE version = '{last['version']}'") \
        == "1"
    after = state()
    assert refused(*target, "--grant", grant) == "grant_exhausted"
    assert state() == after


@case("a granted production write or migration runs once and records the grant")
def _():
    for args, cls in WRITES:
        grant = issue(args[0], *args[1:], "--json", cls=cls)
        before = entries()
        assert reply(*args, "--grant", grant)["ok"], args
        added = entries()[len(before):].lstrip(",").split(",")
        assert [entry.split("/")[1:3] for entry in added] == [["intent", "database_write"],
                                                              ["outcome", "database_write"]], (args, added)
        assert all(entry.split("/")[4] == "framework-operator-1" for entry in added), added
        after = state()
        assert refused(*args, "--grant", grant) == "grant_exhausted", args
        assert state() == after, args
    assert sql("SELECT count(*) FROM pg_indexes WHERE indexname = 'notes_online_body'") == "1"


@case("a grant on a write without --force is production_guard and is not consumed")
def _():
    grant = issue("notes:create", "unforced", "--json", cls="write")
    before = state()
    assert refused("notes:create", "unforced", "--grant", grant) == "production_guard"
    assert state() == before
    grant = issue("notes:create", "--force", "forced", "--json", cls="write")
    assert reply("notes:create", "--force", "forced", "--grant", grant)["ok"]


@case("--pretend in production needs a read grant, not a migration grant")
def _():
    migration = issue("migrate", "--pretend", "--json", cls="migration")
    before = state()
    assert refused("migrate", "--pretend", "--grant", migration) == "grant_mismatch"
    assert state() == before


@case("ops:status accepts a bounded read grant up to its uses")
def _():
    grant = issue("ops:status", "--json", uses=3, lifetime=86400)
    for _ in range(3):
        assert reply("ops:status", "--grant", grant)["ok"]
    before = state()
    assert refused("ops:status", "--grant", grant) == "grant_exhausted"
    assert state() == before


@case("audit:verify requires a read grant bound to the installation and appends nothing")
def _():
    grant = issue("audit:verify", "--json")
    before = state()
    for _ in range(2):
        verified = reply("audit:verify", "--grant", grant)["data"]
        assert verified["installation"] == INSTALLATION, verified
    assert state() == before
    other = issue("audit:verify", "--json", installation=secrets.token_hex(16))
    assert refused("audit:verify", "--grant", other) == "grant_mismatch"
    write = issue("audit:verify", "--json", cls="write")
    assert refused("audit:verify", "--grant", write) == "grant_mismatch"
    assert state() == before


@case("a swapped operator public key with a grant signed by its own seed is grant_unavailable with no effect")
def _():
    # Another valid ML-DSA-65 operator key, not the one pinned in the head:
    # FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE names it and each grant is signed
    # by its seed, so the signature verifies locally, but the head's operator
    # pin differs (spec Decision 7): grant_unavailable, exit 4, before any
    # application session, with no entry and no use.
    other_keys = private("other-operator-keys")
    other_seed = str(other_keys / "operator.seed")
    created = subprocess.run([grant_exe, "grant:key-init", "--json"], capture_output=True, timeout=60,
                             env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=other_seed))
    assert created.returncode == 0, created.stderr
    other_public = json.loads(created.stdout)["data"]["public_key"]
    assert other_public != (keys / "operator.pub").read_text().strip()
    (other_keys / "operator.pub").write_text(other_public + "\n")
    (other_keys / "operator.pub").chmod(0o644)
    swapped = env(AUDIT, FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(other_keys / "operator.pub"))
    for args, cls in ((["notes:list"], "read"), (["notes:create", "--force", "swapped"], "write"),
                      (["migrate", "--force"], "migration"), (["audit:verify"], "read")):
        grant = issue(args[0], *args[1:], "--json", cls=cls, seed=other_seed)
        before = state()
        result, sessions = observed(*args, "--grant", grant, "--json", settings=swapped)
        document = json.loads(result.stdout)
        assert result.returncode == 4 and document["error"]["code"] == "grant_unavailable", (
            args, result.returncode, result.stdout[-300:])
        assert contract(args[0]).accepts(document), (args, document)
        assert sessions_of(sessions, "framework_app", "framework_migrator", "framework_monitor") == [], (
            args, sessions[:3])
        assert state() == before, args
        # The same grant under the pinned key file fails its signature, and
        # a grant from the pinned seed fails it under the swapped file.
        assert refused(*args, "--grant", grant) == "grant_invalid", args
        assert refused(*args, "--grant", issue(args[0], *args[1:], "--json", cls=cls), settings=swapped) == \
            "grant_invalid", args
        assert state() == before, args


@case("each mismatch of argv, operation, class, application, version, installation or environment is grant_mismatch")
def _():
    variants = [
        (issue("notes:create", "--force", "other", "--json", cls="write"), ["notes:create", "--force", "body"]),
        (issue("notes:list", "--json"), ["db:show"]),
        (issue("notes:list", "--json", cls="write"), ["notes:list"]),
        (issue("notes:list", "--json", application="framework-other"), ["notes:list"]),
        (issue("notes:list", "--json", version="0.2.0"), ["notes:list"]),
        (issue("notes:list", "--json", installation=secrets.token_hex(16)), ["notes:list"]),
        (issue("notes:create", "--force", ARGV_SENTINEL, "--json", cls="write"),
         ["notes:create", "--force", ARGV_SENTINEL + "x"]),
    ]
    for grant, args in variants:
        before = state()
        assert refused(*args, "--grant", grant) == "grant_mismatch", args
        assert state() == before, args
    # An installation environment that is not the invocation's.
    grant = issue("notes:list", "--json")
    before = state()
    sql("UPDATE fw_audit_head SET installation_environment = 'test'")
    try:
        assert refused("notes:list", "--grant", grant) == "grant_mismatch"
    finally:
        sql("UPDATE fw_audit_head SET installation_environment = 'production'")
    assert state() == before
    assert reply("notes:list", "--grant", grant)["ok"]


def notes_body(note):
    return sql(f"SELECT body FROM notes WHERE id = {int(note)}")


@case("arguments after -- are bound verbatim, so a --grant there cannot pass the argv binding")
def _():
    # Cmdliner treats every token after -- as a positional value. A grant
    # signed for `notes:update --force --json -- ID` must not admit
    # `... -- ID --grant=PAYLOAD`, whose PAYLOAD would become the body.
    assert reply("notes:create", "--force", "smuggle-target", "--grant",
                 issue("notes:create", "--force", "smuggle-target", "--json", cls="write"))["ok"]
    note = sql("SELECT max(id) FROM notes")
    payload = "--grant=" + ARGV_SENTINEL
    shapes = [
        # --grant=VALUE after the separator, filling the BODY positional.
        (issue("notes:update", "--force", "--json", "--", note, cls="write"),
         ["notes:update", "--force", "--json", "--", note, payload]),
        # --grant VALUE after the separator, filling both positionals.
        (issue("db:has-index", "--json", "--"),
         ["db:has-index", "--json", "--", "--grant", "notes" + ARGV_SENTINEL]),
        (issue("notes:update", "--force", "--json", "--", cls="write"),
         ["notes:update", "--force", "--json", "--", "--grant", note]),
    ]
    for grant, args in shapes:
        body, before = notes_body(note), state()
        operation, separator = args[0], args.index("--")
        argv = [*args[:separator], "--grant", grant, *args[separator:]]
        result, sessions = observed(*argv)
        assert result.returncode == 3, (operation, result.returncode, result.stdout[-300:], result.stderr[-300:])
        document = json.loads(result.stdout)
        assert document["error"]["code"] == "grant_mismatch", (operation, document)
        assert contract(operation).accepts(document), (operation, document)
        assert sessions == [], (operation, sessions[:3])
        assert state() == before and notes_body(note) == body, operation
    # The separator itself is part of the bound argv: the same arguments
    # with it run only under a grant that names it.
    grant = issue("notes:update", "--force", "--json", "--", note, "rebound", cls="write")
    result = run("notes:update", "--force", "--json", "--grant", grant, "--", note, "rebound")
    assert result.returncode == 0 and json.loads(result.stdout)["ok"], result.stdout[-300:]
    assert notes_body(note) == "rebound"
    without = issue("notes:update", "--force", "--json", note, "again", cls="write")
    before = state()
    result = run("notes:update", "--force", "--json", "--grant", without, "--", note, "again")
    assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_mismatch", result.stdout
    assert state() == before


@case("a repeated --grant before the separator is a usage error with no effect")
def _():
    first, second = issue("notes:list", "--json"), issue("notes:list", "--json")
    for argv in (["notes:list", "--json", "--grant", first, "--grant", second],
                 ["notes:list", "--json", "--grant=" + first, "--grant", second],
                 ["notes:list", "--grant", first, "--json", "--grant=" + first]):
        before = state()
        result, sessions = observed(*argv)
        assert result.returncode == 124 and result.stdout == b"", (result.returncode, result.stdout[-300:])
        assert b"--grant" in result.stderr, result.stderr[-300:]
        assert sessions == [] and state() == before, sessions[:3]
    # Neither grant was consumed.
    assert reply("notes:list", "--grant", first)["ok"] and reply("notes:list", "--grant", second)["ok"]


@case("Cmdliner legacy option prefixes stay disabled whatever CMDLINER_LEGACY_PREFIXES says")
def _():
    # With legacy prefixes Cmdliner would read --gra as --grant (and --forc
    # as --force, notes:lis as notes:list), while the bound argv keeps the
    # abbreviation. The registry matches option and command names in full.
    grant = issue("notes:list", "--json")
    write = issue("notes:create", "--force", "prefixed", "--json", cls="write")
    for value in ("1", "true", "yes"):
        for settings, argv in (
                (AUDIT, ["notes:list", "--json", "--gra", grant]),
                (AUDIT, ["notes:list", "--json", "--g=" + grant]),
                (AUDIT, ["notes:lis", "--json", "--grant", grant]),
                (AUDIT, ["notes:create", "--forc", "prefixed", "--json", "--grant", write]),
                (env(AUDIT, FRAMEWORK_ENV="development"), ["notes:create", "--forc", "prefixed", "--js"]),
                (env(AUDIT, FRAMEWORK_ENV="development"), ["inspect", "--js"])):
            before = state()
            result, sessions = observed(*argv, settings=env(settings, CMDLINER_LEGACY_PREFIXES=value))
            assert result.returncode == 124 and result.stdout == b"", (value, argv[0], result.returncode,
                                                                       result.stdout[-300:])
            assert sessions == [] and state() == before, (value, argv[0], sessions[:3])
    # Neither grant was read or consumed.
    assert reply("notes:list", "--grant", grant)["ok"]
    assert reply("notes:create", "--force", "prefixed", "--grant", write)["ok"]


@case("an invalid FRAMEWORK_ENV refuses production reads in the registry with no session")
def _():
    grant = issue("ops:status", "--json")
    for value in ("staging", ""):
        settings = env(AUDIT, FRAMEWORK_ENV=value)
        for args in (["ops:status"], ["migrate:status"], ["notes:list"], ["db:show"], ["migrate", "--pretend"]):
            for extra in ((), ("--grant", grant)):
                before = state()
                result, sessions = observed(*args, *extra, "--json", settings=settings)
                assert result.returncode == 2, (value, args, extra, result.stdout[-300:], result.stderr[-300:])
                document = json.loads(result.stdout)
                assert document["error"]["code"] == "invalid_environment", (value, args, document)
                assert contract(args[0]).accepts(document), (args, document)
                assert sessions == [], (value, args, sessions[:3])
                assert state() == before, (value, args)
    assert reply("ops:status", "--grant", grant)["ok"]


@case("the registry itself refuses a production listener before its body runs")
def _():
    # The fixture's listener body prints a marker on stderr; only the
    # registry stands between it and production.
    grant = issue("fixture:listen", cls="write")
    for extra in ((), ("--grant", grant)):
        for gate in ("granted", "refuse"):
            for settings, expected in ((AUDIT, (3, b"Production listener disabled\n")),
                                       (env(AUDIT, FRAMEWORK_ENV="production"), (3, b"Production listener disabled\n")),
                                       (env(AUDIT, FRAMEWORK_ENV="staging"), (2, b"Invalid environment\n"))):
                if gate == "refuse" and extra:
                    continue  # the hook-gate registry has no --grant option
                result, sessions = observed("fixture:listen", *extra, executable=fixture,
                                            settings=env(settings, FIXTURE_GATE=gate))
                assert (result.returncode, result.stderr) == expected, (gate, extra, result.stderr[-300:])
                assert result.stdout == b"" and sessions == [], (gate, extra, sessions[:3])
    result, sessions = observed("fixture:listen", executable=fixture,
                                settings=env(AUDIT, FIXTURE_GATE="granted", FRAMEWORK_ENV="development"))
    assert (result.returncode, result.stderr) == (0, b"fixture_listener_body\n"), result.stderr[-300:]


def shifted(operation, shift_ms, *arguments):
    path = grant_dir / f"shifted-{secrets.token_hex(6)}.txt"
    result = subprocess.run([audit_fixture, "issue-shifted-read", str(path), secrets.token_hex(16), operation,
                             INSTALLATION, str(shift_ms), *arguments], capture_output=True, timeout=60,
                            env=dict(BASE, FRAMEWORK_OPERATOR_KEY_FILE=OPERATOR_SEED))
    assert result.returncode == 0 and result.stdout == b"issued\n", result.stderr[-300:]
    return str(path)


@case("grants outside their window are grant_expired locally and by database time")
def _():
    # +30 s: within the 60 s local skew allowance, refused by database time
    # in the intent transaction; +120 s and an expired window: refused
    # locally before any connection.
    for shift in (30_000, 120_000, -700_000):
        grant = shifted("notes:list", shift, "--json")
        before = state()
        result, sessions = observed("notes:list", "--grant", grant, "--json")
        assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_expired", (
            shift, result.stdout[-300:])
        if shift != 30_000:
            assert sessions == [], (shift, sessions[:3])
        assert sessions_of(sessions, "framework_app") == [], (shift, sessions[:3])
        assert state() == before, shift


@case("a grant file that is a link, group-writable, foreign-owned or over 16 KiB is grant_invalid")
def _():
    good = issue("notes:list", "--json")
    link = grant_dir / "link.txt"
    link.symlink_to(good)
    writable = grant_dir / "writable.txt"
    writable.write_bytes(Path(good).read_bytes())
    writable.chmod(0o620)
    large = grant_dir / "large.txt"
    large.write_bytes(Path(good).read_bytes() + b"\n" + b"x" * 16384)
    large.chmod(0o600)
    tampered = grant_dir / "tampered.txt"
    tampered.write_bytes(Path(good).read_bytes().replace(b"uses=1", b"uses=2"))
    tampered.chmod(0o600)
    candidates = [link, writable, large, tampered, grant_dir / "missing.txt"]
    if os.geteuid() == 0:
        foreign = grant_dir / "foreign.txt"
        foreign.write_bytes(Path(good).read_bytes())
        os.chown(foreign, 65534, 65534)
        candidates.append(foreign)
    else:
        print("NOTE foreign-owned grant file not created: not running as root; test_custody.exe checks the "
              "owner predicate with an injected effective user", flush=True)
    for path in candidates:
        before = state()
        result, sessions = observed("notes:list", "--grant", str(path), "--json")
        assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_invalid", (
            path.name, result.stdout[-300:])
        assert sessions == [], (path.name, sessions[:3])
        assert state() == before, path.name
    assert reply("notes:list", "--grant", good)["ok"]


@case("development and test run without grants and refuse --grant as grant_invalid with no effect")
def _():
    grant = issue("notes:list", "--json")
    for environment in ("development", "test"):
        settings = env(BASE, FRAMEWORK_ENV=environment, FRAMEWORK_DATABASE_URL=AUDIT["FRAMEWORK_DATABASE_URL"],
                       FRAMEWORK_MIGRATION_DATABASE_URL=AUDIT["FRAMEWORK_MIGRATION_DATABASE_URL"])
        assert reply("notes:list", settings=settings)["ok"]
        assert reply("migrate:status", settings=settings)["ok"]
        before = state()
        for args in (["notes:list"], ["notes:create", "--force", "x"], ["migrate", "--pretend"],
                     ["queue:prune"], ["audit:verify"]):
            result, sessions = observed(*args, "--grant", grant, "--json", settings=settings)
            assert result.returncode == 3, (environment, args, result.stdout[-300:])
            document = json.loads(result.stdout)
            assert document["error"] == {"code": "grant_invalid", "message": "Grants apply only in production"}, (
                environment, args, document)
            assert contract(args[0]).accepts(document), (args, document)
            assert sessions_of(sessions, "framework_app", "framework_migrator", "framework_audit_writer") == [], (
                environment, args, sessions[:3])
        assert state() == before, environment
    assert reply("notes:list", "--grant", grant)["ok"]


@case("queue, event, serve and local-only commands keep their production refusals with or without a grant")
def _():
    for args, message in ((["queue:prune"], "Queue operations require development or test"),
                          (["queue:status", "--operation-id", secrets.token_hex(16), "--mode", "summary"],
                           "Queue operations require development or test"),
                          (["event:publish", "--event-id", secrets.token_hex(12), "--mode", "summary"],
                           "Event operations require development or test")):
        grant = issue(args[0], *args[1:], "--json", cls="write")
        for extra in ((), ("--grant", grant)):
            result, sessions = observed(*args, *extra, "--json")
            assert result.returncode == 3, (args, extra, result.stdout[-300:])
            assert json.loads(result.stdout)["error"] == {"code": "production_guard", "message": message}, args
            assert sessions == [], (args, sessions[:3])
    grant = issue("serve", cls="write")
    for extra in ((), ("--grant", grant)):
        for settings in (AUDIT, env(AUDIT, FRAMEWORK_ENV="production")):
            result, sessions = observed("serve", "--accounts", *extra, settings=settings)
            assert (result.returncode, result.stdout, result.stderr) == (3, b"", b"Production listener disabled\n"), (
                extra, result.stderr[-300:])
            assert sessions == [], (extra, sessions[:3])
    result = run("serve", "--grant", grant, settings=env(AUDIT, FRAMEWORK_ENV="development"))
    assert (result.returncode, result.stderr) == (3, b"grant_invalid: Grants apply only in production\n"), result


@case("grant verification runs outside every database checkout")
def _():
    grant = issue("db:show", "--json")
    mark, release = root / "verify-mark", root / "verify-release"
    settings = env(AUDIT, FIXTURE_GATE="granted", FIXTURE_MARK=str(mark), FIXTURE_RELEASE=str(release))
    child = subprocess.Popen([fixture, "db:show", "--grant", grant, "--json"], env=settings, cwd=str(root),
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        deadline = time.monotonic() + 30
        while not mark.exists():
            assert child.poll() is None and time.monotonic() < deadline, "the verify hook was not reached"
            time.sleep(0.02)
        roles = "', '".join(ROLES)
        open_now = sql(f"SELECT count(*) FROM pg_stat_activity WHERE usename IN ('{roles}')", role="ADMIN")
        assert open_now == "0", open_now
        release.touch()
        out, err = child.communicate(timeout=60)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    assert child.returncode == 0, (out[-300:], err[-300:])
    assert json.loads(out)["ok"], out[-300:]


# ---- outbound-01 Task 9: the external class. The helper copy, its work
# directory and a trust manifest with a root made for this run live in the
# test's private tree. The demo's two endpoints name localhost, whose
# loopback address every external endpoint refuses, so nothing connects.
outbound_dir = private("outbound")
(outbound_dir / "work").mkdir(mode=0o700)
shutil.copyfile(outbound_helper, outbound_dir / "helper")
(outbound_dir / "helper").chmod(0o500)
outbound_pki = outbound_fixture.Pki(resolve_prefix(openssl_prefix))
(outbound_dir / "root.der").write_bytes(outbound_pki.root("root").read_bytes())
(outbound_dir / "root.der").chmod(0o600)
outbound_pki.directory.cleanup()
(outbound_dir / "trust.txt").write_text("framework.outbound.trust.v1\n" + "".join(
    f"endpoint={name} root={outbound_dir}/root.der crl=-\n" for name in ("status-local", "status-other")))
(outbound_dir / "trust.txt").chmod(0o600)
OUTBOUND_SETTINGS = dict(FRAMEWORK_OUTBOUND_HELPER=str(outbound_dir / "helper"),
                         FRAMEWORK_OUTBOUND_WORK_DIRECTORY=str(outbound_dir / "work"),
                         FRAMEWORK_OUTBOUND_TRUST_FILE=str(outbound_dir / "trust.txt"))
OUTBOUND = env(AUDIT, **OUTBOUND_SETTINGS)
CHECK = ("outbound:check", "--force", "--outbound", "status-local")
LOOPBACK = "address_refused:loopback"


def external(args, **fields):
    return issue(args[0], *args[1:], "--json", cls="external", **fields)


def calls(document):
    return [(row["endpoint"], row["result"]) for row in document["data"]["calls"]]


def added(before):
    return [entry for entry in entries()[len(before):].lstrip(",").split(",") if entry]


@case("outbound external grant: required, scoped, single use, expiry")
def _():
    before = state()
    result, sessions = observed(*CHECK, "--json", settings=OUTBOUND)
    assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_required", result.stdout
    assert sessions == [] and state() == before, sessions[:3]
    grant = external(CHECK)
    # The call passed the grant and reached address admission. Its refusal is
    # a failed check (E13): every row in an ordinary envelope, exit 1.
    document = reply(*CHECK, "--grant", grant, code=1, settings=OUTBOUND)
    assert document["ok"] and calls(document) == [("status-local", LOOPBACK)], document
    nonce = Path(grant).read_text().split("\ngrant=")[1].split("\n")[0]
    assert added(before[0]) == [f"outbound:check/intent/external_effect/{nonce}/framework-operator-1/-",
                                f"outbound:check/outcome/external_effect/{nonce}/framework-operator-1/failed"], (
        added(before[0]))
    assert sql("SELECT outcome::text || '/' || code || '/' || exit_status FROM fw_audit_entry "
               "ORDER BY position DESC LIMIT 1") == "failed/calls_failed/1"
    # The entry holds no endpoint, host, address or result.
    row = sql("SELECT string_agg(e::text, ' ') FROM fw_audit_entry e WHERE operation = 'outbound:check'")
    for text in ("status-local", "status-other", "localhost", "loopback", "health"):
        assert text not in row, text
    after = state()
    assert refused(*CHECK, "--grant", grant, settings=OUTBOUND) == "grant_exhausted"
    # The signed argv is exact: another endpoint, one more endpoint, the same
    # name as an internal endpoint, the probe flag or a repeated option is
    # another invocation.
    for change in (("outbound:check", "--force", "--outbound", "status-other"),
                   (*CHECK, "--outbound", "status-other"), (*CHECK, "--probe-unlisted"),
                   (*CHECK, "--outbound", "status-local")):
        assert refused(*CHECK, "--grant", external(change), settings=OUTBOUND) == "grant_mismatch", change
        assert refused(*change, "--grant", external(CHECK), settings=OUTBOUND) == "grant_mismatch", change
    # Only the external class admits it, and an external grant admits nothing else.
    for cls in ("read", "write", "migration"):
        other = issue(CHECK[0], *CHECK[1:], "--json", cls=cls)
        assert refused(*CHECK, "--grant", other, settings=OUTBOUND) == "grant_mismatch", cls
    assert refused("notes:list", "--grant", external(("notes:list",))) == "grant_mismatch"
    late = external(CHECK, lifetime=1)
    time.sleep(1.5)
    assert refused(*CHECK, "--grant", late, settings=OUTBOUND) == "grant_expired"
    assert state() == after


@case("outbound grant lists endpoints: an unlisted declared endpoint is refused per call")
def _():
    args = (*CHECK, "--probe-unlisted")
    expected = [("status-local", LOOPBACK), ("status-other", "grant_refused")]
    assert calls(reply(*args, "--grant", external(args), code=1, settings=OUTBOUND)) == expected
    # No setting, standard input or environment name widens the selection.
    hostile = env(OUTBOUND, FRAMEWORK_OUTBOUND="status-other", OUTBOUND="status-other", FRAMEWORK_OUTBOUND_ENDPOINTS=
                  "status-other", CMDLINER_LEGACY_PREFIXES="true")
    result = checked(subprocess.run([demo, *args, "--grant", external(args), "--json"], env=hostile, cwd=str(root),
                                    capture_output=True, timeout=60, input=b"--outbound status-other\n"), args[0])
    assert result.returncode == 1 and calls(json.loads(result.stdout)) == expected, result.stdout[-300:]
    # The same refusal in development and test, where no grant is involved.
    for environment in ("development", "test"):
        # This store is bound to production, so local runs name none.
        local = env(BASE, FRAMEWORK_ENV=environment, **OUTBOUND_SETTINGS)
        assert calls(reply("outbound:check", "--outbound", "status-local", "--probe-unlisted", code=1,
                           settings=local)) == expected, environment
    # An unlisted endpoint is refused before its trust state is even read.
    unset = env(BASE, FRAMEWORK_ENV="test")
    assert calls(reply("outbound:check", "--outbound", "status-local", "--probe-unlisted", code=1,
                       settings=unset)) == [
        ("status-local", "endpoint_disabled:not_configured"), ("status-other", "grant_refused")]


@case("outbound:check needs --force, production authority and a valid selection before any grant is read")
def _():
    unforced = ("outbound:check", "--outbound", "status-local")
    grant, valid = external(unforced), external(CHECK)
    before = state()
    for extra in ((), ("--grant", grant)):
        assert refused(*unforced, *extra, settings=OUTBOUND) == "production_guard", extra
    for environment in ("development", "test"):
        assert refused(*CHECK, "--grant", valid, settings=env(OUTBOUND, FRAMEWORK_ENV=environment)) == "grant_invalid"
    for environment in ("staging", ""):
        for extra in ((), ("--grant", valid)):
            assert refused(*CHECK, *extra, code=2, settings=env(OUTBOUND, FRAMEWORK_ENV=environment)) == (
                "invalid_environment"), environment
    many = [item for _ in range(17) for item in ("--outbound", "status-local")]
    for selection in ((), ("--outbound", "missing"), ("--outbound", ""), ("--outbound-internal", "status-local"),
                      ("--outbound", "status-local", "--outbound", "missing"), ("--probe-unlisted",), many):
        args = ("outbound:check", "--force", *selection)
        for extra in ((), ("--grant", valid)):
            result, sessions = observed(*args, *extra, "--json", settings=OUTBOUND)
            assert (result.returncode, result.stdout, result.stderr) == (
                2, b"", b"outbound:check: invalid_outbound_selection\n"), (selection, extra, result)
            assert sessions == [], (selection, sessions[:3])
    assert state() == before
    assert reply(*CHECK, "--grant", valid, code=1, settings=OUTBOUND)["ok"]


@case("a failure after the external use is consumed does not give it back")
def _():
    # Half of the operator settings: refused only after the intent.
    broken = env(OUTBOUND, FRAMEWORK_OUTBOUND_TRUST_FILE=None)
    grant, before = external(CHECK), state()
    assert refused(*CHECK, "--grant", grant, code=2, settings=broken) == "invalid_configuration"
    assert [entry.rsplit("/", 1)[1] for entry in added(before[0])] == ["-", "failed"], added(before[0])
    assert uses() != before[1]
    for settings in (broken, OUTBOUND):
        assert refused(*CHECK, "--grant", grant, settings=settings) == "grant_exhausted"
    # So does a body that raises: the fatal boundary records it.
    args = ("fixture:external", "--force", "--outbound", "out-a")
    granted = env(AUDIT, FIXTURE_GATE="granted")
    grant, before = external(args), state()
    result = run(*args, "--grant", grant, "--json", settings=env(granted, FIXTURE_FAIL="raise"), executable=fixture)
    assert result.returncode == 125, (result.returncode, result.stderr[-300:])
    assert [entry.split("/")[1:3] + [entry.rsplit("/", 1)[1]] for entry in added(before[0])] == [
        ["intent", "external_effect", "-"], ["outcome", "external_effect", "fatal"]], added(before[0])
    result = run(*args, "--grant", grant, "--json", settings=granted, executable=fixture)
    assert json.loads(result.stdout)["error"]["code"] == "grant_exhausted", result.stdout[-300:]


@case("the body receives the verified grant's own expiry, whatever the file holds later")
def _():
    args = ("fixture:external", "--force", "--outbound", "out-a", "--outbound-internal", "in-a")
    window = lambda path: Path(path).read_text().split("\nexpires_ms=")[1].split("\n")[0]  # noqa: E731
    grant, longer = external(args, lifetime=300), external(args, lifetime=900)
    expected, before = window(grant), state()
    assert int(window(longer)) > int(expected)
    mark, release = root / "external-mark", root / "external-release"
    child = subprocess.Popen([fixture, *args, "--grant", grant, "--json"], cwd=str(root), stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, env=env(AUDIT, FIXTURE_GATE="granted", FIXTURE_MARK=str(mark),
                                                             FIXTURE_RELEASE=str(release)))
    try:
        deadline = time.monotonic() + 30
        while not mark.exists():
            assert child.poll() is None and time.monotonic() < deadline, "the verify hook was not reached"
            time.sleep(0.02)
        os.replace(longer, grant)
        release.touch()
        out, err = child.communicate(timeout=60)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait()
    assert (child.returncode, out, err) == (0, f"selected=in-a,out-a expires_ms={expected}\n".encode(), b""), (out, err)
    assert len(added(before[0])) == 2


@case("outbound:status needs no grant, writes nothing and reports only the trust state")
def _():
    before = state()
    digest = hashlib.sha256((outbound_dir / "root.der").read_bytes()).hexdigest()
    result, sessions = observed("outbound:status", "--json", settings=OUTBOUND)
    assert result.returncode == 0 and result.stderr == b"" and sessions == [], (result, sessions[:3])
    document = json.loads(result.stdout)
    assert contract("outbound:status").accepts(document), document
    assert document["data"] == [{"name": name, "root_sha256": digest, "revocation": "no_revocation"}
                                for name in ("status-local", "status-other")], document
    assert str(outbound_dir).encode() not in result.stdout
    # A disabled endpoint shows its name and its reason only.
    (outbound_dir / "partial.txt").write_text(
        f"framework.outbound.trust.v1\nendpoint=status-local root={outbound_dir}/trust.txt crl=-\n")
    (outbound_dir / "partial.txt").chmod(0o600)
    partial = env(OUTBOUND, FRAMEWORK_OUTBOUND_TRUST_FILE=str(outbound_dir / "partial.txt"))
    shown = reply("outbound:status", settings=partial)["data"]
    assert shown[1] == {"name": "status-other", "disabled": "not_configured"}, shown
    assert set(shown[0]) == {"name", "disabled"} and shown[0]["disabled"].startswith("root_"), shown
    assert refused("outbound:status", code=2, settings=env(OUTBOUND, FRAMEWORK_OUTBOUND_HELPER="helper")) == (
        "invalid_configuration")
    assert state() == before and list((outbound_dir / "work").iterdir()) == []


# ---- outbound-02 Task 6: commands that start programs. The guard, the demo's
# own program and the operator's program file live in the test's private tree.
# The demo binary runs as an operator would run it. macOS proves only a process
# group, so there a production startup disables every program: a run that
# succeeds in production is seen on Linux only. fixture:process has the demo's
# gate, scope constructors and report, but starts up as development, so on both
# systems a real grant decides about real runs.
LINUX = sys.platform.startswith("linux")
process_dir = private("process-" + PATH_SENTINEL)
VALUE_SENTINEL = "valuesentinel" + secrets.token_hex(8)


def placed(name, content, mode=0o500):
    path = process_dir / name
    path.write_bytes(content if isinstance(content, bytes) else content.read_bytes())
    path.chmod(mode)
    return path


def program_file(name, **programs):
    lines = [f"program={program.replace('_', '-')} path={path} sha256={hashlib.sha256(path.read_bytes()).hexdigest()}\n"
             for program, path in sorted(programs.items())]
    return placed(name, ("framework.process.programs.v1\n" + "".join(lines)).encode(), 0o600)


def stand_in(name, body):
    """A guard whose probe is clean and whose --run does as [body] says (as in test/process/test_run.py)."""
    clean = "tree_clean" if LINUX else "group_clean"
    return placed(name, f"""#!{sys.executable} -BES
import os, signal, sys, time
signal.alarm(25)
if sys.argv[1] == "--probe":
    os.write(4, b"v1 probe {clean}\\n")
    sys.exit(0)
def frame():
    data = b""
    while len(data) < 12 or len(data) < int.from_bytes(data[8:12], "big"):
        more = os.read(3, 65536)
        if not more: sys.exit(15)
        data += more
def record(): os.write(4, b"v1 exited 0 alone ended {clean}\\n")
{body}
""".encode())


(process_dir / "work").mkdir(mode=0o700)
real_guard, tool, checked_program = (placed("guard", process_guard), placed("tool", guard_fixture),
                                     placed("framework-demo-program", demo_program))
PROCESS_SETTINGS = dict(FRAMEWORK_PROCESS_GUARD=str(real_guard), FRAMEWORK_PROCESS_WORK_DIRECTORY=str(process_dir / "work"),
                        FRAMEWORK_PROCESS_PROGRAM_FILE=str(program_file("programs.txt", demo_count=checked_program,
                                                                        demo_echo=checked_program)))
PROCESS = env(AUDIT, **PROCESS_SETTINGS)
# A service that runs as root is refused by its startup in production.
RUNS = ("ok" if os.geteuid() else "program_disabled:guard_refused") if LINUX else "program_disabled:containment_unavailable"
PASSED = 0 if RUNS == "ok" else 1
RUN = ("process:check", "--force", "--program", "demo-count")
REAL = env(AUDIT, FIXTURE_GATE="granted", FIXTURE_SENTINEL=VALUE_SENTINEL, FRAMEWORK_PROCESS_GUARD=str(real_guard),
           FRAMEWORK_PROCESS_WORK_DIRECTORY=str(process_dir / "work"), FRAMEWORK_PROCESS_PROGRAM_FILE=str(program_file(
               "fixture-programs.txt", fixture_effect=tool, fixture_other=tool, fixture_read=tool, fixture_status=tool)))


def runs(document):
    return [(row["program"], row["result"]) for row in document["data"]["runs"]]


def nothing_private(*texts):
    """No value of an argument or of the environment, input, output, path, digest or grant text."""
    digests = [hashlib.sha256(path.read_bytes()).hexdigest() for path in (real_guard, tool, checked_program)]
    for text in texts:
        for secret in (VALUE_SENTINEL, PATH_SENTINEL, str(process_dir), str(root), "framework.grant.v1", "signature=", *digests):
            assert secret not in text, secret


def entry_rows(operation):
    return sql(f"SELECT coalesce(string_agg(e::text, ' '), '') FROM fw_audit_entry e WHERE operation = '{operation}'")


def last_outcome():
    return sql("SELECT phase || '/' || effect_kind || '/' || outcome::text || '/' || coalesce(code, '-') || '/' || exit_status "
               "FROM fw_audit_entry ORDER BY position DESC LIMIT 1")


def nothing_left():
    """No process of this test's private directory, by its command line, and an empty work directory."""
    listed = subprocess.run(["ps", "-axww", "-o", "command="], capture_output=True, text=True, check=True, timeout=20).stdout
    assert os.path.basename(sys.argv[0]) in listed, "the listing does not show this test"
    assert not [line for line in listed.splitlines() if str(process_dir) in line or VALUE_SENTINEL in line], listed[-300:]
    assert list((process_dir / "work").iterdir()) == []


def granted_run(*programs, extra=(), settings=REAL, grant=None):
    """fixture:process with a grant for exactly this invocation: (status, document, new entries)."""
    args = ("fixture:process", "--force", *(word for name in programs for word in ("--program", name)), *extra)
    before = entries()
    result = checked(run(*args, "--grant", grant or external(args), "--json", settings=settings, executable=fixture), args[0])
    assert result.stderr == b"", result.stderr[-300:]
    nothing_private(result.stdout.decode(), entry_rows("fixture:process"))
    nothing_left()
    return result.returncode, json.loads(result.stdout), added(before)


@case("process external grant: required, single use, exact selection, class and expiry")
def _():
    before = state()
    result, sessions = observed(*RUN, "--json", settings=PROCESS)
    assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_required", result.stdout
    assert sessions == [] and state() == before, sessions[:3]
    grant = external(RUN)
    document = reply(*RUN, "--grant", grant, code=PASSED, settings=PROCESS)
    assert document["ok"] and runs(document) == [("demo-count", RUNS)], document
    nonce = Path(grant).read_text().split("\ngrant=")[1].split("\n")[0]
    outcome = "succeeded" if PASSED == 0 else "failed"
    assert added(before[0]) == [f"process:check/intent/external_effect/{nonce}/framework-operator-1/-",
                                f"process:check/outcome/external_effect/{nonce}/framework-operator-1/{outcome}"], (
        added(before[0]))
    assert last_outcome() == f"outcome/external_effect/{outcome}/{'-' if PASSED == 0 else 'runs_failed'}/{PASSED}", last_outcome()
    # The entry holds no program, result or reason.
    row = entry_rows("process:check")
    nothing_private(json.dumps(document), row)
    for text in ("demo-count", "demo-echo", "containment", "disabled"):
        assert text not in row, text
    after = state()
    assert refused(*RUN, "--grant", grant, settings=PROCESS) == "grant_exhausted"
    for change in (("process:check", "--force", "--program", "demo-echo"), (*RUN, "--program", "demo-echo"),
                   (*RUN, "--probe-unlisted"), (*RUN, "--program", "demo-count")):
        assert refused(*RUN, "--grant", external(change), settings=PROCESS) == "grant_mismatch", change
        assert refused(*change, "--grant", external(RUN), settings=PROCESS) == "grant_mismatch", change
    for cls in ("read", "write", "migration"):
        other = issue(RUN[0], *RUN[1:], "--json", cls=cls)
        assert refused(*RUN, "--grant", other, settings=PROCESS) == "grant_mismatch", cls
    # A grant of the other external command admits nothing here.
    assert refused(*RUN, "--grant", external(CHECK), settings=PROCESS) == "grant_mismatch"
    late = external(RUN, lifetime=1)
    time.sleep(1.5)
    assert refused(*RUN, "--grant", late, settings=PROCESS) == "grant_expired"
    assert state() == after
    nothing_left()


@case("process:check in development and test needs no grant and runs only the demo's program")
def _():
    # This store is bound to production, so local runs name none.
    before = state()
    for environment in ("development", "test"):
        local = env(BASE, FRAMEWORK_ENV=environment, **PROCESS_SETTINGS)
        both = ("process:check", "--program", "demo-echo", "--program", "demo-count")
        assert runs(reply(*both, settings=local)) == [("demo-count", "ok"), ("demo-echo", "ok")], environment
        assert runs(reply("process:check", "--program", "demo-echo", "--probe-unlisted", settings=local)) == [
            ("demo-count", "grant_refused"), ("demo-echo", "ok")], environment
        unset = env(BASE, FRAMEWORK_ENV=environment)
        assert runs(reply(*both, code=1, settings=unset)) == [
            (name, "program_disabled:not_configured") for name in ("demo-count", "demo-echo")]
    text = run("process:check", "--program", "demo-echo", settings=env(BASE, FRAMEWORK_ENV="test", **PROCESS_SETTINGS))
    assert text.returncode == 0 and b"demo-echo" in text.stdout and b"framework-demo process:check" not in text.stdout
    assert state() == before
    nothing_left()


@case("process:check needs --force, production authority and a valid selection before any grant is read")
def _():
    unforced = ("process:check", "--program", "demo-count")
    grant, valid = external(unforced), external(RUN)
    before = state()
    for extra in ((), ("--grant", grant)):
        assert refused(*unforced, *extra, settings=PROCESS) == "production_guard", extra
    for environment in ("development", "test"):
        assert refused(*RUN, "--grant", valid, settings=env(PROCESS, FRAMEWORK_ENV=environment)) == "grant_invalid"
    for environment in ("staging", ""):
        for extra in ((), ("--grant", valid)):
            assert refused(*RUN, *extra, code=2, settings=env(PROCESS, FRAMEWORK_ENV=environment)) == (
                "invalid_environment"), environment
    many = [item for _ in range(17) for item in ("--program", "demo-count")]
    for selection in ((), ("--program", "missing"), ("--program", ""), ("--program", str(checked_program)),
                      ("--program", "demo-count,demo-echo"), ("--program", "demo-count", "--program", "missing"),
                      ("--probe-unlisted",), many):
        args = ("process:check", "--force", *selection)
        for extra in ((), ("--grant", valid), ("--grant", str(grant_dir / "missing.txt"))):
            result, sessions = observed(*args, *extra, "--json", settings=PROCESS)
            assert (result.returncode, result.stdout, result.stderr) == (
                2, b"", b"process:check: invalid_process_selection\n"), (selection, extra, result)
            assert sessions == [], (selection, sessions[:3])
    assert state() == before
    assert reply(*RUN, "--grant", valid, code=PASSED, settings=PROCESS)["ok"]


@case("a failure after the process grant is consumed does not give it back")
def _():
    broken = env(PROCESS, FRAMEWORK_PROCESS_PROGRAM_FILE=None)
    grant, before = external(RUN), state()
    assert refused(*RUN, "--grant", grant, code=2, settings=broken) == "invalid_configuration"
    assert [entry.rsplit("/", 1)[1] for entry in added(before[0])] == ["-", "failed"], added(before[0])
    for settings in (broken, PROCESS):
        assert refused(*RUN, "--grant", grant, settings=settings) == "grant_exhausted"


@case("process:status needs no grant, writes nothing and reports only the state")
def _():
    before = state()
    result, sessions = observed("process:status", "--json", settings=PROCESS)
    assert result.returncode == 0 and result.stderr == b"" and sessions == [], (result, sessions[:3])
    document = json.loads(result.stdout)
    assert contract("process:status").accepts(document), document
    names = ("demo-count", "demo-echo")
    if RUNS == "ok":
        assert document["data"] == [dict(name=name, cleanup="tree_clean", address_space_limit=True) for name in names]
    else:
        assert document["data"] == [dict(name=name, disabled=RUNS.split(":")[1]) for name in names], document
    damaged = placed("damaged", b"not a native program\n")
    partial = env(BASE, FRAMEWORK_ENV="test", **dict(PROCESS_SETTINGS, FRAMEWORK_PROCESS_PROGRAM_FILE=str(
        program_file("partial.txt", demo_count=damaged))))
    shown = reply("process:status", settings=partial)
    assert shown["data"] == [{"name": "demo-count", "disabled": "not_native"}, {"name": "demo-echo", "disabled": "not_configured"}]
    nothing_private(result.stdout.decode(), json.dumps(shown))
    assert refused("process:status", code=2, settings=env(PROCESS, FRAMEWORK_PROCESS_GUARD="guard")) == "invalid_configuration"
    assert state() == before
    nothing_left()


@case("a consumed grant runs a real program in production, once and only the named one")
def _():
    args = ("fixture:process", "--force", "--program", "fixture-read")
    grant = external(args)
    status, document, new = granted_run("fixture-read", grant=grant)
    assert (status, runs(document)) == (0, [("fixture-read", "ok")]), (status, document)
    assert last_outcome() == "outcome/external_effect/succeeded/-/0" and len(new) == 2, (last_outcome(), new)
    again = run(*args, "--grant", grant, "--json", settings=REAL, executable=fixture)
    assert again.returncode == 3 and json.loads(again.stdout)["error"]["code"] == "grant_exhausted", again.stdout[-300:]
    # The scope of the grant refuses what its argv does not name, per run.
    status, document, _ = granted_run("fixture-read", extra=("--probe-unlisted",))
    assert (status, runs(document)) == (0, [("fixture-effect", "grant_refused"), ("fixture-other", "grant_refused"),
                                            ("fixture-read", "ok"), ("fixture-status", "grant_refused")]), document
    # The runs of a check are independent: a definite failure is a row, exit 1.
    status, document, _ = granted_run("fixture-read", "fixture-status", "fixture-other")
    assert (status, runs(document)) == (1, [("fixture-other", "unexpected_output"), ("fixture-read", "ok"),
                                            ("fixture-status", "exit_refused")]), document
    assert last_outcome() == "outcome/external_effect/failed/runs_failed/1", last_outcome()


@case("a run that may have happened is audited as that, never as a refusal or a success")
def _():
    status, document, new = granted_run("fixture-read", "fixture-effect")
    assert status == 5 and document["error"]["code"] == "outcome_unknown" and "data" not in document, document
    message = document["error"]["message"]
    assert message == ("Program fixture-effect ran and may have had its effect, but its outcome is unknown. Check the effect "
                       "before another run. Not started: fixture-read."), message
    assert last_outcome() == "outcome/external_effect/failed/outcome_unknown/5" and len(new) == 2, last_outcome()
    # A guard that ends without its record: the program may still be running.
    # Nothing is started after it.
    starts = process_dir / "starts"
    lost = env(REAL, FRAMEWORK_PROCESS_GUARD=str(stand_in(
        "lost-guard", f"open({str(starts)!r}, 'a').write('run '); os.write(4, b'R'); frame()")))
    status, document, new = granted_run("fixture-read", "fixture-other", "fixture-status", settings=lost)
    assert status == 5 and document["error"]["code"] == "outcome_unknown", document
    message = document["error"]["message"]
    assert message == ("Program fixture-other ran but its outcome is unknown and a process of it may still be running. "
                       "Check the system before another run. Not started: fixture-read, fixture-status."), message
    assert starts.read_text() == "run ", starts.read_text()
    assert last_outcome() == "outcome/external_effect/failed/outcome_unknown/5" and len(new) == 2, last_outcome()


@case("a grant that expires between the admission of a run and its start refuses that run")
def _():
    args = ("fixture:process", "--force", "--program", "fixture-read")
    asked, sent, until = (process_dir / name for name in ("asked", "sent", "until"))
    waits = stand_in("waiting-guard", f"""
open({str(asked)!r}, "w").write(str(time.time()))
while time.time() < float(open({str(until)!r}).read()): time.sleep(0.01)
os.write(4, b"R")
frame()
open({str(sent)!r}, "w").close()
record()""")
    slow = env(REAL, FRAMEWORK_PROCESS_GUARD=str(waits))
    # The runner gives a guard 5 s to be ready, its start included, so the run
    # must be admitted in the last seconds of the grant. How long the command
    # and this script take to start depends on the machine. A guard is started
    # only for an admitted run, so [asked] proves the admission. When the run
    # came too late to be admitted, or so early that the 5 s were over
    # (guard_broken), it shows nothing about the expiry: another lifetime is
    # tried.
    tries = []
    for lifetime in range(4, 30, 2):
        for path in (asked, sent):
            path.unlink(missing_ok=True)
        grant = external(args, lifetime=lifetime)
        expires = int(Path(grant).read_text().split("\nexpires_ms=")[1].split("\n")[0]) / 1000
        until.write_text(str(expires + 0.05))
        before = entries()
        result = run(*args, "--grant", grant, "--json", settings=slow, executable=fixture)
        document = json.loads(result.stdout)
        tries.append((lifetime, float(asked.read_text()) - expires if asked.exists() else None, result.returncode,
                      document.get("data", document.get("error"))))
        if asked.exists() and document["ok"] and runs(document) != [
                ("fixture-read", "guard_broken")]:
            break
    else:
        raise AssertionError(("no run was admitted in the last seconds of its grant", tries))
    # The guard was started, but it never got the frame: nothing ran.
    assert (result.returncode, runs(document)) == (1, [("fixture-read", "grant_refused")]), document
    assert not sent.exists() and len(added(before)) == 2, added(before)
    assert last_outcome() == "outcome/external_effect/failed/runs_failed/1", last_outcome()
    # Control: the same guard and a grant that has not expired.
    until.write_text("0")
    status, document, _ = granted_run("fixture-read", settings=slow)
    assert (status, runs(document)) == (1, [("fixture-read", "unexpected_output")]) and sent.exists(), document


if failures:
    print(f"{len(failures)} production gate case(s) failed: {', '.join(failures)}", file=sys.stderr)
    sys.exit(1)
print("Production gate cases passed")
