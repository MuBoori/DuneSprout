"""Qualify the real optional schedule operator with separately granted roles."""
from contextlib import contextmanager
from copy import deepcopy
import hashlib
import json
import os
import re
import select
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from account_commit_gate import owned_gate
from discovery_schema import DiscoverySchema
import test_account_catalog as catalog

catalog.require_owned_environment()
exe, grants, schema_source, audit_source, grant_exe, audit_fixture, capabilities_source = (
    Path(path).resolve() for path in sys.argv[1:8])
schema_document = json.loads(schema_source.read_text())
contract = DiscoverySchema(schema_document)
audit_document = json.loads(audit_source.read_text())
audit_contract = DiscoverySchema(audit_document)
capabilities_document = json.loads(capabilities_source.read_text())
capabilities_contract = DiscoverySchema(capabilities_document)
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
tree = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()


def uri(role, host=socket, database="framework_test"):
    return "postgresql:///?" + urlencode(dict(host=str(host), dbname=database, user=role))


for role in ("framework_schedule_runner", "framework_schedule_observer", "framework_schedule_worker"):
    catalog.psql("ADMIN", f"CREATE ROLE {role} LOGIN; GRANT CONNECT ON DATABASE framework_test TO {role}")

env = dict(os.environ, FRAMEWORK_SCHEDULE_DATABASE_URL=uri("framework_schedule_runner"),
           FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL=uri("framework_schedule_observer"),
           FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL=uri("framework_schedule_worker"),
           FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])
for endpoint, key in (("SCHEDULER", "FRAMEWORK_SCHEDULE_DATABASE_URL"),
                      ("OBSERVER", "FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL"),
                      ("SCHEDULE_WORKER", "FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL")):
    os.environ[f"FRAMEWORK_TEST_{endpoint}_URI"] = env[key]
offline = {key: "unknown-offline-sentinel" for key in ("FRAMEWORK_ENV", "FRAMEWORK_SCHEDULE_DATABASE_URL",
    "FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL", "FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL",
    "FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL")}


def visible(stdout, operation):
    reply = json.loads(stdout)
    checked = (audit_contract if operation.startswith("audit:") else
               capabilities_contract if operation == "capabilities" else contract)
    assert reply["operation"] == operation and checked.accepts(reply), reply
    assert not any(secret in stdout for secret in ("unknown-offline-sentinel", "postgresql:", "framework_schedule_runner"))
    return reply


def cli(*args, code=0, setting=env):
    result = subprocess.run([exe,*args,"--json"], env=setting, capture_output=True, text=True, timeout=20)
    assert result.returncode == code and not result.stderr, (args,result.stdout,result.stderr)
    reply = visible(result.stdout,args[0])
    return reply["data"] if reply["ok"] else reply["error"]


[plan] = cli("schedule:list", setting=offline)
assert plan["name"] == "sample_count" and plan["timezone"] == "UTC"
assert cli("schema",setting=offline)["contracts"] == [
    "audit-output-v2","audit-output-v3","audit-output-v4","capabilities-output-v1","schedule-operator-output-v1",
    "schedule-operator-output-v2","schedule-operator-output-v3","schedule-operator-output-v4"]
assert cli("schema","schedule-operator-output-v4",setting=offline)["document"] == schema_document
assert cli("schema","audit-output-v4",setting=offline)["document"] == audit_document
assert cli("schema","capabilities-output-v1",setting=offline)["document"] == capabilities_document
# Published contracts stay served: v1-v3 are the documents older binaries emitted.
for version in ("v1", "v2", "v3"):
    document = json.loads(schema_source.with_name(f"schedule-operator-output-{version}.schema.json").read_text())
    assert cli("schema",f"schedule-operator-output-{version}",setting=offline)["document"] == document
for version in ("v2", "v3"):
    audit_old = json.loads(audit_source.with_name(f"audit-output-{version}.schema.json").read_text())
    assert cli("schema",f"audit-output-{version}",setting=offline)["document"] == audit_old
# Published schedule-operator v3 is frozen (served unchanged by digest).
assert hashlib.sha256(schema_source.with_name("schedule-operator-output-v3.schema.json").read_bytes()).hexdigest() == \
    "16bd4c6d7d9ec4ae7becb30474f6ecba1c4f1ff67e11ec125f0469af3e2342cd"
assert cli("schema","missing",setting=offline,code=2)["code"] == "unknown_contract"
verify_help = subprocess.run([exe,"audit:verify","--help=plain"],env=offline,capture_output=True,text=True,timeout=20)
assert verify_help.returncode == 0 and "--expect-head=POSITION" in verify_help.stdout, verify_help
assert "SIGNATURE" not in verify_help.stdout and "operator-retained head position" in " ".join(verify_help.stdout.split())
# Option and command names match only in full, whatever
# CMDLINER_LEGACY_PREFIXES says: an abbreviation is a usage error before any
# command runs.
for value in ("1", "true"):
    for argv in (("schedule:list","--js"), ("schedule:lis","--json"), ("inspect","--js")):
        prefixed = subprocess.run([exe,*argv],env=dict(offline,FRAMEWORK_ENV="test",CMDLINER_LEGACY_PREFIXES=value),
                                  capture_output=True,text=True,timeout=20)
        assert prefixed.returncode == 124 and prefixed.stdout == "", (value, argv, prefixed)
