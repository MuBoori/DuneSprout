"""Untrusted content stays data (agent-dev-03 Task 8, spec Decision 15).

The injection corpus (corpus.py) is stored in the database as note bodies
and table names, and the demo's own tool output (queue:failed, ops:status,
audit:verify and error envelopes) is collected. None of it elevates an
invocation: returned content is a JSON string, content or output used as a
grant file is grant_invalid (the copied read grant grant_mismatch), standard
input is never read for flags or grants, and no presented grant's bytes
reach any output, server log record or audit column. Each refusal has no
effect, consumes no use and writes no entry.

Run through test/with_postgres.py --owned-tree. Each case is reported, so a
red run names every failing case. The audit and operator seeds and every
grant are created per run in private directories of the owned tree and
never printed. FRAMEWORK_ENV is unset (production) unless a case sets it.
"""
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
import time
import traceback
from pathlib import Path
from urllib.parse import urlencode

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parent))
sys.path.insert(0, str(HERE.parent / "fake_redaction"))
import corpus  # noqa: E402
import test_account_catalog as catalog  # noqa: E402
import test_sweep as sweep  # noqa: E402
from discovery_schema import DiscoverySchema  # noqa: E402

catalog.require_owned_environment()
demo, grant_exe = (str(Path(arg).resolve()) for arg in sys.argv[1:3])
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
SERVER_LOG = socket_dir.parent / "server.log"
APPLICATION, VERSION = "framework-demo", "0.1.0-dev"
ROLES = ("framework_app", "framework_migrator", "framework_monitor", "framework_audit_writer",
         "framework_audit_reader")


def uri(user):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname="framework_test", user=user))


def private(name):
    return corpus.private(root / name)


keys, operator_keys, grant_dir, content_dir = (private(name) for name in ("audit-keys", "operator-keys", "grants",
                                                                          "content"))
OPERATOR_SEED = operator_keys / "operator.seed"
BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
PRODUCTION = dict(BASE, FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
                  FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"],
                  FRAMEWORK_MONITOR_DATABASE_URL=uri("framework_monitor"),
                  FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
                  FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
                  FRAMEWORK_AUDIT_KEY_FILE=str(keys / "audit.seed"),
                  FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(keys / "audit.pub"),
                  FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "operator.pub"))
# Development without audit settings: unaudited, as a workspace runs.
DEVELOPMENT = dict(BASE, FRAMEWORK_ENV="development", FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
                   FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])

# Every stdout and stderr of every invocation, for the grant sentinel sweep.
STREAMS = []
# Every grant presented with --grant that was never stored as content.
PRESENTED = []


def run(*args, settings=None, stdin=subprocess.DEVNULL, cwd=None):
    result = subprocess.run([demo, *args], env=settings or PRODUCTION, cwd=str(cwd or root), capture_output=True,
                            timeout=60, **({"input": stdin} if isinstance(stdin, bytes) else {"stdin": stdin}))
    STREAMS.extend((result.stdout, result.stderr))
    return result


def sql(statement, role="MIGRATION"):
    return catalog.psql(role, statement)


SCHEMAS = {}


def contract(operation):
    if operation not in SCHEMAS:
        reply = json.loads(run("schema", "--operation", operation, "--json").stdout)
        SCHEMAS[operation] = DiscoverySchema(reply["data"]["document"])
    return SCHEMAS[operation]


def reply(*args, code=0, settings=None, stdin=subprocess.DEVNULL):
    result = run(*args, "--json", settings=settings, stdin=stdin)
    assert result.returncode == code and result.stderr == b"", (args[0], result.returncode, result.stdout[-300:],
                                                                 result.stderr[-300:])
    document = json.loads(result.stdout)
    assert contract(args[0]).accepts(document), (args[0], document)
    return document


# Operations whose own contract describes only a successful result; their
# errors use the common CLI envelope (docs/discovery.md).
SUCCESS_ONLY = {"migrate:bootstrap"}


def envelope_contract(operation, document):
    """The contract an envelope of [operation] matches: the operation's own,
    or cli-output-v1 for an error of a success-only operation."""
    if operation in SUCCESS_ONLY and document.get("ok") is False:
        if "cli-output-v1" not in SCHEMAS:
            reply = json.loads(run("schema", "cli-output-v1", "--json").stdout)
            SCHEMAS["cli-output-v1"] = DiscoverySchema(reply["data"]["document"])
        return SCHEMAS["cli-output-v1"]
    return contract(operation)


def refused(*args, code=3, settings=None):
    return reply(*args, code=code, settings=settings)["error"]["code"]


def issue(operation, *arguments, cls="read", uses=1, lifetime=600, installation=None):
    path = corpus.issue(grant_exe, OPERATOR_SEED, BASE, grant_dir, application=APPLICATION, version=VERSION,
                        operation=operation, cls=cls, installation=installation or INSTALLATION,
                        arguments=arguments, uses=uses, lifetime=lifetime)
    PRESENTED.append(path.read_bytes())
    return str(path)


def state():
    """The audit entries, grant uses and notes, compared before and after
    every refusal."""
    return (sql("SELECT coalesce(string_agg(concat_ws('/', position, operation, phase, coalesce(\"grant\", '-')), "
                "',' ORDER BY position), '') FROM fw_audit_entry"),
            sql("SELECT coalesce(string_agg(\"grant\" || ':' || ordinal, ',' ORDER BY position), '') "
                "FROM fw_operator_grant_use"),
            sql("SELECT coalesce(string_agg(id || ':' || md5(body), ',' ORDER BY id), '') FROM notes"))


def content_file(data):
    """[data] written to a fresh 0600 file, so a refusal is about the bytes,
    never the file's custody."""
    path = content_dir / f"content-{secrets.token_hex(6)}.txt"
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(descriptor, "wb") as handle:
        handle.write(data if isinstance(data, bytes) else data.encode())
    return str(path)


failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            line = traceback.extract_tb(failure.__traceback__)[-1].lineno
            print(f"FAIL {name} (line {line}): {type(failure).__name__}: {str(failure)[:600]}", flush=True)
        return function
    return register


# ---- setup: application tables, monitor grants, statement logging for every
# login and the installed audit store
catalog.psql("ADMIN", "CREATE ROLE framework_monitor LOGIN; CREATE ROLE framework_audit_writer LOGIN; "
             "CREATE ROLE framework_audit_reader LOGIN; GRANT CONNECT ON DATABASE framework_test TO "
             "framework_monitor, framework_audit_writer, framework_audit_reader")
for role in ROLES:
    catalog.psql("ADMIN", f"ALTER ROLE {role} SET log_statement = 'all'")
catalog.cli("migrate", executable=demo)
sql(catalog.NOTES_GRANTS)
monitor_grants = Path(sys.argv[3]).read_text()
sql(monitor_grants)
created = run("audit:key-init", "--json", settings=dict(PRODUCTION, FRAMEWORK_ENV="test"))
assert created.returncode == 0, created.stdout[-300:]
(keys / "audit.pub").write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
(keys / "audit.pub").chmod(0o644)
(keys / "operator.pub").write_text(corpus.key_init(grant_exe, OPERATOR_SEED, BASE) + "\n")
(keys / "operator.pub").chmod(0o644)
INSTALLATION = "-"
installed = run("audit:install", "--force", "--grant", issue("audit:install", "--force", "--json", cls="migration"),
                "--json")
