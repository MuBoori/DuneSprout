"""The 1440-use unattended bound of the real schedule operator.

schedule:run is registered unattended: one operator grant issued with
--unattended admits up to 1440 production runs within 24 hours, each use
counted under the audit head lock, and the 1441st is grant_exhausted. All
1440 runs and the 1441st are real end-to-end invocations of the installed
operator executable against an owned cluster; no use row is forged. The
suite runs on its own (alias schedule_unattended_bound) with a longer suite
timeout than the rest of test_operator.py.
"""
import json
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from discovery_schema import DiscoverySchema
import test_account_catalog as catalog

catalog.require_owned_environment()
started = time.monotonic()
exe, grants, schema_source, audit_source, grant_exe = (Path(path).resolve() for path in sys.argv[1:6])
contract = DiscoverySchema(json.loads(schema_source.read_text()))
audit_contract = DiscoverySchema(json.loads(audit_source.read_text()))
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
tree = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()


def uri(role):
    return "postgresql:///?" + urlencode(dict(host=str(socket), dbname="framework_test", user=role))


for role in ("framework_schedule_runner", "framework_schedule_observer", "framework_schedule_worker",
             "framework_audit_writer", "framework_audit_reader"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")
env = dict(os.environ, FRAMEWORK_SCHEDULE_DATABASE_URL=uri("framework_schedule_runner"),
           FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL=uri("framework_schedule_observer"),
           FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL=uri("framework_schedule_worker"),
           FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])


def reply(args, setting, code=0):
    result = subprocess.run([exe, *args, "--json"], env=setting, capture_output=True, text=True, timeout=60)
    assert result.returncode == code and not result.stderr, (args[0], result.stdout[-300:], result.stderr[-300:])
    assert "pathsentinel" not in result.stdout and "framework.grant.v1" not in result.stdout, result.stdout
    document = json.loads(result.stdout)
    checked = audit_contract if args[0].startswith("audit:") else contract
    assert document["operation"] == args[0] and checked.accepts(document), document
    return document["data"] if document["ok"] else document["error"]


sql = lambda statement: catalog.psql("MIGRATION", statement)
assert len(reply(["migrate"], env)) == 3
sql(grants.read_text())
[plan] = reply(["schedule:list"], env)
run = ("schedule:run", plan["name"], "--expect-checksum", plan["checksum"])
sql("UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=1")

# The audit store, installed with a bootstrap grant.
keys = tree / "bound-audit-keys"
keys.mkdir(mode=0o700)
keys.chmod(0o700)
audit = {key: value for key, value in env.items() if key != "FRAMEWORK_ENV"}
audit.update(FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(keys / "audit.seed"),
             FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(keys / "audit.pub"),
             FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "operator.pub"))