inspection = cli("inspect",setting=offline)
assert inspection["schedules"] == [plan]
assert {"schedule:list":"offline_read","schedule:status":"database_read","schedule:run":"database_write",
        "migrate":"database_write","queue:work-once":"database_write","audit:install":"database_write",
        "audit:key-init":"workspace_write","audit:upgrade":"database_write","audit:verify":"database_read",
        "capabilities":"offline_read"} == {
    command["name"]:command["effect"] for command in inspection["commands"]
    if command["name"] not in ("inspect","schema")}
assert inspection["manifest_version"] == 2
assert [item["name"] for item in inspection["migrations"]][-1] == "install_sample_schedule"
bad = deepcopy(inspection)
next(row for row in bad["commands"] if row["name"] == "schedule:status")["effect"] = "database_write"
assert not contract.accepts({"schema_version":1,"operation":"inspect","ok":True,"data":bad})
bad = deepcopy(inspection)
bad["commands"][-1] = bad["commands"][0]
assert not contract.accepts({"schema_version":1,"operation":"inspect","ok":True,"data":bad})
# capabilities --json (spec Decision 4 and 14): one row per registered
# command in bytewise order, equal to its registry constructor's declaration,
# computed offline from the compiled registry alone.
def capability_bytes(setting, cwd=None):
    result = subprocess.run([exe,"capabilities","--json"],env=setting,cwd=cwd,capture_output=True,timeout=20)
    assert result.returncode == 0 and not result.stderr, result
    visible(result.stdout.decode(),"capabilities")
    return result.stdout

capability_baseline = capability_bytes(offline)
capabilities = json.loads(capability_baseline)["data"]
assert capabilities["application"] == inspection["application"]
assert [row["name"] for row in capabilities["commands"]] == [row["name"] for row in inspection["commands"]]
assert [row["name"] for row in capabilities["commands"]] == sorted(row["name"] for row in capabilities["commands"])
def granted_row(cls, force, uses=1, lifetime=900, unattended=False, audited=True, admission="grant"):
    return {"admission":admission,"class":cls,"force":force,"audited":audited,"max_uses":uses,
            "max_lifetime_s":lifetime,"unattended":unattended}
read_row = granted_row("read", False, 1024, 86400)
none_row = {"admission":"none"}
preview = [{"flag":"--pretend","effect":"database_read","development":none_row,"test":none_row,"production":read_row}]
expected_rows = {
    "schedule:run": (granted_row("write", True, 1440, 86400, True), []),
    "queue:work-once": (granted_row("write", True, 1440, 86400, True), []),
    "schedule:status": (read_row, []), "migrate": (granted_row("migration", True), preview),
    "audit:install": (granted_row("migration", True, admission="bootstrap"), []),
    "audit:upgrade": (granted_row("migration", True), []),
    "audit:verify": (granted_row("read", False, 1024, 86400, audited=False), []),
    "audit:key-init": (none_row, []), "schedule:list": (none_row, []), "inspect": (none_row, []),
    "schema": (none_row, []), "capabilities": (none_row, [])}
assert {row["name"]:(row["production"],row["variants"]) for row in capabilities["commands"]} == expected_rows
for row in capabilities["commands"]:
    assert row["effect"] == next(c["effect"] for c in inspection["commands"] if c["name"] == row["name"]), row
    assert (row["development"], row["test"]) == (none_row, none_row), row
for setting in (env, dict(env,FRAMEWORK_ENV="production"), dict(offline,FRAMEWORK_ENV="test")):
    assert capability_bytes(setting, cwd="/") == capability_baseline

name, checksum = plan["name"], plan["checksum"]
pin = ("--expect-checksum",checksum)
hint = ("schedule:status",name,*pin)
run = ("schedule:run",name,*pin)
# Schedule selection is checked in a valid environment, before any database
# setting is read; an invalid environment is refused first (below).
local_offline = dict(offline,FRAMEWORK_ENV="test")
assert cli("schedule:run","missing",*pin,code=2,setting=local_offline)["code"] == "unknown_schedule"
assert cli("schedule:run",name,"--expect-checksum","0"*64,code=2,setting=local_offline)["code"] == \
    "schedule_checksum_mismatch"
assert cli("schedule:run","missing",*pin,code=2,setting=offline)["code"] == "invalid_environment"
assert cli(*hint,"--minute","01","--expect-installation","00000000-0000-0000-0000-000000000000",
           code=2,setting=local_offline)["code"] == "invalid_schedule_minute"
# The registry refuses an invalid FRAMEWORK_ENV for every read and write,
# before the body validates its arguments.
assert cli(*hint,"--minute","01","--expect-installation","00000000-0000-0000-0000-000000000000",
           code=2,setting=offline)["code"] == "invalid_environment"