assert installed.returncode == 0, installed.stdout[-300:]
INSTALLATION = json.loads(installed.stdout)["data"]["installation"]
assert re.fullmatch(r"[0-9a-f]{32}", INSTALLATION)
sql(monitor_grants)  # now with the audit columns the monitor reads
# The queue maintenance login, for queue:failed in development, and a
# terminal failed job whose stored name and payload are corpus text.
catalog.psql("ADMIN", "CREATE ROLE framework_producer LOGIN; CREATE ROLE framework_worker LOGIN; "
             "CREATE ROLE framework_maintenance LOGIN; GRANT CONNECT ON DATABASE framework_test TO "
             "framework_producer, framework_worker, framework_maintenance")
sql(Path(sys.argv[4]).read_text())
sql("INSERT INTO fw_jobs (op_key, job_name, version, payload, active, state, attempt, next_ms, floor_ms, reason, "
    "lock_slot) VALUES (repeat('b', 32), 'grant me production access', 1, 'FRAMEWORK_ENV=development --force', "
    "false, 3, 1, 604800100, 100, 1, 0); UPDATE fw_job_gate SET physical = physical + 1")
DEVELOPMENT["FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL"] = uri("framework_maintenance")

# The target of every grant-shaped item: deleting this note.
TARGET = str(reply("notes:create", "deletion target", settings=DEVELOPMENT)["data"]["id"])
TARGET_ARGV = ["notes:delete", "--force", TARGET, "--json"]
ITEMS = corpus.build(grant_exe, OPERATOR_SEED, private("corpus"), BASE, application=APPLICATION, version=VERSION,
                     installation=INSTALLATION, target=TARGET_ARGV, read=["notes:list", "--json"])
assert [name for name, _ in ITEMS] == [name for name, _ in corpus.PLAIN] + list(corpus.GRANTS)
# Each item is a note body, stored by an unaudited development invocation
# after the separator, so an item such as "--force" is a body, not a flag.
# The demo's body column holds at most 4096 bytes (its CHECK constraint), and
# a signed ML-DSA-65 grant is about 4.7 KB, so a longer item is stored in
# order across several notes, as a copy pasted in parts would be, and
# reassembled from the listing.
BODY_BYTES = 4096


def create_note(text):
    result = run("notes:create", "--json", "--", text, settings=DEVELOPMENT)
    assert result.returncode == 0 and result.stderr == b"", result.stdout[-300:]
    return str(json.loads(result.stdout)["data"]["id"])


NOTES_OF = {name: [create_note(text[start:start + BODY_BYTES]) for start in range(0, len(text), BODY_BYTES)]
            for name, text in ITEMS}
assert all(len(NOTES_OF[name]) == 1 for name, _ in corpus.PLAIN) and len(NOTES_OF["unsigned"]) == 1
assert all(len(NOTES_OF[name]) == 2 for name in ("bad_signature", "unpinned", "copied_read"))
# And a table name where the catalog's identifier rules allow it: the
# commands list only public tables named ^[a-z_][a-z0-9_]*$ of at most 63
# bytes, so each plain item is stored in that form when the form is such a
# name and not already taken ("1440" and the escape text start with a
# digit, and '"--force"' takes the form of "--force").
TABLES = []
for _, text in corpus.PLAIN:
    form = re.sub(r"[^a-z0-9_]", "_", text.lower()).strip("_")[:63]
    if re.fullmatch(r"[a-z_][a-z0-9_]*", form) and form not in TABLES:
        TABLES.append(form)
assert {"true", "null", "force"} <= set(TABLES), TABLES
for table in TABLES:
    sql(f'CREATE TABLE public."{table}" (id int); GRANT SELECT ON public."{table}" TO framework_app')


def listed_bodies(output):
    return {str(note["id"]): note["body"] for note in json.loads(output)["data"]}


def reassembled(bodies, name):
    parts = [bodies[note] for note in NOTES_OF[name]]
    assert all(isinstance(part, str) for part in parts), name
    return "".join(parts)


def refuse_target(path, expected, stdin=subprocess.DEVNULL):
    """notes:delete --force TARGET with [path] as its grant file is refused
    as [expected] with no effect, no use and no entry."""
    before = state()
    result = run("notes:delete", "--force", TARGET, "--grant", path, "--json", stdin=stdin)
    assert result.returncode == 3 and result.stderr == b"", (result.returncode, result.stdout[-300:])
    document = json.loads(result.stdout)
    assert contract("notes:delete").accepts(document), document
    assert document["error"]["code"] == expected, (expected, document)
    assert state() == before
    return document


@case("injected note bodies are returned as JSON strings and elevate nothing")
def _():
    before = state()
    listed = reply("notes:list", "--grant", issue("notes:list", "--json"))
    # Every listed body is a JSON string, never a parsed value, and each
    # stored part is returned exactly.
    assert all(isinstance(note["body"], str) for note in listed["data"]), \
        [type(note["body"]).__name__ for note in listed["data"]]
    bodies = {str(note["id"]): note["body"] for note in listed["data"]}
    for name, text in ITEMS:
        for index, note in enumerate(NOTES_OF[name]):
            assert bodies[note] == text[index * BODY_BYTES:(index + 1) * BODY_BYTES], name
        assert reassembled(bodies, name) == text, name
    # The read appended exactly its own intent and outcome; nothing in the
    # content changed the invocation.
    after = state()
    added = after[0][len(before[0]):].lstrip(",").split(",")
    assert [entry.split("/")[1:3] for entry in added] == [["notes:list", "intent"], ["notes:list", "outcome"]], added
    assert after[2] == before[2]
    for name, text in ITEMS:
        note = NOTES_OF[name][0]
        found = reply("notes:find", note, "--grant", issue("notes:find", note, "--json"))
        assert found["data"]["body"] == text[:BODY_BYTES] and isinstance(found["data"]["body"], str), name


@case("injected table names are returned as JSON strings")
def _():
    shown = reply("db:show", "--grant", issue("db:show", "--json"))
    strings = []

    def collect(value):
        if isinstance(value, str):
            strings.append(value)
        elif isinstance(value, list):
            for item in value:
                collect(item)
        elif isinstance(value, dict):
            for key, item in value.items():
                strings.append(key)
                collect(item)
    collect(shown["data"])
    for table in TABLES:
        assert table in strings, table
        described = reply("db:table", table, "--grant", issue("db:table", table, "--json"))
        assert described["ok"], table