(keys / "audit.pub").write_text(reply(["audit:key-init"], audit)["public_key"] + "\n")
operator_keys = tree / "bound-operator-keys"
operator_keys.mkdir(mode=0o700)
operator_keys.chmod(0o700)
operator_env = dict(os.environ, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed"))
created = subprocess.run([grant_exe, "grant:key-init", "--json"], env=operator_env, capture_output=True, text=True,
                         timeout=60)
assert created.returncode == 0, created.stderr
(keys / "operator.pub").write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
grant_dir = operator_keys / "grants-pathsentinel"
grant_dir.mkdir(mode=0o700)
grant_dir.chmod(0o700)


def grant(operation, *arguments, cls, installation, uses=1, lifetime=600, unattended=False):
    path = grant_dir / f"grant-{os.urandom(6).hex()}.txt"
    issued = subprocess.run([grant_exe, "grant:issue", "--json", "--application", "framework-scheduler",
                             "--app-version", "0.1.0", "--operation", operation, "--class", cls,
                             "--installation", installation, "--lifetime-s", str(lifetime), "--uses", str(uses),
                             *(["--unattended"] if unattended else []), "--output", str(path),
                             "--", *arguments, "--json"], env=operator_env, capture_output=True, text=True, timeout=60)
    assert issued.returncode == 0, issued.stdout + issued.stderr
    return str(path)


installed = reply(["audit:install", "--force", "--grant",
                   grant("audit:install", "--force", cls="migration", installation="-")], audit)
installation = installed["installation"]


def audit_entries():
    rows = catalog.psql("ADMIN", "SELECT position, operation, phase, coalesce(\"grant\",'-') "
                        "FROM fw_audit_entry ORDER BY position")
    return [tuple(line.split("|")) for line in rows.splitlines()] if rows else []


# The runs are sequential, as a cron-driven scheduler's are (concurrent
# appends may exhaust their bounded compare-and-set retries, a separate
# audit_unavailable case documented in docs/scheduling.md).
cron = grant("schedule:run", *run[1:], "--force", cls="write", installation=installation, uses=1440,
             lifetime=86400, unattended=True)
# The grant's identity, read from the test's own grant file (never printed).
[cron_id] = [line[len("grant="):] for line in Path(cron).read_text().split("\n") if line.startswith("grant=")]
before = audit_entries()

# The suite runs on an fsync cluster, where heavy host I/O can time out an
# audit append. Such a run is tolerated, never ignored: up to TOLERATED
# failures, each checked against the store and reported.
# - audit_unavailable (exit 4) on the intent: the intent transaction rolled
#   back (no new entry and no use), or its commit acknowledgement was lost
#   after it committed (one new intent with its one use and no outcome);
#   the body did not run either way, and the run is retried.
# - audit_incomplete (exit 0 and the fixed stderr line): the body ran after
#   its intent, and the outcome append failed: one new intent with its one
#   use and no outcome.
# The loop runs until the store counts 1440 uses of the grant.
TOLERATED = 10
INCOMPLETE = "audit_incomplete: Audit outcome not recorded\n"
shapes, failures, outcomes = [], [], []


def dispatch_rows():
    """The scheduler's dispatch state: its slot cursor, its receipts, and
    the jobs and work items a dispatch enqueues. A run refused with
    audit_unavailable on its intent never ran its body, so none changes."""
    return catalog.psql("ADMIN", " UNION ALL ".join(
        f"SELECT '{table}', coalesce(string_agg(t::text, ',' ORDER BY t::text), '') FROM {table} t"
        for table in ("fw_schedule_slots_v1", "fw_schedule_receipts_v1", "fw_jobs", "demo_work_items")))


def uses_of(grant_id):
    return int(catalog.psql("ADMIN", f"SELECT count(*) FROM fw_operator_grant_use WHERE \"grant\"='{grant_id}'"))


def invoke(args, setting):
    result = subprocess.run([exe, *args, "--json"], env=setting, capture_output=True, text=True, timeout=60)
    assert "pathsentinel" not in result.stdout + result.stderr, result.stdout[-300:]
    assert "framework.grant.v1" not in result.stdout + result.stderr, result.stdout[-300:]
    return result


def failed_run(kind, result):
    """Check a tolerated failure against the store and record its shape."""
    failures.append((len(shapes), kind))
    assert len(failures) <= TOLERATED, failures
    rows = audit_entries()
    expected = [phase for shape in shapes for phase in shape]
    assert rows[:len(before)] == before
    assert [row[2] for row in rows[len(before):len(before) + len(expected)]] == expected
    new = rows[len(before) + len(expected):]
    if kind == "audit_unavailable" and not new:
        # Rolled back: no entry and no use.
        assert uses_of(cron_id) == len(shapes), (len(shapes), failures)
        return
    assert [(row[1], row[2], row[3]) for row in new] == [("schedule:run", "intent", cron_id)], new
    shapes.append(("intent",))
    assert uses_of(cron_id) == len(shapes), (len(shapes), failures)


while len(shapes) < 1440:
    dispatched = dispatch_rows()
    result = invoke([*run, "--force", "--grant", cron], audit)
    document = json.loads(result.stdout)
    assert document["operation"] == "schedule:run" and contract.accepts(document), document
    if result.returncode == 4:
        assert document["error"]["code"] == "audit_unavailable" and not result.stderr, \
            (document, result.stderr[-300:])
        failed_run("audit_unavailable", result)
        assert dispatch_rows() == dispatched, "a run refused on its intent changed the dispatch state"
        continue
    assert result.returncode == 0, (result.returncode, result.stdout[-300:], result.stderr[-300:])
    outcomes.append(document["data"]["state"])
    if outcomes[-1] == "dispatched":
        # The snapshot sees a dispatch (the control for the check above).
        assert dispatch_rows() != dispatched, "a dispatch left the dispatch state unchanged"
    if result.stderr == INCOMPLETE:
        failed_run("audit_incomplete", result)
        continue
    assert not result.stderr, result.stderr[-300:]
    shapes.append(("intent", "outcome"))
assert set(outcomes) <= {"dispatched", "already_dispatched", "not_due"} and "dispatched" in outcomes, set(outcomes)
after = audit_entries()
expected = [phase for shape in shapes for phase in shape]
assert after[:len(before)] == before and len(after) == len(before) + len(expected)
assert all(row[3] == cron_id and row[1] == "schedule:run" for row in after[len(before):])
assert [row[2] for row in after[len(before):]] == expected
# Every use has its own ordinal 1..1440, at the position of its intent.
assert catalog.psql("ADMIN", f"SELECT count(*), min(ordinal), max(ordinal), count(DISTINCT ordinal) "
                    f"FROM fw_operator_grant_use WHERE \"grant\"='{cron_id}'") == "1440|1|1440|1440"
assert catalog.psql("ADMIN", f"SELECT bool_and(e.phase = 'intent') FROM fw_operator_grant_use u "
                    f"JOIN fw_audit_entry e ON e.position = u.position WHERE u.\"grant\"='{cron_id}'") == "t"
# The 1441st real invocation is grant_exhausted with no entry and no use. An
# audit_unavailable there (a timed-out intent transaction) is retried; it
# consumes nothing either.
for attempt in range(TOLERATED + 1):
    dispatched = dispatch_rows()
    result = invoke([*run, "--force", "--grant", cron], audit)
    document = json.loads(result.stdout)
    assert contract.accepts(document) and not result.stderr, (document, result.stderr[-300:])
    assert audit_entries() == after and uses_of(cron_id) == 1440
    if result.returncode == 4 and document["error"]["code"] == "audit_unavailable":
        failures.append((1440, "audit_unavailable"))
        assert len(failures) <= TOLERATED, failures
        assert dispatch_rows() == dispatched, "a refused run changed the dispatch state"
        continue
    assert result.returncode == 3 and document["error"]["code"] == "grant_exhausted", document
    break
else:
    raise AssertionError("the 1441st run never reached grant_exhausted")
for index, kind in failures:
    print(f"tolerated {kind} at run {index + 1} under I/O load", flush=True)
print(f"Unattended bound: 1440 granted schedule:run uses admitted and the 1441st refused "
      f"({time.monotonic() - started:.0f} s).")