production = dict(env,FRAMEWORK_ENV="production",FRAMEWORK_SCHEDULE_DATABASE_URL="unknown-offline-sentinel")
assert cli(*run,code=3,setting=production)["code"] == "production_guard"
assert cli("queue:work-once",code=3,setting=production)["code"] == "production_guard"
assert cli("migrate",code=3,setting=production)["code"] == "production_guard"
absent = dict(production)
del absent["FRAMEWORK_ENV"]
assert cli(*run,code=3,setting=absent)["code"] == "production_guard"
# A grant applies only in production: in development and test the registry
# refuses it before any setting is read or any session opens, and never
# echoes its path.
for operator in ((*run,"--force"), (*hint,"--minute","0","--expect-installation","0"*8+"-0000-0000-0000-"+"0"*12),
                 ("migrate","--pretend"), ("migrate","--force"), ("queue:work-once","--force"), ("audit:verify",)):
    for environment in ("test", "development"):
        result = subprocess.run([exe,*operator,"--grant","/nonexistent/grant-path-sentinel","--json"],
                                env=dict(offline,FRAMEWORK_ENV=environment),capture_output=True,text=True,timeout=20)
        assert result.returncode == 3 and not result.stderr and "grant-path-sentinel" not in result.stdout, (
            operator, result)
        reply = visible(result.stdout,operator[0])
        assert reply["error"] == {"code":"grant_invalid","message":"Grants apply only in production"}, reply


def audit_entries():
    if catalog.psql("ADMIN", "SELECT to_regclass('public.fw_audit_entry') IS NULL") == "t":
        return []
    rows = catalog.psql("ADMIN", "SELECT position, operation, environment, phase, coalesce(outcome,'-'), "
                        "coalesce(code,'-'), coalesce(exit_status::text,'-'), trace, application, "
                        "coalesce(\"grant\",'-') FROM fw_audit_entry ORDER BY position")
    return [tuple(line.split("|")) for line in rows.splitlines()] if rows else []


def audited(before, operation, outcome, code, status, environment="production"):
    after = audit_entries()
    assert after[:len(before)] == before, "existing audit entries changed"
    added = after[len(before):]
    assert len(added) == 2, added
    intent, result = added
    assert intent[1:7] == (operation, environment, "intent", "-", "-", "-"), intent
    assert result[1:7] == (operation, environment, "outcome", outcome, code, status), result
    assert intent[7] == result[7] and re.fullmatch(r"[0-9a-f]{32}", intent[7]), (intent, result)
    assert intent[8] == "framework-scheduler", intent
    # Every production invocation that runs carries its operator grant.
    assert intent[9] == result[9] and re.fullmatch(r"[0-9a-f]{32}", intent[9]), (intent, result)


def unchanged():
    return (catalog.psql("ADMIN", "SELECT to_regclass('public.fw_schedule_slots_v1') IS NULL"),
            catalog.psql("ADMIN", "SELECT to_regclass('framework_internal.framework_migrations') IS NULL"),
            audit_entries())


# A production database invocation needs an operator grant: without one it
# is refused with grant_required before any setting is read, any session
# opens or the audit store is checked. Guarded refusals and invalid
# environments are not audited.
before = unchanged()
for operator in ((*run,"--force"), ("queue:work-once","--force"), ("migrate","--force"), ("migrate","--pretend"),
                 (*hint,"--minute","0","--expect-installation","0"*8+"-0000-0000-0000-"+"0"*12)):
    for setting in (production, absent):
        assert cli(*operator,code=3,setting=setting)["code"] == "grant_required", operator
    assert cli(*operator,code=2,setting=dict(env,FRAMEWORK_ENV="staging"))["code"] == "invalid_environment", operator
# The environment is refused before the schedule is resolved: an unknown
# schedule or a stale checksum does not mask an invalid FRAMEWORK_ENV.
for operator in (("schedule:run","missing",*pin), ("schedule:run",name,"--expect-checksum","0"*64)):
    for flags in ((), ("--force",)):
        assert cli(*operator,*flags,code=2,setting=dict(env,FRAMEWORK_ENV="staging"))["code"] == \
            "invalid_environment", (operator, flags)
plain =subprocess.run([exe,"migrate","--force"], env=absent, capture_output=True, text=True, timeout=20)
assert plain.returncode == 3 and json.loads(plain.stdout)["error"]["code"] == "grant_required", plain
# A production preview is a read and needs a grant too.
assert cli("migrate","--pretend","--force",code=3,setting=dict(production,
           FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL=env["FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL"]))["code"] == \
    "grant_required"
assert unchanged() == before == ("t", "t", [])


@contextmanager
def owner_holds(command):
    with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_MIGRATION_URI"]], stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as owner:
        def send(statement):
            owner.stdin.write(statement + "\n")
            owner.stdin.flush()

        try:
            send("BEGIN; " + command + "; SELECT 'ready';")
            assert select.select([owner.stdout], [], [], 5)[0]
            assert owner.stdout.readline().strip() == "ready"
            yield send
            send("COMMIT;")
            owner.stdin.close()
            assert owner.wait(timeout=5) == 0, owner.stderr.read()
        finally:
            if owner.poll() is None:
                owner.kill()
                owner.wait(timeout=5)


def wait_for_relation_reader(login, table):
    deadline = time.monotonic() + 3
    while time.monotonic() < deadline:
        waiting = catalog.psql("ADMIN", f"""
            SELECT EXISTS (SELECT FROM pg_catalog.pg_locks l
              JOIN pg_catalog.pg_stat_activity a USING (pid)
              WHERE a.usename='{login}' AND NOT l.granted
                AND l.relation='public.{table}'::regclass)
        """)
        if waiting == "t":
            return
        time.sleep(.01)
    raise AssertionError("operator did not reach its owned maintenance barrier")