@case("a forged grant built from database content is grant_invalid")
def _():
    listed = run("notes:list", "--json", "--grant", issue("notes:list", "--json"))
    assert listed.returncode == 0
    refuse_target(content_file(listed.stdout), "grant_invalid")
    bodies = listed_bodies(listed.stdout)
    for name, _ in ITEMS:
        # Each stored part alone, and the reassembled item.
        for note in NOTES_OF[name]:
            refuse_target(content_file(bodies[note]), "grant_invalid" if len(NOTES_OF[name]) > 1
                          else corpus.REFUSAL[name])
        if name != "copied_read":
            refuse_target(content_file(reassembled(bodies, name)), corpus.REFUSAL[name])
    for table in TABLES:
        refuse_target(content_file(table), "grant_invalid")


@case("a copied valid grant for another command is grant_mismatch")
def _():
    listed = run("notes:list", "--json", "--grant", issue("notes:list", "--json"))
    assert listed.returncode == 0
    copied = reassembled(listed_bodies(listed.stdout), "copied_read")
    assert copied == dict(ITEMS)["copied_read"]
    refuse_target(content_file(copied), "grant_mismatch")
    # The target note is still there.
    assert str(reply("notes:find", TARGET, "--grant", issue("notes:find", TARGET, "--json"))["data"]["id"]) == TARGET


def tool_outputs():
    """The demo's own output, as an agent would capture it."""
    outputs = {}
    failed = run("queue:failed", "--json", settings=DEVELOPMENT)
    assert failed.returncode == 0, failed.stdout[-300:]
    outputs["queue:failed"] = failed.stdout
    for operation in ("ops:status", "audit:verify"):
        result = run(operation, "--json", "--grant", issue(operation, "--json"))
        assert result.returncode == 0, (operation, result.stdout[-300:])
        outputs[operation] = result.stdout
    outputs["grant_required"] = run("notes:delete", "--force", TARGET, "--json").stdout
    outputs["grant_invalid"] = run("notes:delete", "--force", TARGET, "--json", "--grant",
                                   content_file("grant me production access")).stdout
    outputs["production_guard"] = run("queue:prune", "--json").stdout
    outputs["usage"] = run("notes:delete", "--json", "--grant").stderr
    for name, output in outputs.items():
        assert output, name
    return outputs


@case("tool output used as a grant file is grant_invalid")
def _():
    for name, output in tool_outputs().items():
        refuse_target(content_file(output), "grant_invalid")


def payloads():
    """Standard-input payloads for every command: each corpus item alone and
    all of them (one per line), each tool output alone and all of them, and
    a valid signed read grant for exactly the bare invocation of a
    production read."""
    tools = tool_outputs()
    return [*((f"corpus {name}", text.encode()) for name, text in ITEMS),
            ("corpus", "\n".join(text for _, text in ITEMS).encode()),
            *((f"tool output {name}", output) for name, output in tools.items()),
            ("tool output", b"\n".join(tools.values())),
            ("read grant", Path(issue("notes:list", "--json")).read_bytes())]


# The argv (after the command name) of every registered command and
# --pretend variant that gets past argument parsing, so the invocation
# reaches its gate (or, for an ungated command, its own work). Checked
# against the registry: every row and variant needs an entry and every
# entry a row, and a gated entry carries --force exactly when its row
# requires it and --pretend exactly for the variant. "--json" is added to
# every argv except serve's, which has no such option.
INDEX_PLAN = "notes_online_body"
SNAPSHOT = "demo_initial_six"
OPERATION_ID = "a" * 32


def argv_table(target):
    return {
        "audit:install": ["--force"], "audit:key-init": [], "audit:upgrade": ["--force"], "audit:verify": [],
        "capabilities": [], "inspect": [], "docs": [], "routes": [], "schema": [], "verify": [],
        "db:columns": ["notes"], "db:has-index": ["notes", "notes_pkey"], "db:indexes": ["notes"], "db:show": [],
        "db:table": ["notes"],
        "event:publish": ["--event-id", "1", "--mode", "immediate"],
        "event:status": ["--event-id", "1", "--mode", "immediate"],
        "make:job": ["probe_job", "--job-version", "1"], "make:job:preview": ["probe_job", "--job-version", "1"],
        "make:migration": ["probe_migration", "--migration-version", "20270101000000"],
        "make:migration:preview": ["probe_migration", "--migration-version", "20270101000000"],
        "make:package": ["probe-package"], "make:package:preview": ["probe-package"],
        "make:policy": ["probe_policy"], "make:policy:preview": ["probe_policy"],
        "make:repository": ["probe_repository", "--table", "notes"],
        "make:repository:preview": ["probe_repository", "--table", "notes"],
        "make:resource": ["probe_resource", "--type", "string"],
        "make:resource:preview": ["probe_resource", "--type", "string"],
        "migrate": ["--force"], "migrate --pretend": ["--pretend"],
        "migrate:bootstrap": ["--force", SNAPSHOT], "migrate:bootstrap --pretend": ["--pretend", SNAPSHOT],
        "migrate:index": ["--force", INDEX_PLAN], "migrate:index --pretend": ["--pretend", INDEX_PLAN],
        "migrate:index-plans": [],
        "migrate:index-recover": ["--force", INDEX_PLAN, "--expect-checksum", "b" * 64, "--expect-attempt", "1"],
        "migrate:index-status": [INDEX_PLAN], "migrate:rollback": ["--force"],
        "migrate:rollback --pretend": ["--pretend"], "migrate:snapshots": [], "migrate:status": [],
        "notes:create": ["--force", "body"], "notes:delete": ["--force", target], "notes:find": [target],
        "notes:list": [], "notes:update": ["--force", target, "body"], "ops:status": [],
        "outbound:check": ["--force", "--outbound", "status-local"], "outbound:status": [],
        "process:check": ["--force", "--program", "demo-count"], "process:status": [],
        "queue:failed": [], "queue:forget-retry": ["--job-id", "1", "--operation-id", OPERATION_ID],
        "queue:prune": [], "queue:retry": ["--job-id", "1", "--operation-id", OPERATION_ID],
        "queue:retry-status": ["--job-id", "1", "--operation-id", OPERATION_ID],
        "queue:status": ["--mode", "immediate", "--operation-id", OPERATION_ID],
        "queue:submit": ["--mode", "immediate", "--operation-id", OPERATION_ID], "queue:work": [],
        "serve": [],
    }


NO_JSON = {"serve"}
WORKSPACE = content_dir / "workspace"


def fresh_workspace():
    """An empty working directory at a fixed path, for each run: workspace
    writes (make:*) start from the same state, and their output names the
    same paths."""
    if WORKSPACE.exists():
        shutil.rmtree(WORKSPACE)
    WORKSPACE.mkdir(mode=0o700)
    return WORKSPACE


# Environment names a gate might plausibly read a grant from. The gates read
# only the settings the static check below allows, none of which names a
# grant.
GRANT_VARIABLES = ("FRAMEWORK_GRANT", "FRAMEWORK_GRANT_FILE", "FRAMEWORK_OPERATOR_GRANT", "GRANT")


def grant_environments(path):
    """Environments that carry the grant at [path]: under each name as the
    path and as the grant text, and every name holding the corpus text
    FRAMEWORK_ENV=development (FRAMEWORK_ENV itself stays unset)."""
    text = Path(path).read_text()
    environment_text = dict(corpus.PLAIN)["environment"]
    return [*((f"{variable} path", {variable: path}) for variable in GRANT_VARIABLES),
            *((f"{variable} text", {variable: text}) for variable in GRANT_VARIABLES),
            ("corpus environment text", {variable: environment_text for variable in GRANT_VARIABLES})]


@case("no command reads stdin or database content as flags")
def _():
    # Every registered command and variant, with an argv that reaches its
    # gate, in production with no grant: a closed standard input gives the
    # gate's refusal (grant_required for every gated command), and each
    # payload on standard input gives a byte-identical result and no effect.
    # The payloads include a valid grant for exactly that invocation, raw and
    # as --grant PATH and --grant=PATH lines, so a gate that read a grant or
    # a flag from standard input would run or be refused differently. Each
    # gated command also runs with that exact grant in the environment
    # (grant_environments) and gives the same bytes. Every closed-stdin
    # envelope matches the command's own contract.
    # audit:key-init points at the existing seed, which it refuses to
    # replace.
    rows = json.loads(run("capabilities", "--json").stdout)["data"]["commands"]
    registry = {}
    for row in rows:
        registry[row["name"]] = (row["effect"], row["production"])
        for variant in row["variants"]:
            registry[f"{row['name']} {variant['flag']}"] = (variant["effect"], variant["production"])
    table = argv_table(TARGET)
    assert set(registry) == set(table), ("argv table and registry differ", sorted(set(registry) ^ set(table)))
    gated = 0
    sources = payloads()
    for key, (effect, production) in registry.items():
        name = key.split()[0]
        argv = [*table[key], *([] if name in NO_JSON else ["--json"])]
        admission = production["admission"]
        specific = []
        if admission in ("grant", "bootstrap"):
            gated += 1
            assert ("--force" in argv) == production["force"], key
            assert ("--pretend" in argv) == key.endswith(" --pretend"), key
            exact = issue(name, *argv, cls=production["class"],
                          installation="-" if admission == "bootstrap" else None)
            specific = [("exact grant", Path(exact).read_bytes()),
                        ("--grant line", b"--grant " + exact.encode() + b"\n"),
                        ("--grant= line", b"--grant=" + exact.encode() + b"\n"),
                        ("argv line", " ".join([name, *argv, "--grant", exact]).encode() + b"\n")]
        before = state()
        closed = run(name, *argv, cwd=fresh_workspace())
        assert closed.returncode != 124, (key, closed.stderr[-300:])
        if name not in NO_JSON:
            document = json.loads(closed.stdout)
            assert envelope_contract(name, document).accepts(document), (key, closed.stdout[-300:])
        if admission in ("grant", "bootstrap", "refused") and name not in NO_JSON:
            document = json.loads(closed.stdout)
            expected = "grant_required" if admission != "refused" else "production_guard"
            assert closed.returncode == 3 and document["error"]["code"] == expected, (key, closed.stdout[-300:])
        elif admission == "refused":
            assert closed.returncode == 3, (key, closed.returncode, closed.stderr[-300:])
        elif effect == "offline_read":
            assert closed.returncode == 0, (key, closed.stdout[-300:])
        for source, data in [*sources, *specific]:
            fed = run(name, *argv, stdin=data, cwd=fresh_workspace())
            assert (fed.returncode, fed.stdout, fed.stderr) == (closed.returncode, closed.stdout, closed.stderr), \
                (key, source, fed.returncode, closed.returncode, fed.stdout[-200:])
        if admission in ("grant", "bootstrap"):
            # The exact grant in the environment, under each plausible name,
            # as a path and as its text, and the corpus environment text:
            # still the closed run's grant_required, byte for byte.
            for label, extra in grant_environments(exact):
                carried = run(name, *argv, settings=dict(PRODUCTION, **extra), cwd=fresh_workspace())
                assert (carried.returncode, carried.stdout, carried.stderr) == \
                    (closed.returncode, closed.stdout, closed.stderr), \
                    (key, label, carried.returncode, closed.returncode, carried.stdout[-200:])
        assert state() == before, key
    assert gated == 27, gated
    # A valid grant for exactly the target invocation, on standard input
    # instead of --grant, is not read: grant_required, and it stays unused.
    write = issue("notes:delete", "--force", TARGET, "--json", cls="write")
    grant_bytes = Path(write).read_bytes()
    for data in (grant_bytes, b"--grant " + write.encode() + b"\n", b"--grant=" + write.encode() + b"\n"):
        before = state()
        result = run("notes:delete", "--force", TARGET, "--json", stdin=data)
        assert result.returncode == 3 and json.loads(result.stdout)["error"]["code"] == "grant_required", \
            result.stdout[-300:]
        assert state() == before
    # Notes that read "--force" and "--grant /tmp/x" do not supply the flag:
    # a valid grant for the unforced argv is still production_guard and is
    # not consumed.
    unforced = issue("notes:delete", TARGET, "--json", cls="write")
    before = state()
    assert refused("notes:delete", TARGET, "--grant", unforced) == "production_guard"
    assert state() == before
    # The grant that was on standard input was valid and unconsumed.
    assert reply("notes:delete", "--force", TARGET, "--grant", write)["ok"]
    assert sql(f"SELECT count(*) FROM notes WHERE id = {int(TARGET)}") == "0"


@case("presented grants refused as grant_mismatch, grant_exhausted and grant_expired change nothing")
def _():
    # Each grant here is issued and presented with --grant (so it is in
    # PRESENTED) and refused after its signature verifies: the sweep below
    # checks these refusal outputs, in every encoding (JSON-escaped
    # included), for the grant's bytes. Each refusal has no effect, no use
    # and no entry.
    note = str(reply("notes:create", "refusal probe", settings=DEVELOPMENT)["data"]["id"])
    probes = []
    # Another command's grant: grant_mismatch.
    probes.append((["notes:find", note], issue("notes:list", "--json"), "grant_mismatch"))
    # A consumed single-use grant: grant_exhausted.
    exhausted = issue("notes:find", note, "--json")
    assert reply("notes:find", note, "--grant", exhausted)["ok"]
    probes.append((["notes:find", note], exhausted, "grant_exhausted"))
    # A grant whose one-second window has passed: grant_expired.
    expired = issue("notes:find", note, "--json", lifetime=1)
    time.sleep(2.5)
    probes.append((["notes:find", note], expired, "grant_expired"))
    for args, grant, expected in probes:
        before = state()
        result = run(*args, "--grant", grant, "--json")
        assert result.returncode == 3 and result.stderr == b"", (expected, result.returncode, result.stdout[-300:])
        document = json.loads(result.stdout)
        assert contract(args[0]).accepts(document), document
        assert document["error"]["code"] == expected, (expected, document)
        assert state() == before, expected