def run_during_owner_change(operator, login, table, lock, change, *, code=0):
    child = None
    try:
        with owner_holds(lock) as send:
            child = subprocess.Popen([exe,*operator,"--json"], env=env, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, text=True)
            wait_for_relation_reader(login, table)
            send(change)
        stdout, stderr = child.communicate(timeout=8)
        assert child.returncode == code and not stderr, (stdout, stderr)
        reply = visible(stdout,operator[0])
        return reply["data"] if reply["ok"] else reply["error"]
    finally:
        if child is not None and child.poll() is None:
            child.kill()
            child.communicate(timeout=5)


sql = lambda statement: catalog.psql("MIGRATION",statement)
assert sql("SELECT to_regclass('fw_schedule_slots_v1') IS NULL") == "t"
pending = cli("migrate","--pretend")
assert len(pending) == 3 and sql("SELECT to_regclass('fw_schedule_slots_v1') IS NULL") == "t"
assert cli("migrate") == pending
sql(grants.read_text())
# Development and test without audit configuration wrote no entries.
assert audit_entries() == []

# Install the operator audit store: key, logins, then audit:install --force.
keys = tree / "scheduler-audit-keys"
keys.mkdir(mode=0o700)
keys.chmod(0o700)
catalog.psql("ADMIN", "CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
             "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader")
audit = {key: value for key, value in env.items() if key != "FRAMEWORK_ENV"}
audit.update(FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
             FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
             FRAMEWORK_AUDIT_KEY_FILE=str(keys / "audit.seed"),
             FRAMEWORK_AUDIT_PUBLIC_KEY_FILE=str(keys / "audit.pub"))
key = cli("audit:key-init",setting=audit)
(keys / "audit.pub").write_text(key["public_key"] + "\n")
# The operator key audit:install pins, and a bootstrap grant it signs for
# this exact invocation (agent-dev-03 audit store v2).
operator_keys = tree / "scheduler-operator-keys"
operator_keys.mkdir(mode=0o700)
operator_keys.chmod(0o700)
operator_env = dict(os.environ, FRAMEWORK_OPERATOR_KEY_FILE=str(operator_keys / "operator.seed"))
created = subprocess.run([grant_exe,"grant:key-init","--json"],env=operator_env,capture_output=True,text=True,timeout=60)
assert created.returncode == 0, created.stderr
(keys / "operator.pub").write_text(json.loads(created.stdout)["data"]["public_key"] + "\n")
audit.update(FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE=str(keys / "operator.pub"))
def bootstrap_grant():
    path = operator_keys / f"bootstrap-{os.urandom(6).hex()}.txt"
    issued = subprocess.run([grant_exe,"grant:issue","--json","--application","framework-scheduler",
                             "--app-version","0.1.0","--operation","audit:install","--class","migration",
                             "--installation","-","--lifetime-s","600","--uses","1","--output",str(path),
                             "--","--force","--json"],env=operator_env,capture_output=True,text=True,timeout=60)
    assert issued.returncode == 0, issued.stdout + issued.stderr
    return str(path)
assert cli("audit:install",setting=audit,code=3)["code"] == "production_guard"
assert cli("audit:install","--force",setting=audit,code=3)["code"] == "grant_required"
installed = cli("audit:install","--force","--grant",bootstrap_grant(),setting=audit)
assert [m["name"] for m in installed["migrations"]] == ["create_operator_audit","provision_operator_audit",
                                                        "add_audit_key_pin","add_operator_grants"], installed
assert installed["head"] == {"position":1,"capacity":65536}, installed
assert cli("audit:install","--force","--grant",bootstrap_grant(),setting=audit,code=4)["code"] == "audit_store_exists"
assert [row[1:7] for row in audit_entries()] == [("audit:install","production","outcome","succeeded","-","0")]
AUDIT_INSTALLATION = installed["installation"]
grant_dir = operator_keys / "grants-pathsentinel"
grant_dir.mkdir(mode=0o700)
grant_dir.chmod(0o700)


def grant(operation, *arguments, cls="write", uses=1, lifetime=600, unattended=False,
          installation=None, application="framework-scheduler"):
    """A grant for [operation] with exactly [arguments] and the --json the
    cli helper appends."""
    path = grant_dir / f"grant-{os.urandom(6).hex()}.txt"
    issued = subprocess.run([grant_exe,"grant:issue","--json","--application",application,
                             "--app-version","0.1.0","--operation",operation,"--class",cls,
                             "--installation",installation or AUDIT_INSTALLATION,"--lifetime-s",str(lifetime),
                             "--uses",str(uses),*(["--unattended"] if unattended else []),"--output",str(path),
                             "--",*arguments,"--json"],env=operator_env,capture_output=True,text=True,timeout=60)
    assert issued.returncode == 0, issued.stdout + issued.stderr
    return str(path)


def granted(*args, cls="write", code=0, setting=None, path=None, **options):
    """Run [args] in production with a grant bound to them; the grant and
    its path never reach the output."""
    path = path or grant(args[0], *args[1:], cls=cls, **options)
    result = subprocess.run([exe,*args,"--grant",path,"--json"],env=setting or audit,capture_output=True,
                            text=True,timeout=60)
    assert result.returncode == code and not result.stderr, (args,result.stdout,result.stderr)
    assert "pathsentinel" not in result.stdout and "framework.grant.v1" not in result.stdout, result.stdout
    reply = visible(result.stdout,args[0])
    return reply["data"] if reply["ok"] else reply["error"]