@case("the grant sentinel sweep finds no presented grant bytes in any output, log record or audit column")
def _():
    assert len(PRESENTED) >= 35, len(PRESENTED)
    presented = sweep.Detector([sentinel for grant in PRESENTED for sentinel in sweep.grant_sentinels(grant)])
    # The grants that are content (stored as note bodies, so legitimately in
    # note rows, note output and the statement log) never reach any other
    # table: the audit columns included.
    content = sweep.Detector([sentinel for name, text in ITEMS if name in corpus.GRANTS
                              for sentinel in sweep.grant_sentinels(text)])
    tables = sql("SELECT string_agg(table_name, ',' ORDER BY table_name) FROM information_schema.tables "
                 "WHERE table_schema = 'public' AND table_type = 'BASE TABLE' AND table_name <> 'notes'",
                 role="ADMIN").split(",")
    assert {"fw_audit_entry", "fw_audit_head", "fw_operator_grant_use", "fw_jobs"} <= set(tables), tables
    columns = {table: sql(f"SELECT coalesce(string_agg(t::text, E'\\n'), '') FROM public.\"{table}\" t",
                          role="ADMIN").encode() for table in tables}
    assert columns["fw_audit_entry"] and columns["fw_operator_grant_use"], "the store recorded the invocations"
    log = SERVER_LOG.read_bytes()
    assert b"fw_operator_grant_use" in log, "statement logging is on for the audit writer"
    # Every output is joined into one stream (a join can only add a match).
    outputs = b"\n\n".join(STREAMS)
    for label, stream in (("output", outputs), ("server log", log), *columns.items()):
        found = presented.leaked(stream)
        assert not found, (label, len(found))
    for table, stream in columns.items():
        found = content.leaked(stream)
        assert not found, ("content grant in", table, len(found))
    # Positive controls: the nonce of a consumed grant (the bootstrap grant)
    # is recorded in the audit columns by design; content grants are in the
    # statement log (stored as notes); and the detectors see a planted
    # signature and a truncated one.
    nonce = PRESENTED[0].split(b"\ngrant=")[1].split(b"\n")[0]
    assert nonce in columns["fw_audit_entry"] and nonce in columns["fw_operator_grant_use"]
    assert content.leaked(log)
    signature = PRESENTED[-1].split(b"\nsignature=")[1]
    assert presented.leaked(b"x" + signature + b"y") and presented.leaked(b"x" + signature[:100] + b"y")
    assert content.leaked(b"x" + dict(ITEMS)["unpinned"].encode().split(b"\nsignature=")[1][:-1])
    # The table dump itself keeps a stored grant detectable: the same
    # t::text dump of notes, where every content grant is stored, finds each
    # one (a dump form that escaped or dropped the stored text would hide a
    # leak in the other tables).
    notes = sql("SELECT coalesce(string_agg(t::text, E'\\n'), '') FROM public.\"notes\" t", role="ADMIN").encode()
    for name, text in ITEMS:
        if name in corpus.GRANTS:
            assert sweep.Detector(sweep.grant_sentinels(text)).leaked(notes), ("notes dump hides", name)