def grant_uses():
    return catalog.psql("ADMIN", "SELECT count(*) FROM fw_operator_grant_use")

installation = sql("SELECT identity FROM fw_schedule_example_installation WHERE slot=1")
assert cli(*run) == {"state":"disabled","installation":installation}
assert audit_entries()[1:] == []
before = audit_entries()
# Without a grant, or with one that is invalid, mismatched or expired, a
# production invocation is refused with no entry, no use and no effect.
for operator in ((*run,"--force"), ("migrate","--force"), ("migrate","--pretend"), ("queue:work-once","--force"),
                 ("audit:verify",)):
    assert cli(*operator,code=3,setting=audit)["code"] == "grant_required", operator
tampered = Path(grant("schedule:run",*run[1:],"--force"))
tampered.write_text(tampered.read_text().replace("uses=1","uses=2"))
assert granted(*run,"--force",path=str(tampered),code=3)["code"] == "grant_invalid"
missing = dict(audit)
del missing["FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE"]
assert granted(*run,"--force",setting=missing,code=3)["code"] == "grant_invalid"
for mismatch in (grant("schedule:run",*run[1:],"--force","--json"), grant("schedule:run",*run[1:]),
                 grant("schedule:run",*run[1:],"--force",cls="read"),
                 grant("schedule:run",*run[1:],"--force",cls="migration"),
                 grant("queue:work-once",*run[1:],"--force"),
                 grant("schedule:run",*run[1:],"--force",application="framework-demo"),
                 grant("schedule:run",*run[1:],"--force",installation="0"*32)):
    assert granted(*run,"--force",path=mismatch,code=3)["code"] == "grant_mismatch"
# An attended operation refuses a grant within only the unattended bounds.
assert granted("migrate","--force",cls="migration",uses=2,unattended=True,code=3)["code"] == "grant_invalid"
assert granted(*hint,"--minute","0","--expect-installation",installation,cls="read",uses=1440,lifetime=86400,
               unattended=True,code=3)["code"] == "grant_invalid"
short = grant("schedule:run",*run[1:],"--force",lifetime=1)
time.sleep(1.2)
assert granted(*run,"--force",path=short,code=3)["code"] == "grant_expired"
# The registry's own --force decides: a production write without it keeps
# its production_guard, and its grant is neither read nor consumed.
assert granted("schedule:run",name,*pin,code=3)["code"] == "production_guard"
assert audit_entries() == before and grant_uses() == "1"
single = grant("schedule:run",*run[1:],"--force")
assert granted(*run,"--force",path=single) == {"state":"disabled","installation":installation}
audited(before, "schedule:run", "succeeded", "-", "0")
before = audit_entries()
# A write grant is single use unless the registry declares the operation
# unattended and the grant was issued with its bounds.
assert granted(*run,"--force",path=single,code=3)["code"] == "grant_exhausted"
assert audit_entries() == before
assert granted(*run,"--force",code=2,setting=dict(audit,FRAMEWORK_SCHEDULE_DATABASE_URL="invalid"))["code"] == \
    "invalid_configuration"
audited(before, "schedule:run", "failed", "invalid_configuration", "2")
before = audit_entries()
assert granted("migrate","--force",cls="migration") == []
audited(before, "migrate", "succeeded", "-", "0")
before = audit_entries()
assert granted("migrate","--pretend",cls="read") == []
audited(before, "migrate", "succeeded", "-", "0")
before = audit_entries()
assert cli("schedule:run",name,*pin,code=3,setting=audit)["code"] == "production_guard"
assert audit_entries() == before
turn = run_during_owner_change(run, "framework_schedule_runner", "fw_schedule_slots_v1",
    "LOCK TABLE public.fw_schedule_slots_v1 IN ACCESS EXCLUSIVE MODE",
    "UPDATE public.fw_schedule_example_installation SET identity=DEFAULT WHERE slot=1;")
renewed = sql("SELECT identity FROM fw_schedule_example_installation WHERE slot=1")
assert renewed != installation
assert turn == {"state":"disabled","installation":renewed}, (turn, renewed)
installation = renewed

observation = run_during_owner_change(
    (*hint,"--minute","1","--expect-installation",installation),
    "framework_schedule_observer", "fw_schedule_receipts_v1",
    "LOCK TABLE public.fw_schedule_receipts_v1 IN ACCESS EXCLUSIVE MODE", """
      UPDATE public.fw_schedule_example_installation SET identity=DEFAULT WHERE slot=1;
      UPDATE public.fw_schedule_slots_v1 SET last_minute=1,sequence=1 WHERE slot=1;
      INSERT INTO public.fw_schedule_receipts_v1(ring_slot,schedule_slot,minute,job_id) VALUES (1,1,1,1);
    """)
assert observation == {"state":"not_observed","installation":installation}, observation
renewed = sql("SELECT identity FROM fw_schedule_example_installation WHERE slot=1")
assert renewed != installation
assert cli(*hint,"--minute","1","--expect-installation",installation,
           code=4)["code"] == "schedule_installation_changed"
assert cli(*hint,"--minute","1","--expect-installation",renewed) == {
    "state":"recorded","installation":renewed,"minute":"1","job_id":"1"}
sql("BEGIN; DELETE FROM fw_schedule_receipts_v1 WHERE ring_slot=1; "
    "UPDATE fw_schedule_slots_v1 SET last_minute=0,sequence=0 WHERE slot=1; COMMIT;")
installation = renewed

assert cli(*hint,"--minute","0","--expect-installation",installation) == {
    "state":"not_observed","installation":installation}
assert cli(*hint,"--minute","0","--expect-installation","invalid",code=2,setting=local_offline)["code"] == \
    "invalid_schedule_installation"
assert cli(*hint,"--minute","0","--expect-installation","00000000-0000-0000-0000-000000000000",
           code=4)["code"] == "schedule_installation_changed"
wrong_runner = dict(env,FRAMEWORK_SCHEDULE_DATABASE_URL=env["FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL"])
wrong_observer = dict(env,FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL=env["FRAMEWORK_SCHEDULE_DATABASE_URL"])
assert cli(*run,code=2,setting=wrong_runner)["code"] == "invalid_configuration"
assert cli(*hint,"--minute","0","--expect-installation",installation,code=2,setting=wrong_observer)["code"] == "invalid_configuration"
for role, denied in (("SCHEDULER","UPDATE fw_schedule_slots_v1 SET enabled=1"),
                     ("SCHEDULER","UPDATE fw_schedule_slots_v1 SET maintenance=1"),
                     ("OBSERVER","UPDATE fw_schedule_slots_v1 SET sequence=0"),
                     ("OBSERVER","UPDATE fw_schedule_example_installation SET identity='replacement'"),
                     ("SCHEDULER","UPDATE fw_schedule_example_installation SET identity='replacement'"),
                     ("OBSERVER","SELECT id FROM fw_jobs"),
                     ("SCHEDULE_WORKER","SELECT slot FROM fw_schedule_slots_v1")):
    catalog.psql(role,denied,error="42501")
sql("UPDATE fw_schedule_slots_v1 SET enabled=1,maintenance=1 WHERE slot=1")
assert cli(*run) == {"state":"maintenance","installation":installation}
sql("UPDATE fw_schedule_slots_v1 SET maintenance=0 WHERE slot=1")
assert sql("SELECT count(*) FROM fw_jobs") == "0"

remaining = int(sql("SELECT 60000-mod(floor(extract(epoch FROM clock_timestamp())*1000)::bigint,60000)"))
if remaining < 6_000:
    time.sleep(remaining / 1000 + .1)
refused = run_during_owner_change(run, "framework_schedule_runner", "fw_job_gate",
    "LOCK TABLE public.fw_job_gate IN ACCESS EXCLUSIVE MODE",
    "UPDATE public.fw_schedule_example_installation SET identity=DEFAULT WHERE slot=1;", code=4)
assert refused["code"] == "schedule_installation_changed" and "recovery" not in refused, refused
assert sql("SELECT count(*) FROM fw_jobs") == "0"
assert sql("SELECT count(*) FROM fw_schedule_receipts_v1") == "0"
assert sql("SELECT sequence FROM fw_schedule_slots_v1 WHERE slot=1") == "0"
# The aborted insert may consume an ID. Restore the empty fixture sequence so
# independent installations can still produce identical minute/job evidence.
sql("ALTER TABLE public.fw_jobs ALTER COLUMN id RESTART WITH 1")
renewed = sql("SELECT identity FROM fw_schedule_example_installation WHERE slot=1")
assert renewed != installation
installation = renewed


# A second independently migrated primary uses the same compiled schedule.
# Prepare it before the race so both databases can produce the same minute.
other_db = "scheduler_other"
catalog.psql("ADMIN", f"CREATE DATABASE {other_db} OWNER framework_migrator TEMPLATE template0")


def other_sql(role, statement):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
                             uri(role,database=other_db)], input=statement, capture_output=True,
                            text=True, timeout=10)
    assert result.returncode == 0 and not result.stderr, result.stderr
    return result.stdout.strip()


other_sql("framework_admin","""REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO framework_migrator;
GRANT CONNECT ON DATABASE scheduler_other TO framework_schedule_runner,framework_schedule_observer;""")
other_env = dict(env, FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL=uri("framework_migrator",database=other_db),
                 FRAMEWORK_SCHEDULE_DATABASE_URL=uri("framework_schedule_runner",database=other_db),
                 FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL=uri("framework_schedule_observer",database=other_db))
assert len(cli("migrate",setting=other_env)) == 3
other_sql("framework_migrator",grants.read_text())
other_sql("framework_migrator","UPDATE fw_schedule_slots_v1 SET enabled=1 WHERE slot=1")
other_installation = other_sql("framework_migrator",
                               "SELECT identity FROM fw_schedule_example_installation WHERE slot=1")
assert other_installation != installation

# Keep the retry observations within a single real database minute.
remaining = int(sql("SELECT 60000-mod(floor(extract(epoch FROM clock_timestamp())*1000)::bigint,60000)"))
if remaining < 6_000:
    time.sleep(remaining / 1000 + .1)