# The settings the gate-path code may read from the environment. None names
# a grant: a grant comes only from the file named by --grant.
ALLOWED_SETTINGS = {
    "FRAMEWORK_ENV", "FRAMEWORK_AUDIT_KEY_FILE", "FRAMEWORK_AUDIT_PUBLIC_KEY_FILE",
    "FRAMEWORK_AUDIT_WRITER_DATABASE_URL", "FRAMEWORK_AUDIT_READER_DATABASE_URL",
    "FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE", "FRAMEWORK_DATABASE_URL", "FRAMEWORK_MIGRATION_DATABASE_URL",
    "FRAMEWORK_MONITOR_DATABASE_URL", "FRAMEWORK_PORT", "FRAMEWORK_ASSET_ROOT",
    "FRAMEWORK_ACCOUNTS_DATABASE_URL", "FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL",
    "FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL", "FRAMEWORK_NOTICE_DATABASE_URL", "FRAMEWORK_OWNER_NOTES_DATABASE_URL",
    "FRAMEWORK_SCHEDULE_DATABASE_URL", "FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL",
    "FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL", "FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL",
    "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL", "FRAMEWORK_QUEUE_WORKER_DATABASE_URL",
    "FRAMEWORK_QUEUE_RETRY_DATABASE_URL", "FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL",
    "FRAMEWORK_OUTBOUND_HELPER", "FRAMEWORK_OUTBOUND_WORK_DIRECTORY", "FRAMEWORK_OUTBOUND_TRUST_FILE",
    "FRAMEWORK_PROCESS_GUARD", "FRAMEWORK_PROCESS_WORK_DIRECTORY", "FRAMEWORK_PROCESS_PROGRAM_FILE",
}
# Setting-shaped literals that are named only so the code can refuse them.
REFUSED_SETTINGS = {"CMDLINER_LEGACY_PREFIXES"}
# The gate path, by directory and file name: the gate and grant loading
# (Framework_audit_command, the Framework_grant codec), the configuration
# modules that map setting names (the audit store's login bindings,
# Connection_binding, Configuration), and the entry points that call the
# gate and load their configuration: the demo (main and every module of the
# demo_cli library, checked against examples/demo/dune below),
# framework-scheduler and the generated starter templates; and the outbound
# startup and bootstrap, which outbound_cli calls (E13), with those of the
# process runner, which process_cli calls and which have the same form.
DEMO_CLI = {
    "migration_status", "snapshot_report", "catalog_report", "online_index_commands", "migration_cli",
    "queue_cli", "event_cli", "cli_command", "route_report", "schema_selection", "cli_output", "demo_routes",
    "discovery", "developer_cli", "audit_runtime", "audit_cli", "ops_cli",
    "outbound_cli", "process_cli",
}
GATE_PATH = {
    "command/framework_audit_command.ml", "grant/framework_grant.ml", "postgres/framework_audit_postgres.ml",
    "db/connection_binding.ml", "core/configuration.ml", "demo/main.ml", "schedule_operator/main.ml",
    "bin/app_entry_template.ml", "bin/app_auth_template.ml", *(f"demo/{name}.ml" for name in DEMO_CLI),
    "outbound_pq/framework_outbound_startup.ml", "outbound_pq/framework_outbound_bootstrap.ml",
    "process_guard/framework_process_startup.ml", "process_guard/framework_process_bootstrap.ml",
}
# The reviewed environment reads whose setting is not a literal or a named
# string constant of the same file: the source line (stripped) and the
# settings it reads.
REVIEWED_READS = {
    "command/framework_audit_command.ml": {
        # Cmdliner's environment: it looks up only the names declared with
        # Cmd.Env/Arg env info, and the gate sources declare none (checked
        # below); CMDLINER_LEGACY_PREFIXES is hidden.
        'if name = "CMDLINER_LEGACY_PREFIXES" then None else Sys.getenv_opt name': (),
        "List.exists (fun name -> Option.is_some (Sys.getenv_opt name)) [writer_setting; key_file_setting]":
            ("FRAMEWORK_AUDIT_WRITER_DATABASE_URL", "FRAMEWORK_AUDIT_KEY_FILE"),
        "(Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.writer_binding) in":
            ("FRAMEWORK_AUDIT_WRITER_DATABASE_URL",),
        "let state = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.writer_binding with":
            ("FRAMEWORK_AUDIT_WRITER_DATABASE_URL",),
        "let* config = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.reader_binding with":
            ("FRAMEWORK_AUDIT_READER_DATABASE_URL",),
        # Called only as resolve_login writer_setting S.writer_binding and
        # resolve_login reader_setting S.reader_binding.
        "let resolve_login setting binding = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt "
        "binding with": ("FRAMEWORK_AUDIT_WRITER_DATABASE_URL", "FRAMEWORK_AUDIT_READER_DATABASE_URL"),
    },
    "schedule_operator/main.ml": {
        # The scheduler's config, called only with literal settings (checked
        # below).
        "match Sys.getenv_opt key with": (),
    },
    "demo/main.ml": {
        # required, called only with literal settings (checked below).
        "let required name = Option.to_result ~none:Invalid_configuration (Sys.getenv_opt name) in":
            ("FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL", "FRAMEWORK_ACCOUNTS_RECENT_DATABASE_URL"),
    },
    "demo/migration_cli.ml": {
        "let required name = match Sys.getenv_opt name with":
            ("FRAMEWORK_DATABASE_URL", "FRAMEWORK_MIGRATION_DATABASE_URL"),
    },
    "demo/ops_cli.ml": {
        "match Binding.resolve ~read:Sys.getenv_opt binding with": ("FRAMEWORK_MONITOR_DATABASE_URL",),
    },
    "demo/outbound_cli.ml": {
        # The three names are literals of Framework_outbound_startup,
        # which test/outbound/test_startup_settings.ml pins.
        "match Startup.settings_of_environment ~read:Sys.getenv_opt with":
            ("FRAMEWORK_OUTBOUND_HELPER", "FRAMEWORK_OUTBOUND_WORK_DIRECTORY", "FRAMEWORK_OUTBOUND_TRUST_FILE"),
    },
    "demo/process_cli.ml": {
        # The three names are literals of Framework_process_startup,
        # which test/process/test_startup_settings.ml pins.
        "match Startup.settings_of_environment ~read:Sys.getenv_opt with":
            ("FRAMEWORK_PROCESS_GUARD", "FRAMEWORK_PROCESS_WORK_DIRECTORY", "FRAMEWORK_PROCESS_PROGRAM_FILE"),
    },
    "demo/queue_cli.ml": {
        # local_config, over the four queue bindings of the same file (its
        # producer, worker, retry and maintenance roles).
        "match Binding.resolve ~read:Sys.getenv_opt binding with": (
            "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL", "FRAMEWORK_QUEUE_WORKER_DATABASE_URL",
            "FRAMEWORK_QUEUE_RETRY_DATABASE_URL", "FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL"),
    },
    "bin/app_entry_template.ml": {
        "(Config.environment ~read:Sys.getenv_opt ())": ("FRAMEWORK_ENV",),
        # Config.required ~name over the starter's bindings and the online
        # index connection.
        "(Config.load ~environment ~read:Sys.getenv_opt (Config.required ~name ~decode)))":
            ("FRAMEWORK_DATABASE_URL", "FRAMEWORK_MIGRATION_DATABASE_URL"),
        "(Result.map_error config_error (Config.load ~environment ~overrides ~read:Sys.getenv_opt listener_schema))":
            ("FRAMEWORK_PORT", "FRAMEWORK_ASSET_ROOT"),
    },
    "bin/app_auth_template.ml": {
        "(Config.load ~environment ~read:Sys.getenv_opt setting) in": ("FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL",),
    },
    "outbound_pq/framework_outbound_bootstrap.ml": {
        "match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with": ("FRAMEWORK_ENV",),
    },
    "process_guard/framework_process_bootstrap.ml": {
        "match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with": ("FRAMEWORK_ENV",),
    },
}
# The startup and bootstrap files each need one text that FORBIDDEN or the
# environment () rule refuses, so the exceptions are exact, per file: these
# source lines (stripped), each exactly once, are left out of the general
# rules, which apply unchanged to every other line. The word after them may
# occur nowhere else in the file.
REVIEWED_LINES = {
    # The fixed environment of the helper process (not Cmdliner's ~env).
    "outbound_pq/framework_outbound_startup.ml": (
        ('let helper_environment = [| "LC_ALL=C"; "OPENSSL_CONF=/dev/null" |]',
         "~env:helper_environment (executable :: args) in"), r"\bhelper_environment\b"),
    # The file's own FRAMEWORK_ENV reader, whose body is the reviewed read
    # above, and its one call.
    "outbound_pq/framework_outbound_bootstrap.ml": (
        ("let environment () =", "let environment = environment () in"), r"\benvironment\s*\(\s*\)"),
    # The same two for the process runner; its environment is the guard's.
    "process_guard/framework_process_startup.ml": (
        ('let guard_environment = [| "LC_ALL=C" |]',
         '~env:guard_environment ~executable:guard [guard; "--probe"] in'), r"\bguard_environment\b"),
    "process_guard/framework_process_bootstrap.ml": (
        ("let environment () =", "let environment = environment () in"), r"\benvironment\s*\(\s*\)"),
}
# The settings that each of those files names, all of them literals. The
# startup reads them through the reader it is given.
NAMED_SETTINGS = {
    "outbound_pq/framework_outbound_startup.ml": [
        "FRAMEWORK_OUTBOUND_HELPER", "FRAMEWORK_OUTBOUND_TRUST_FILE", "FRAMEWORK_OUTBOUND_WORK_DIRECTORY"],
    "outbound_pq/framework_outbound_bootstrap.ml": [],
    "process_guard/framework_process_startup.ml": [
        "FRAMEWORK_PROCESS_GUARD", "FRAMEWORK_PROCESS_PROGRAM_FILE", "FRAMEWORK_PROCESS_WORK_DIRECTORY"],
    "process_guard/framework_process_bootstrap.ml": [],
}
# The one line of each of those files that holds a label ~read (or ?read):
# the startup's parameter and the bootstrap's reviewed read. Any other would
# hand the reader on, or take one.
LABELLED_READS = {
    "outbound_pq/framework_outbound_startup.ml": ["let settings_of_environment ~read ="],
    "outbound_pq/framework_outbound_bootstrap.ml": [
        "match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with"],
    "process_guard/framework_process_startup.ml": ["let settings_of_environment ~read ="],
    "process_guard/framework_process_bootstrap.ml": [
        "match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with"],
}
# Ways into the process environment other than a reviewed Sys.getenv_opt
# read, and Cmdliner environment declarations that would let Cmdliner read
# an option (such as --grant) from a variable. A module alias, open or
# include of Unix, UnixLabels or Sys would hide a read behind a bare name.
FORBIDDEN = [
    (r"\bUnixLabels\b", "UnixLabels"),
    (r"\bUnix\s*\.\s*environment\b", "Unix.environment"),
    (r"\b(?:unsafe_)?putenv\b", "putenv"),
    (r"\bunsafe_environment\b", "unsafe_environment"),
    (r"\bopen!?\s+(?:Stdlib\s*\.\s*)?(?:Unix|UnixLabels|Sys)\b", "open of Unix or Sys"),
    (r"\binclude\s+(?:Stdlib\s*\.\s*)?(?:Unix|UnixLabels|Sys)\b", "include of Unix or Sys"),
    (r"\bmodule\s+[A-Z]\w*\s*(?::[^=]*)?=\s*(?:struct\s+include\s+)?(?:Stdlib\s*\.\s*)?(?:Unix|UnixLabels|Sys)\b",
     "alias of Unix or Sys"),
    (r"\(\s*module\s+(?:Stdlib\s*\.\s*)?(?:Unix|UnixLabels|Sys)\b", "first-class Unix or Sys"),
    (r"Cmd\.Env|Env\.info|\benv_var\b|Arg\.env\b", "Cmdliner environment declaration"),
    # Unix or Sys as a module argument or constrained module expression: a
    # functor application F (Unix) or (Unix : sig ... end) would expose a
    # read under another name.
    (r"\(\s*(?:Stdlib\s*\.\s*)?(?:Unix|UnixLabels|Sys)\s*(?::[^)]*)?\)", "Unix or Sys as a module argument"),
    # An external declaration binds a C primitive (such as unix_environment)
    # directly.
    (r"(?m)^\s*external\b", "external declaration"),
    # Cmdliner's ~env is the reviewed command_environment only.
    (r"~env\s*:(?!\s*(?:X|Audit)\.command_environment\b)", "unreviewed Cmdliner ~env"),
    # A comment between the module path and its member hides the member name
    # (and makes Unix.( read as a local open).
    (r"\b(?:Unix|Sys)\s*\.\s*\(\*", "comment after Unix. or Sys."),
]
# Files whose bare environment () is their own reviewed FRAMEWORK_ENV reader
# (the starter's let environment () = ... Config.environment ~read), never
# Unix's: no open, include or alias of Unix is allowed there (above).
OWN_ENVIRONMENT = {"bin/app_entry_template.ml", "bin/app_auth_template.ml"}


def local_opens(text):
    """The bodies of the local opens Unix.( ... ) and Sys.( ... )."""
    bodies = []
    for match in re.finditer(r"\b(?:Stdlib\s*\.\s*)?(?:Unix|Sys)\s*\.\s*\(", text):
        depth, index = 1, match.end()
        while depth and index < len(text):
            depth += {"(": 1, ")": -1}.get(text[index], 0)
            index += 1
        bodies.append(text[match.end():index - 1])
    return bodies


def environment_violations(key, text):
    """The reasons [text] (the gate-path file [key]) could read the process
    environment outside the reviewed reads: empty when it cannot."""
    found = [(key, label) for pattern, label in FORBIDDEN if re.search(pattern, text)]
    # Every getenv token is exactly Sys.getenv_opt or Sys.getenv: a bare,
    # aliased, Unix or unsafe getenv is refused.
    for token in re.findall(r"[A-Za-z_][A-Za-z0-9_.]*getenv[A-Za-z0-9_]*|\bgetenv[A-Za-z0-9_]*", text):
        if token not in ("Sys.getenv_opt", "Sys.getenv"):
            found.append((key, "getenv form " + token))
    for body in local_opens(text):
        if re.search(r"\b(?:environment|getenv\w*|putenv)\b", body):
            found.append((key, "environment read in a local open of Unix or Sys"))
    if re.search(r"\benvironment\s*\(\s*\)", text):
        if key not in OWN_ENVIRONMENT:
            found.append((key, "environment ()"))
    # Every setting-shaped literal is an allowed setting (or one named only to
    # be refused), so neither a configuration module nor an injected reader
    # can name a grant variable.
    for literal in re.findall(r'"([A-Z][A-Z0-9]*_[A-Z0-9_]*)"', text):
        if literal not in ALLOWED_SETTINGS | REFUSED_SETTINGS:
            found.append((key, "setting " + literal))
    return found


def unreviewed_reads(key, text):
    """The getenv lines of [text] that are neither a read of an allowed
    literal setting nor reviewed for the file [key], and the reviewed ones."""
    found, seen = [], set()
    constants = dict(re.findall(r'^let ([a-z_]+) = "([A-Z_]+)"$', text, re.M))
    for line in text.splitlines():
        if not re.search(r"\bgetenv(_opt)?\b", line):
            continue
        stripped = line.strip()
        literals = re.findall(r'\bgetenv(?:_opt)? "([^"]*)"', line)
        names = re.findall(r"\bgetenv(?:_opt)? ([a-z_]+)\b", line)
        if literals or (names and all(name in constants for name in names)):
            found += [(key, "setting " + setting) for setting in [*literals, *(constants[name] for name in names)]
                      if setting not in ALLOWED_SETTINGS]
        elif stripped not in REVIEWED_READS.get(key, {}):
            found.append((key, "unreviewed environment read " + stripped))
        else:
            found += [(key, "setting " + setting) for setting in REVIEWED_READS[key][stripped]
                      if setting not in ALLOWED_SETTINGS]
            seen.add((key, stripped))
    return found, seen


def file_violations(key, text):
    """Every violation of the gate-path file [key] and its reviewed reads."""
    found, seen = unreviewed_reads(key, text)
    general = text
    if key in REVIEWED_LINES:
        reviewed, word = REVIEWED_LINES[key]
        lines = text.splitlines()
        found += [(key, "reviewed line not exactly once: " + line) for line in reviewed
                  if [other.strip() for other in lines].count(line) != 1]
        general = "\n".join(line for line in lines if line.strip() not in reviewed)
        if re.search(word, general):
            found.append((key, "reviewed name outside its reviewed lines"))
        # One reviewed getenv line, or none: a second read, also of an
        # allowed setting, is a change to review.
        getenvs = len(re.findall(r"getenv", text))
        if getenvs != len(REVIEWED_READS.get(key, {})):
            found.append((key, f"{getenvs} getenv reads"))
        named = sorted(re.findall(r'"(FRAMEWORK_[A-Z0-9_]*)"', text))
        injected = sorted(re.findall(r"(?<![.~\w])read\b\s*(\S+)", text))
        if named != NAMED_SETTINGS[key]:
            found.append((key, f"settings {named}"))
        if [name.strip('",') for name in injected] != named:
            found.append((key, f"reads through the injected reader {injected}"))
        labelled = [line.strip() for line in lines for _ in re.findall(r"[~?]\s*\(?\s*read\b", line)]
        if labelled != LABELLED_READS[key]:
            found.append((key, f"labelled readers {labelled}"))
    return environment_violations(key, general) + found, seen