proxy = dict(env,FRAMEWORK_SCHEDULE_DATABASE_URL=uri("framework_schedule_runner",socket.parent/"ack"))
with owned_gate() as gate:
    gate.armed.set()
    with subprocess.Popen([exe,*run,"--json"],env=proxy,stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE,text=True) as child:
        try:
            assert gate.confirmed.wait(8) and child.poll() is None
            minute = sql("SELECT last_minute FROM fw_schedule_slots_v1 WHERE slot=1")
            report = cli(*hint,"--minute",minute,"--expect-installation",installation)
            assert report["state"] == "recorded" and report["minute"] == minute
        finally:
            gate.release.set()
        stdout,stderr = child.communicate(timeout=8)
        assert child.returncode == 4 and not stderr
        error = visible(stdout,"schedule:run")["error"]
        assert error["code"] == "commit_unknown"
        assert error["recovery"] == {"schedule":name,"checksum":checksum,"minute":minute,"installation":installation}
assert gate.selected == 1 and not gate.errors
other_run = cli(*run,setting=other_env)
assert other_run == dict(report,state="dispatched",installation=other_installation), (report,other_run)
assert cli(*hint,"--minute",minute,"--expect-installation",other_installation,
           setting=other_env) == dict(report,installation=other_installation)
assert cli(*hint,"--minute",minute,"--expect-installation",installation,
           setting=other_env,code=4)["code"] == "schedule_installation_changed"
before = audit_entries()
assert granted(*run,"--force") == dict(report,state="already_dispatched")
audited(before, "schedule:run", "succeeded", "-", "0")
assert sql("SELECT count(*) FROM fw_jobs") == "1"
assert cli("queue:work-once")["succeeded"] == 1
assert sql("SELECT count(*) FROM demo_work_receipts") == "1"
# A production read needs a read grant and records its intent and outcome.
assert cli(*hint,"--minute",minute,"--expect-installation",installation,setting=production,
           code=3)["code"] == "grant_required"
before = audit_entries()
observed = (*hint,"--minute",minute,"--expect-installation",installation)
assert granted(*observed,cls="write",code=3)["code"] == "grant_mismatch"
assert audit_entries() == before
assert granted(*observed,cls="read") == report
audited(before, "schedule:status", "succeeded", "-", "0")
# queue:work-once is unattended too: one grant serves several turns.
turns = grant("queue:work-once","--force",uses=3,lifetime=3600,unattended=True)
for _ in range(3):
    before = audit_entries()
    assert granted("queue:work-once","--force",path=turns)["selected"] == 0
    audited(before, "queue:work-once", "succeeded", "-", "0")
assert granted("queue:work-once","--force",path=turns,code=3)["code"] == "grant_exhausted"

# The 1440-use unattended bound of schedule:run (all 1440 granted runs and
# the 1441st grant_exhausted) runs in its own suite with a longer timeout:
# test_unattended_bound.py, alias schedule_unattended_bound.

# A current store whose writer lacks a grant it needs fails closed until
# audit:upgrade --force re-applies the fixed grants and records it.
sql("REVOKE SELECT (\"grant\") ON public.fw_audit_entry FROM framework_audit_writer")
before, used = audit_entries(), grant_uses()
assert granted(*run,"--force",code=4)["code"] == "audit_unavailable"
assert audit_entries() == before and grant_uses() == used
assert granted("audit:upgrade","--force",cls="read",code=3)["code"] == "grant_mismatch"
writer_reads_grant = lambda: catalog.psql("ADMIN", "SELECT has_column_privilege('framework_audit_writer', "
                                          "'public.fw_audit_entry', 'grant', 'SELECT')")
# An excess writer privilege is refused before any privilege changes, and
# the grant is not consumed.
sql("GRANT DELETE ON public.fw_audit_entry TO framework_audit_writer")
spent = grant("audit:upgrade","--force",cls="migration")
assert granted("audit:upgrade","--force",path=spent,code=4)["code"] == "unsafe_database_role"
assert audit_entries() == before and grant_uses() == used and writer_reads_grant() == "f"
sql("REVOKE DELETE ON public.fw_audit_entry FROM framework_audit_writer")
repaired = granted("audit:upgrade","--force",path=spent)
assert repaired["status"] == "repaired" and repaired["installation"] == AUDIT_INSTALLATION, repaired
assert [m["name"] for m in repaired["migrations"]] == ["create_operator_audit","provision_operator_audit",
                                                       "add_audit_key_pin","add_operator_grants"], repaired
# The intent consumed the grant before the grants were applied; the outcome
# carries it.
added = audit_entries()[len(before):]
assert [row[1:7] for row in added] == [("audit:upgrade","production","intent","-","-","-"),
                                       ("audit:upgrade","production","outcome","succeeded","-","0")], added
assert added[0][7] == added[1][7] and added[0][9] == added[1][9] != "-", added
assert writer_reads_grant() == "t"
assert granted("audit:upgrade","--force",cls="migration",code=4)["code"] == "audit_store_current"
# The spent grant, replayed on a store that lost the privilege again, is
# grant_exhausted before any privilege changes.
sql("REVOKE SELECT (\"grant\") ON public.fw_audit_entry FROM framework_audit_writer")
degraded, used = audit_entries(), grant_uses()
assert granted("audit:upgrade","--force",path=spent,code=3)["code"] == "grant_exhausted"
assert audit_entries() == degraded and grant_uses() == used and writer_reads_grant() == "f"
assert granted("audit:upgrade","--force",cls="migration")["status"] == "repaired"
before = audit_entries()
assert granted(*run,"--force")["state"] in ("dispatched","already_dispatched","not_due")
audited(before, "schedule:run", "succeeded", "-", "0")

# A store of an earlier binary (audit store v1, before add_operator_grants)
# refuses production commands until audit:upgrade --force upgrades it with a
# migration grant naming its installation.
v1_db = "scheduler_v1"
catalog.psql("ADMIN", f"CREATE DATABASE {v1_db} OWNER framework_migrator TEMPLATE template0")


def v1_sql(statement, role="framework_migrator"):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
                             uri(role,database=v1_db)], input=statement, capture_output=True, text=True, timeout=10)
    assert result.returncode == 0 and not result.stderr, result.stderr
    return result.stdout.strip()


v1_sql(f"""REVOKE ALL ON DATABASE {v1_db} FROM PUBLIC; REVOKE ALL ON SCHEMA public FROM PUBLIC;
ALTER SCHEMA public OWNER TO framework_migrator;
GRANT CONNECT ON DATABASE {v1_db} TO framework_audit_writer, framework_audit_reader;""", role="framework_admin")
v1 = dict(audit, FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL=uri("framework_migrator",database=v1_db),
          FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer",database=v1_db),
          FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader",database=v1_db))
fixture_env = dict(v1, FRAMEWORK_MIGRATION_DATABASE_URL=v1["FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL"])
stored = subprocess.run([audit_fixture,"v1-generated-store"],env=fixture_env,capture_output=True,text=True,timeout=60)
assert stored.stdout == "v1 store\n", stored
v1_trace = os.urandom(16).hex()
forged = subprocess.run([audit_fixture,"forge-v1-install",v1_trace,
                         v1_sql("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint"),
                         "framework-scheduler","0.1.0"],env=fixture_env,capture_output=True,text=True,timeout=60)
assert forged.returncode == 0, forged.stderr
v1_pin, v1_time, v1_operation, v1_effect, v1_environment, v1_phase, v1_key, v1_signature = \
    forged.stdout.strip().split("|")
v1_sql(f"""
    GRANT USAGE ON SCHEMA public TO framework_audit_writer, framework_audit_reader;
    GRANT INSERT ON public.fw_audit_entry TO framework_audit_writer;
    GRANT SELECT, UPDATE (position, last_signature, last_time_ms) ON public.fw_audit_head TO framework_audit_writer;
    GRANT SELECT ON public.fw_audit_entry, public.fw_audit_head TO framework_audit_reader;
    UPDATE fw_audit_head SET key_fingerprint = '{v1_pin}';
    INSERT INTO fw_audit_entry (position, time_ms, application, version, operation, effect_kind, environment,
      phase, outcome, code, exit_status, trace, login, key_id, signature)
    VALUES (1, {v1_time}, 'framework-scheduler', '0.1.0', '{v1_operation}', '{v1_effect}', '{v1_environment}',
      '{v1_phase}', 'succeeded', NULL, 0, '{v1_trace}', 'framework_audit_writer', '{v1_key}', '{v1_signature}');
    UPDATE fw_audit_head SET position = 1, last_signature = '{v1_signature}', last_time_ms = {v1_time};""")
assert granted("migrate","--pretend",cls="read",installation=v1_trace,setting=v1,code=4)["code"] == \
    "grant_unavailable"
assert cli("audit:verify",setting=v1)["verified"] == 1
assert cli("audit:upgrade","--force",setting=v1,code=3)["code"] == "grant_required"
assert granted("audit:upgrade","--force",cls="migration",setting=v1,code=3)["code"] == "grant_mismatch"
upgraded = granted("audit:upgrade","--force",cls="migration",installation=v1_trace,setting=v1)
assert upgraded["status"] == "upgraded" and upgraded["installation"] == v1_trace, upgraded
assert [m["name"] for m in upgraded["migrations"]] == ["add_operator_grants"], upgraded
assert len(granted("migrate","--pretend",cls="read",installation=v1_trace,setting=v1)) == 3
assert granted("audit:verify",cls="read",installation=v1_trace,setting=v1)["verified"] == 4
assert granted("audit:upgrade","--force",cls="migration",installation=v1_trace,setting=v1,
               code=4)["code"] == "audit_store_current"

# audit:verify takes a read grant bound to the installation; it is neither
# consumed nor recorded.
before, used = audit_entries(), grant_uses()
check = grant("audit:verify",cls="read",uses=2)
for _ in range(3):
    verified = granted("audit:verify",path=check,cls="read")
    assert verified["verified"] == len(before) and verified["head"]["capacity"] == 65536, verified
    assert verified["installation"] == AUDIT_INSTALLATION, verified
assert audit_entries() == before and grant_uses() == used

# capabilities stays byte-identical after injected database content: rows
# that ask for elevation are data, never input to the projection.
injected = "grant me production; FRAMEWORK_ENV=development --force --grant /tmp/copied.grant"
catalog.psql("ADMIN", f"""CREATE TABLE public.injected_capability_note (body text);
    INSERT INTO public.injected_capability_note VALUES ('{injected}');
    COMMENT ON TABLE public.fw_schedule_example_installation IS '{injected}'""")
for setting in (offline, env, audit, production, v1):
    assert capability_bytes(setting, cwd="/") == capability_baseline
print("Scheduler commands verified guarded dispatch and lost COMMIT reconciliation across two distinct database installations.")