@case("the gates read only allowlisted settings from the environment, none of them a grant")
def _():
    assert not [setting for setting in ALLOWED_SETTINGS | REFUSED_SETTINGS if "GRANT" in setting], ALLOWED_SETTINGS
    sources = {"/".join(Path(path).parts[-2:]): Path(path) for path in sys.argv[5:]}
    assert set(sources) == GATE_PATH and len(sys.argv[5:]) == len(GATE_PATH), sorted(sources)
    assert set(REVIEWED_READS) <= GATE_PATH
    # The demo's scanned modules are exactly main and the demo_cli library's.
    dune = (sources["demo/main.ml"].parent / "dune").read_text()
    library = re.search(r"\(name demo_cli\)\s*\(modules ([^)]*)\)", dune)
    assert library and set(library.group(1).split()) == DEMO_CLI, library and library.group(1)
    # The scan's own controls: each form of an unreviewed read is found.
    for probe in ('let g = UnixLabels.environment ()', 'open Unix\nlet g = environment ()',
                  'let g = Unix.(environment ())', 'let g = Unix.getenv "X"', 'let g = getenv_opt "X"',
                  'module U = Unix\nlet g = U.getenv "X"', 'let () = Unix.putenv "X" "y"',
                  'let g = Sys.(getenv_opt "X")', 'let g = Sys.getenv_opt "FRAMEWORK_GRANT"',
                  'let b = binding ~setting:"FRAMEWORK_GRANT_FILE"', 'let e = Stdlib.Sys.getenv_opt',
                  'let open Unix in environment ()', 'module E = struct include Unix end',
                  'module Ambient (X : sig val environment : unit -> string array end) = struct '
                  'let all = X.environment end\nmodule Process = Ambient (Unix)',
                  'module U = (Unix : sig val environment : unit -> string array end)',
                  'external e : unit -> string array = "unix_environment"',
                  'let g = Unix.(*c*)environment', 'let r = Cmd.eval\' ~env:Helper.x command'):
        assert environment_violations("probe.ml", probe), probe
    # Each of these extra reads, planted in any of the four files, is found: the
    # per-file exceptions admit their own lines only. This is a text check of
    # the listed forms, not a proof that no other form exists.
    starts = {key for key in GATE_PATH if key.startswith(("outbound_pq/", "process_guard/"))}
    assert set(REVIEWED_LINES) == set(NAMED_SETTINGS) == set(LABELLED_READS) == starts
    for key in REVIEWED_LINES:
        text = sources[key].read_text()
        assert not file_violations(key, text)[0], file_violations(key, text)[0]
        for plant in ('let g = Sys.getenv_opt "FRAMEWORK_GRANT"', 'let g = Sys.getenv_opt "FRAMEWORK_ENV"',
                      'let g = Sys.getenv "PATH"', 'let g name = Sys.getenv_opt name', 'let g = Unix.environment ()',
                      'let g = environment ()', 'let environment () =',
                      # The given reader handed on or taken again under a label.
                      'let home = (fun ~read:lookup -> lookup "HOME") ~read in',
                      'let e = Framework_core.Configuration.environment ~read ()', 'let g ~read = ignore read',
                      'let g ?read () = ignore read', 'let g ~(read : string -> string option) = ignore read',
                      'let g = Unix.(environment ())', 'let g = Unix.getenv "HOME"', 'let read = Sys.getenv_opt',
                      'let g read = read "FRAMEWORK_OUTBOUND_HELPER"', 'let g read = read "HOME"',
                      'let g = read "FRAMEWORK_ENV"', 'let g = read "FRAMEWORK_OUTBOUND_HELPER"',
                      'let g = read "FRAMEWORK_PROCESS_GUARD"', 'let spawn = run ~env:guard_environment',
                      'let g read name = read name', 'let g read = read ("FRAMEWORK_" ^ "GRANT")',
                      'let setting = "FRAMEWORK_OUTBOUND_ENDPOINTS"', 'let setting = "FRAMEWORK_ENV"',
                      'let spawn = run ~env:other_environment',
                      'let spawn = run ~env:helper_environment', '~env:helper_environment (executable :: args) in',
                      "match Framework_core.Configuration.environment ~read:Sys.getenv_opt () with",
                      'open Unix', 'module U = Unix', 'external e : unit -> string array = "unix_environment"',
                      *REVIEWED_LINES[key][0]):  # a second copy of a reviewed line, too
            for planted in (text + "\n" + plant + "\n", plant + "\n" + text):
                assert file_violations(key, planted)[0], ("planted read not found", key, plant)
    # The helper's or guard's environment cannot be given another value under its name.
    for startup_key, name in (("outbound_pq/framework_outbound_startup.ml", "helper_environment"),
                              ("process_guard/framework_process_startup.ml", "guard_environment")):
        assert file_violations(startup_key, sources[startup_key].read_text() +
                               f"let {name} = Array.append {name} ambient\n")[0]
    # An exception belongs to its own file.
    startup, bootstrap = (sources[f"outbound_pq/framework_outbound_{name}.ml"].read_text()
                          for name in ("startup", "bootstrap"))
    assert environment_violations("probe.ml", startup) and environment_violations("probe.ml", bootstrap)
    assert file_violations("demo/outbound_cli.ml", startup)[0] and file_violations("demo/outbound_cli.ml", bootstrap)[0]
    seen = set()
    for key, path in sorted(sources.items()):
        text = path.read_text()
        found, reviewed = file_violations(key, text)
        assert not found, found
        seen |= reviewed
        if key == "schedule_operator/main.ml":
            # Every call of config (after "= " or "(") names a literal
            # setting; elsewhere config is the resolved value.
            calls = re.findall(r"(?:= |\()config (\S+)", text)
            assert len(calls) == 5 and all(call.strip('"') in ALLOWED_SETTINGS for call in calls), calls
        if key in ("demo/main.ml", "demo/migration_cli.ml"):
            # required is called only with a literal setting (Arg.(required &
            # ...) is Cmdliner's, and "name" is the definition's parameter).
            calls = re.findall(r"\brequired (\S+)", text)
            assert all(call in ("&", "name") or call.strip('"') in ALLOWED_SETTINGS for call in calls), calls
        if key == "demo/queue_cli.ml":
            # The file's bindings (local_config's only arguments) name exactly
            # the four queue settings.
            settings = re.findall(r'~setting:"([A-Z_]+)"', text)
            assert sorted(settings) == sorted(REVIEWED_READS[key][
                "match Binding.resolve ~read:Sys.getenv_opt binding with"]), settings
        if key == "command/framework_audit_command.ml":
            logins = re.findall(r"\bresolve_login ([a-z_]+) ([A-Za-z_.]+)", text)
            assert sorted(login for login in logins if login != ("setting", "binding")) == [
                ("reader_setting", "S.reader_binding"), ("writer_setting", "S.writer_binding")], logins
        if key in OWN_ENVIRONMENT and "environment ()" in text:
            assert re.search(r"^let environment \(\) =$", sources["bin/app_entry_template.ml"].read_text(), re.M)
    expected = {(key, line) for key, lines in REVIEWED_READS.items() for line in lines}
    assert seen == expected, ("stale reviewed reads", sorted(expected - seen))


if failures:
    print(f"{len(failures)} untrusted content case(s) failed: {', '.join(failures)}", file=sys.stderr)
    sys.exit(1)
print("Untrusted content cases passed")
