"""Exercise verified accounts, transaction-scoped attestations and actual role grants."""
from contextlib import ExitStack, contextmanager
from concurrent.futures import ThreadPoolExecutor
import base64
import hashlib
import os
from pathlib import Path
import secrets
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import install_accounts, psql, require_owned_environment

require_owned_environment()
schema, fixture = [str(Path(x).resolve()) for x in sys.argv[1:]]
socket = os.environ["FRAMEWORK_TEST_SOCKET"]
data, issuer = "framework_tenant_shared", "framework_tenant_issuer"
passwords = {r: secrets.token_hex(24) for r in (data, issuer)}
db = "framework_test"


def uri(role, database=db):
    return "postgresql:///?" + urlencode(dict(host=socket, user=role, dbname=database, password=passwords[role]))


def sql_args(role, database=db):
    return [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=sqlstate",
            "-h", socket, "-d", database, "-U", role]


def sql(role, statement, database=db):
    run = subprocess.run(sql_args(role,database), input=statement, text=True, capture_output=True,
                         env=dict(os.environ, PGPASSWORD=passwords.get(role,"")), timeout=10)
    assert run.returncode == 0, run.stderr
    return run.stdout.strip()


def session(account):
    values = [os.urandom(32), os.urandom(32)]
    def wire(raw):
        return base64.urlsafe_b64encode(raw).rstrip(b"=").decode("ascii")
    def digest(brand, raw):
        purpose = ("framework.accounts."+brand+".v1").encode()
        return wire(hashlib.sha256(b"framework/token/v1/"+bytes([len(purpose)])+purpose+raw).digest())
    psql("MIGRATION", f"""INSERT INTO fw_sessions(session_digest,csrf_digest,account_id,generation,revision,opened_ms,
         observed_ms,idle_end_ms,absolute_end_ms) SELECT '{digest("session",values[0])}','{digest("csrf",values[1])}',
         {account},1,1,t,t,t+900000,t+28800000 FROM (SELECT (extract(epoch from clock_timestamp())*1000)::bigint AS t) clock;
         UPDATE fw_session_gate SET physical=(SELECT count(*) FROM fw_sessions)""")
    return dict(os.environ, FW_SHARED_TEST_DUMMY=dummy_record, FW_FIXTURE_SESSION=wire(values[0]), FW_FIXTURE_CSRF=wire(values[1]),
                FW_SHARED_DATA=uri(data), FW_SHARED_ISSUER=uri(issuer))


def app(env, action, tenant, *args):
    run = subprocess.run([fixture, action, str(tenant), *args], text=True, capture_output=True, env=env, timeout=15)
    assert run.returncode == 0, (action, run.returncode)
    return run.stdout.strip()


def line(child):
    assert select.select([child.stdout], [], [], 8)[0], "fixture did not reach barrier"
    text = child.stdout.readline().strip()
    assert text or child.poll() is None, child.stderr.read()
    return text


def send(child, command):
    child.stdin.write(command+"\n")
    child.stdin.flush()


@contextmanager
def process(args, env):
    with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, env=env) as child:
        try:
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
            child.wait(timeout=5)


subprocess.run([schema,"migrate"],check=True,timeout=30)
install_accounts()
for role, password in passwords.items():
    psql("ADMIN", f"SET password_encryption='scram-sha-256'; CREATE ROLE {role} LOGIN PASSWORD '{password}'; "
                  f"GRANT CONNECT ON DATABASE {db} TO {role}")
hba = Path(socket).parent / "data" / "pg_hba.conf"
hba.write_text(f"local all {data},{issuer} scram-sha-256\n"+hba.read_text())
assert psql("ADMIN", "SELECT pg_reload_conf()") == "t"
deadline = time.monotonic()+3
while True:
    mismatch = subprocess.run(sql_args(issuer)+["-c","SELECT 1"], env=dict(os.environ, PGPASSWORD=passwords[data]),
                              capture_output=True, timeout=4)
    if mismatch.returncode:
        assert b"password authentication failed" in mismatch.stderr
        break
    assert time.monotonic()<deadline
psql("MIGRATION", """CREATE TABLE test_shared_partitioned(id bigint NOT NULL,
   tenant_id bigint NOT NULL REFERENCES fw_tenants(id), n bigint NOT NULL) PARTITION BY LIST(tenant_id);
   CREATE TABLE test_shared_partitioned_a PARTITION OF test_shared_partitioned FOR VALUES IN (1);
   CREATE TABLE test_shared_partitioned_b PARTITION OF test_shared_partitioned FOR VALUES IN (2)""")
psql("MIGRATION", subprocess.check_output([schema,"partition-protect"], text=True, timeout=5))
psql("MIGRATION", subprocess.check_output([schema,"partition-grants"], text=True, timeout=5))
psql("MIGRATION", subprocess.check_output([schema,"grants"], text=True, timeout=5))
psql("MIGRATION", """INSERT INTO fw_accounts(email_key,verifier,active,generation,credential_revision,lock_slot)
     SELECT 'shared'||i||'@example.test','fixture',true,1,1,0 FROM generate_series(1,2) AS i;
     INSERT INTO fw_tenants DEFAULT VALUES; INSERT INTO fw_tenants DEFAULT VALUES;
     INSERT INTO fw_shared.members VALUES (1,1,true),(1,2,false),(2,2,true)""")
psql("ADMIN", "INSERT INTO test_shared_notes(tenant_id,n) VALUES (1,10),(2,20); INSERT INTO test_shared_labels(tenant_id,n) VALUES (1,101),(2,102)")
for role in (data,issuer):
    assert sql(role, """SELECT bool_or(has_any_column_privilege(c.oid,'SELECT,INSERT,UPDATE,REFERENCES')
        OR has_table_privilege(c.oid,'DELETE,TRUNCATE,TRIGGER')) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='fw_shared' AND c.relkind='r'""") == "f"
assert sql(data,"SELECT has_function_privilege('fw_shared.issue(uuid,integer,xid8,bigint,bigint,boolean)','EXECUTE')")=="f"
assert sql(issuer,"SELECT has_any_column_privilege('test_shared_notes','SELECT,INSERT,UPDATE')")=="f"
assert sql(data,"SELECT count(*) FROM test_shared_notes")=="0"
# Each child exercises a preprovisioned session. Generate the native dummy
# verifier once for the suite and parse it in each fresh account service.
dummy_record = subprocess.check_output([schema, "dummy-record"], text=True, timeout=15).strip()
alice,bob=session(1),session(2)
absent="303 Database row not found"
def relation_locks(role, table, mode, granted):
    return psql("ADMIN", f"""SELECT count(*) FROM pg_locks l JOIN pg_stat_activity s USING(pid)
        WHERE s.usename='{role}' AND l.relation='public.{table}'::regclass AND l.mode='{mode}'
          AND l.granted={granted}""")

def wait_relation(role, table, mode):
    deadline = time.monotonic() + 3
    while relation_locks(role, table, mode, "false") != "1":
        assert time.monotonic() < deadline, f"{role} did not wait for {mode} on {table}"

owner_role = "framework_migrator"
graph_tables = ["test_scoped_assignments", "test_scoped_documents", "test_scoped_folders"]
psql("MIGRATION", "REVOKE DELETE ON public.test_shared_notes FROM framework_tenant_shared")
assert sql(data, """SELECT NOT has_table_privilege('test_shared_notes','SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    AND has_column_privilege('test_shared_notes','id','SELECT')""") == "t"
for action, tables, result in [("hold-definition", ["test_shared_notes"], "303 10"),
                               ("hold-graph-definition", graph_tables, "303 0")]:
    with process([fixture, action, "1"], alice) as user, process(sql_args(owner_role), os.environ) as owner:
        assert line(user) == "READY"
        table = tables[-1]
        send(owner, f"BEGIN; ALTER TABLE public.{table} ADD COLUMN ddl_probe integer; ROLLBACK;")
        owner.stdin.close()
        wait_relation(owner_role, table, "AccessExclusiveLock")
        assert all(relation_locks(data, t, "AccessShareLock", "true") == "1" for t in tables)
        send(user, "CONTINUE")
        assert line(user) == result
        assert owner.wait(timeout=5) == 0, owner.stderr.read()
psql("MIGRATION", "GRANT DELETE ON public.test_shared_notes TO framework_tenant_shared")

def ddl_first(env, *args):
    # While a middle relation is locked, observe the exact prefix of granted
    # AccessShareLocks. After the policy change commits admission must fail.
    first, middle, last = graph_tables
    with process(sql_args(owner_role), os.environ) as owner:
        send(owner, f"BEGIN; ALTER POLICY fw_shared_all ON public.{middle} RENAME TO ddl_probe;")
        send(owner, r"\echo held")
        assert line(owner) == "held"
        with process([fixture, *args], env) as user:
            wait_relation(data, middle, "AccessShareLock")
            # Request admission has finished. Isolate the business transaction
            # from the earlier, independently committed request observation.
            floor = psql("MIGRATION", "SELECT floor_ms FROM fw_session_gate")
            assert relation_locks(data, first, "AccessShareLock", "true") == "1"
            assert relation_locks(data, last, "AccessShareLock", "true") == "0"
            send(owner, "COMMIT;")
            owner.stdin.close()
            assert owner.wait(timeout=5) == 0, owner.stderr.read()
            assert line(user) == absent
        assert psql("MIGRATION", "SELECT floor_ms FROM fw_session_gate") == floor
    psql("MIGRATION", f"ALTER POLICY ddl_probe ON public.{middle} RENAME TO fw_shared_all")

ddl_first(alice, "admit-graph", "1")
assert app(alice, "admit-graph", 1) == "303 0"
print("Verified shared account table and ordered graph definition locks, post-DDL refusal and session rollback.")
if os.getenv("FRAMEWORK_VECTOR_QUALIFY") == "1":
    psql("ADMIN", subprocess.check_output([schema, "vector-provision"], text=True, timeout=5))
    psql("MIGRATION", subprocess.check_output([schema, "vector-tables"], text=True, timeout=5))
    psql("MIGRATION", f"GRANT SELECT (embedding) ON test_shared_vectors TO {data}")
    psql("ADMIN", """INSERT INTO test_shared_vectors(tenant_id,n,embedding)
         VALUES (1,100,'[1,0,0]'),(2,200,'[0,0,0]'),(2,201,'[1,0,0]')""")
    assert app(alice, "vector-nearest", 1) == "303 1/0"
    assert app(bob, "vector-nearest", 2) == "303 3/0,2/1"
    assert app(bob, "vector-exact-match", 2) == "303 3/0"
    assert app(alice, "vector-exact-match", 1) == "303 1/0"
    assert app(bob, "vector-exact-match", 1) == absent
    assert app(bob, "vector-nearest", 1) == absent
    assert "Invalid database configuration" in app(alice, "vector-cross", 1)
    print("Verified shared tenant vector scope, cross-table refusal, and foreign tenant refusal.")
cursor_keys = Path(socket).parent / "shared-cursor-keys"
cursor_keys.mkdir(mode=0o700)
for key_name in ("old", "new"):
    key_file = cursor_keys / key_name
    key_file.write_bytes(secrets.token_bytes(32))
    key_file.chmod(0o600)

def cursor_settings(env, after=None, **settings):
    values = dict(env, FW_CURSOR_KEYS=str(cursor_keys), **settings)
    if after is not None:
        values["FW_CURSOR_AFTER"] = after
    return values

def cursor(env, after=None, tenant=2, **settings):
    return app(cursor_settings(env, after, **settings), "cursor", tenant)

def cursor_next(result):
    status, first, token = result.split()
    assert (status, first) == ("303", "20") and token != "last"
    return token

psql("ADMIN", "INSERT INTO test_shared_notes(tenant_id,n) VALUES (2,21),(2,22)")
alice_cursor = cursor_next(cursor(alice))
bob_cursor = cursor_next(cursor(bob))
_, middle, bob_previous, bob_next = cursor(bob, bob_cursor, FW_CURSOR_WINDOW="1").split()
assert middle == "21" and bob_previous != "none" and bob_next != "none"
assert cursor(bob, bob_previous, FW_CURSOR_WINDOW="1").startswith("303 20 none ")
assert cursor(alice, bob_previous, FW_CURSOR_WINDOW="1") == "303 invalid cursor"
assert cursor(alice, bob_cursor) == "303 invalid cursor"
assert cursor(bob, alice_cursor) == "303 invalid cursor"
assert cursor(alice, alice_cursor, tenant=1) == "303 invalid cursor"
assert cursor(alice, alice_cursor, FW_CURSOR_POLICY="notes.archive") == "303 invalid cursor"
with process([fixture,"cursor-park","2"],cursor_settings(alice,bob_cursor)) as rejected:
    assert line(rejected) == "READY"
    rejected_floor = psql("MIGRATION", "SELECT floor_ms FROM fw_session_gate")
    send(rejected, "CONTINUE")
    assert line(rejected) == "303 invalid cursor"
    assert psql("MIGRATION", "SELECT floor_ms FROM fw_session_gate") == rejected_floor
assert cursor(session(2), bob_cursor).startswith("303 21 ")
rotated_cursor = cursor(alice, alice_cursor, FW_CURSOR_MODE="rotate").split()[2]
assert cursor(alice, alice_cursor, FW_CURSOR_MODE="retire") == "303 invalid cursor"
assert cursor(alice, rotated_cursor, FW_CURSOR_MODE="retire") == "303 22 last"
with process([fixture,"cursor-park","2"],
             cursor_settings(bob,bob_previous,FW_CURSOR_WINDOW="1")) as pending_cursor:
    assert line(pending_cursor) == "READY"
    psql("MIGRATION", "DELETE FROM fw_shared.members WHERE account_id=2 AND tenant_id=2")
    send(pending_cursor, "CONTINUE")
    assert line(pending_cursor) == absent
assert cursor(bob, bob_cursor) == absent
psql("MIGRATION", "INSERT INTO fw_shared.members VALUES (2,2,true)")
psql("MIGRATION", "UPDATE fw_accounts SET credential_revision=2 WHERE id=2")
assert cursor(bob, bob_cursor) == "303 invalid cursor"
assert cursor(bob, cursor_next(cursor(bob))).startswith("303 21 ")
psql("ADMIN", "DELETE FROM test_shared_notes WHERE tenant_id=2 AND n IN (21,22)")
print("Verified same-tenant account isolation, tenant and policy binding, credential and key rotation, "
      "authorization rollback and live grant revocation on authenticated cursor reads")
psql("ADMIN","""INSERT INTO test_scoped_folders(tenant_id,local_id,n) VALUES (1,7,10),(2,7,20);
  INSERT INTO test_scoped_documents(tenant_id,local_id,n,folder_id) VALUES (2,11,22,7),(1,11,12,7),
  (2,10,21,7),(1,10,11,7),(2,12,23,NULL);
  INSERT INTO test_scoped_assignments(tenant_id,local_id,n,folder_id,document_id,kind) VALUES
  (1,1,100,7,10,'document'),(2,1,200,7,11,'folder')""")
psql("ADMIN", "ALTER ROLE framework_tenant_shared SET log_statement='all'")
relation_log = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"
filter_start = relation_log.stat().st_size
assert app(alice,"filter-graph",1)=="303 10/"
assert app(alice,"filter-graph",2)=="303 /20"
assert app(bob,"filter-graph",1)==absent
assert app(alice,"threshold-graph",1)=="303 10/"
assert app(alice,"threshold-graph",2)=="303 /20"
assert app(bob,"threshold-graph",1)==absent
with relation_log.open("rb") as stream:
    stream.seek(filter_start)
    executed_filters = sum(b"WITH fw_related AS NOT MATERIALIZED" in line for line in stream)
assert executed_filters == 8, executed_filters
psql("ADMIN", "ALTER ROLE framework_tenant_shared RESET log_statement")
assert app(alice,"polymorphic-graph",1)=="303 document/11"
assert app(alice,"polymorphic-graph",2)=="303 folder/20"
assert app(bob,"polymorphic-graph",1)==absent
assert app(alice,"pivot-graph",1)=="303 1:11/100"
assert app(alice,"pivot-graph",2)=="303 1:22/200"
psql("MIGRATION","ALTER TABLE test_scoped_assignments NO FORCE ROW LEVEL SECURITY")
assert app(alice,"pivot-graph",1)==absent
psql("MIGRATION","ALTER TABLE test_scoped_assignments FORCE ROW LEVEL SECURITY")
assert app(alice,"graph",1)=="303 11/10,12/10"
assert app(alice,"graph",2)=="303 21/20,22/20"
two_accounts=dict(alice,FW_OTHER_SESSION=bob["FW_FIXTURE_SESSION"],FW_OTHER_CSRF=bob["FW_FIXTURE_CSRF"])
assert app(two_accounts,"actor-key",2)=="303 held\n303 Database value does not match its declared type or bound"
assert app(bob,"graph",1)==absent
assert app(alice,"cross-graph",1)=="303 Database value does not match its declared type or bound"
psql("MIGRATION","ALTER TABLE test_scoped_documents NO FORCE ROW LEVEL SECURITY")
assert app(alice,"graph",1)==absent
assert app(alice,"filter-graph",1)==absent
assert app(alice,"threshold-graph",1)==absent
psql("MIGRATION","ALTER TABLE test_scoped_documents FORCE ROW LEVEL SECURITY")
print("Verified nested relations for colliding tenant-local identifiers, materialized key provenance and forced RLS on both endpoints")
def document_values():
    return psql("ADMIN", "SELECT n FROM test_scoped_documents ORDER BY tenant_id,local_id").splitlines()

before = ["11","12","21","22","23"]
changed = ["11","12","21","55","23"]
ddl_first(bob, "bulk-pivot", "2", "11", "22", "55")
assert document_values() == before
assert app(alice,"bulk-pivot",2,"11","22","55") == absent
assert app(bob,"bulk-pivot",1,"10","11","55") == absent
assert app(alice,"bulk-direct",1,"10,12","11","55") == absent
assert app(bob,"bulk-pivot",2,"10,11","22","55") == absent
assert document_values() == before
assert app(bob,"bulk-pivot",2,"11","22","55") == "303 changed 1"
assert app(bob,"bulk-pivot",2,"11","22","55") == "303 already 1"
assert document_values() == changed
assert app(bob,"bulk-direct",2,"11","55","22") == "303 changed 1"
refused_keys = "303 held\n303 Database value does not match its declared type or bound"
assert app(two_accounts,"bulk-actor",2,"10","11","55") == refused_keys
assert app(alice,"bulk-tenant",2,"10","11","55") == refused_keys
assert app(alice,"bulk-derived",1,"10","11","55") == "303 held\n303 Database constraint conflict"
assert document_values() == before
psql("ADMIN", "UPDATE test_scoped_documents SET n=11 WHERE tenant_id=1 AND local_id=11")
assert app(alice,"bulk-derived",1,"10","11","55") == "303 held\n303 changed 2"
assert document_values() == ["55","55","21","22","23"]
psql("ADMIN", "UPDATE test_scoped_documents SET n=local_id+1 WHERE tenant_id=1")
for table in ["test_scoped_folders","test_scoped_documents","test_scoped_assignments"]:
    psql("MIGRATION", f"ALTER TABLE {table} NO FORCE ROW LEVEL SECURITY")
    assert app(alice,"bulk-pivot",1,"10","11","44") == absent
    psql("MIGRATION", f"ALTER TABLE {table} FORCE ROW LEVEL SECURITY")
assert document_values() == before
print("Verified change grants on pivot and child updates, mixed keys and memberships, repeat outcomes, "
      "actor and tenant provenance, and authorization on every joined layout")
psql("ADMIN","INSERT INTO test_shared_soft_notes(tenant_id,local_id,n) VALUES (1,10,11),(2,10,22)")
assert app(alice,"scoped-read-project",1)=="303 10/11"
assert app(bob,"scoped-read-project",1)==absent
assert app(bob,"scoped-read-project",2)=="303 none"
assert app(alice,"scoped-read-refine",1)=="303 none"
psql("MIGRATION", """
 CREATE FUNCTION public.test_tenant_jsonb_fixture() RETURNS trigger
 LANGUAGE plpgsql SET search_path=pg_catalog AS $$
 BEGIN
   IF NEW.payload ? 'tamper' THEN NEW.payload := '{"altered":true}';
   ELSIF NEW.payload ? 'tamper-other' THEN NEW.n := NEW.n+1;
   ELSIF NEW.payload ? 'score' THEN NEW.payload := '{"score":1.5}';
   END IF;
   RETURN NEW;
 END $$;
 CREATE TRIGGER jsonb_fixture BEFORE UPDATE ON test_shared_soft_notes
 FOR EACH ROW EXECUTE FUNCTION public.test_tenant_jsonb_fixture();
""")
assert app(alice,"jsonb-replace",1)=='303 SQL NULL\n303 {"score": 1.5}'
assert app(alice,"jsonb-tamper",1)=='303 {"score": 1.5}\n303 Database constraint conflict'
assert app(alice,"jsonb-read",1)=='303 {"score": 1.5}'
assert app(bob,"jsonb-read",1)==absent
assert app(bob,"jsonb-read",2)=="303 SQL NULL"
assert psql("ADMIN","SELECT fw_revision FROM test_shared_soft_notes WHERE tenant_id=1")=="2"
assert app(alice,"jsonb-tamper-other",1)=='303 {"score": 1.5}\n303 Database constraint conflict'
assert app(two_accounts,"jsonb-actor",2)=="303 SQL NULL\n303 Database value does not match its declared type or bound"
assert app(alice,"jsonb-tenant",2)=="303 SQL NULL\n303 Database value does not match its declared type or bound"
assert app(alice,"jsonb-pair",2)=="303 SQL NULL\n"+absent
assert psql("ADMIN","SELECT n,fw_revision FROM test_shared_soft_notes WHERE tenant_id=1")=="11|2"
assert app(alice,"jsonb-pair",1)=='303 {"score": 1.5}\n303 12/{"pair": true}'
assert psql("ADMIN","SELECT n,payload FROM test_shared_soft_notes WHERE tenant_id=1")=='12|{"pair": true}'
assert psql("ADMIN","SELECT n FROM test_shared_soft_notes WHERE tenant_id=2")=="22"
psql("ADMIN","UPDATE test_shared_soft_notes SET n=11 WHERE tenant_id=1")
print("Verified versioned multi-field receipts, JSONB equality and mismatch rollback under independent account/tenant scope.")
assert app(alice,"soft-delete",1)=="303 held 11\n303 soft-deleted"
assert app(alice,"soft-default",1)=="303 none"
assert app(alice,"scoped-read-project",1)=="303 none"
assert app(alice,"scoped-read-deleted",1)=="303 11"
assert app(bob,"scoped-read-deleted",1)==absent
print("Verified model default and explicit projections under real shared-account and tombstone authorization.")
assert app(alice,"soft-default",2)=="303 held 22"
assert app(alice,"soft-only",1)=="303 held 11"
assert app(bob,"soft-only",1)==absent
assert app(alice,"soft-force",1)=="303 held 11\n303 Database operation failed"
assert app(alice,"soft-restore",1)=="303 held 11\n303 restored"
assert app(bob,"soft-delete",2)=="303 held 22\n303 soft-deleted"
assert app(two_accounts,"soft-actor",2).endswith("303 Database value does not match its declared type or bound")
assert app(alice,"soft-tenant",2).endswith("303 Database value does not match its declared type or bound")
psql("MIGRATION","GRANT DELETE ON test_shared_soft_notes TO framework_tenant_shared")
assert app(bob,"soft-force",2)=="303 held 22\n303 purged"
assert app(bob,"soft-only",2)=="303 none"
assert app(alice,"soft-default",1)=="303 held 11"
print("Verified tenant tombstone visibility, actor and tenant isolation, authorized restore and explicit physical deletion grant.")
assert app(alice,"versioned-create-delete",1) == "303 created/deleted"
assert app(alice,"versioned-create-delete",2) == absent
assert app(bob,"versioned-read",1) == absent
assert app(alice,"versioned-update",2) == "303 held\n" + absent
assert app(two_accounts,"versioned-actor",2) == refused_keys
assert app(alice,"versioned-tenant",2) == refused_keys
assert app(alice,"versioned-bad-hook",1)=="303 held\n303 Invalid database configuration"
assert document_values()==before
assert app(alice,"versioned-update",1) == "303 held\n303 changed"
assert document_values() == ["1234","12","21","22","23"]
with process([fixture,"versioned-wait","1"],alice) as child:
    assert line(child)=="303 held"
    assert app(alice,"bulk-direct",1,"10","1234","11")=="303 changed 1"
    send(child,"CONTINUE")
    assert line(child)=="303 Database constraint conflict"
assert document_values() == before
psql("MIGRATION","ALTER TABLE test_scoped_documents NO FORCE ROW LEVEL SECURITY")
assert app(alice,"versioned-read",1)==absent
psql("MIGRATION","ALTER TABLE test_scoped_documents FORCE ROW LEVEL SECURITY")
print("Verified model lifecycle operations through distinct read/change grants, tenant-local IDs, actor-bound snapshots, "
      "membership, forced policies and stale revisions following a guarded relationship write")
observed = app(alice,"read",1)
assert observed == "303 10", observed
assert app(alice,"reuse",1)=="303 10\n303 20\n303 10"
assert app(bob,"reuse",1)==absent+"\n303 20\n"+absent
assert app(alice,"related-same",1)=="303 10"
assert app(alice,"related-same",2)=="303 20"
assert app(bob,"related-same",1)==absent
assert app(alice,"related-cross",1)=="303 Invalid database configuration"
assert app(alice,"join-same",1)=="303 10:10"
assert app(alice,"join-same",2)=="303 20:20"
assert app(bob,"join-same",1)==absent
assert app(alice,"join-cross",1)=="303 Invalid database configuration"
assert app(alice,"union-same",1)=="303 10,10"
assert app(alice,"union-same",2)=="303 20,20"
assert app(bob,"union-same",1)==absent
assert app(alice,"union-cross",1)=="303 Invalid database configuration"
print("Verified same-table UNION and cross-table refusal under a verified account tenant grant.")
assert app(alice,"aggregate",1)=="303 1 true"
assert app(alice,"aggregate",2)=="303 0 false"
assert app(bob,"aggregate",1)==absent
assert app(alice,"maximum",1)=="303 10"
assert app(alice,"maximum",2)=="303 20"
assert app(bob,"maximum",1)==absent
assert app(alice,"value-groups",1)=="303 10/1"
assert app(alice,"value-groups",2)=="303 20/1"
assert app(bob,"value-groups",1)==absent
# The row in tenant 1 matches the second arm, but the read grant is for tenant 2.
assert app(alice,"either-count",2)=="303 1 1"
assert app(bob,"either-count",1)==absent
assert app(alice,"decimal-aggregates",2)=="303 20 20"
assert app(bob,"decimal-aggregates",1)==absent
assert app(alice,"wrong-decimal-aggregate",1)=="303 Invalid database configuration"
assert app(alice,"wrong-aggregate",1)=="303 Invalid database configuration"
assert app(alice,"wrong-table",1)=="303 Invalid database configuration"
assert app(alice,"change",2)==absent
assert app(bob,"change",1)==absent
assert app(bob,"change",2)=="303 1"
assert app(alice,"batch-insert",2)==absent
assert app(bob,"batch-insert",1)==absent
assert app(alice,"swapped-batch",1)=="303 Invalid database configuration"
assert app(alice,"batch-insert",1)=="303 2"
assert psql("ADMIN","SELECT array_agg(tenant_id ORDER BY n) FROM test_shared_notes WHERE n IN (601,602)")=="{1,1}"
psql("ADMIN","DELETE FROM test_shared_notes WHERE n IN (601,602)")
assert app(alice,"upsert-first",2)==absent
assert app(alice,"upsert-forged",1)=="303 Invalid database configuration"
assert app(bob,"upsert-first",1)==absent
assert app(alice,"upsert-first",1)=="303 1"
assert app(bob,"upsert-first",2)=="303 1"
assert app(alice,"upsert-mixed",1)=="303 2"
assert app(bob,"upsert-mixed",2)=="303 2"
assert app(alice,"search",1,"shared")=="303 201"
assert app(bob,"search",2,"shared")=="303 202"
assert app(alice,"search",2,"shared")=="303 202"  # Read-only member of tenant two.
assert app(bob,"search",1,"shared")==absent
assert psql("ADMIN","SELECT tenant_id,note_key,n FROM test_shared_upsert ORDER BY tenant_id,note_key") == (
    "1|fresh|301\n1|shared|201\n2|fresh|302\n2|shared|202")
psql("ADMIN", """INSERT INTO test_scoped_documents(tenant_id,local_id,n,folder_id)
                   VALUES (1,120,10,NULL),(1,121,11,NULL),(2,120,20,NULL),(2,121,21,NULL),(2,122,22,NULL)""")
assert app(alice,"batch-update",2,"120,121")==absent
assert app(bob,"batch-delete",1,"120,121")==absent
assert app(alice,"batch-update",1,"120,122")=="303 Database constraint conflict"
assert app(alice,"batch-delete",1,"120,122")=="303 Database constraint conflict"
assert app(alice,"batch-update",1,"120,121")=="303 2"
assert psql("ADMIN","SELECT tenant_id,local_id,n FROM test_scoped_documents WHERE local_id>=120 ORDER BY tenant_id,local_id") == (
    "1|120|900\n1|121|900\n2|120|20\n2|121|21\n2|122|22")
assert app(alice,"batch-delete",1,"120,121")=="303 2"
assert psql("ADMIN","SELECT count(*) FROM test_scoped_documents WHERE local_id>=120 AND tenant_id=2")=="3"
psql("ADMIN","DELETE FROM test_scoped_documents WHERE local_id>=120")
assert app(alice,"abort",1)=="303 Database constraint conflict"
observed = app(alice,"read",1)
assert observed == "303 10", observed
assert app(alice,"bad-csrf",1)=="403 no-grant"
assert app(dict(alice,FW_FIXTURE_SESSION=bob["FW_FIXTURE_SESSION"]),"read",1)=="403 no-grant"
print("Two live verified accounts, mixed memberships, read/change grants, request scope, rollback and pooled reuse passed")

with process([fixture,"hold","1"],alice) as held, ThreadPoolExecutor(max_workers=1) as worker:
    assert line(held)=="READY"
    revoke=worker.submit(psql,"MIGRATION","DELETE FROM fw_shared.members WHERE account_id=1 AND tenant_id=1")
    deadline=time.monotonic()+3
    while psql("ADMIN","SELECT EXISTS(SELECT FROM pg_stat_activity WHERE query LIKE 'DELETE FROM fw_shared.members%' AND cardinality(pg_blocking_pids(pid))>0)")!="t":
        assert time.monotonic()<deadline
    send(held,"CONTINUE")
    assert line(held)=="303 1"
    revoke.result(timeout=3)
assert app(alice,"read",1)==absent
with process([fixture,"park-issuer","2"],alice) as warm:
    assert line(warm)=="303 88"
    psql("ADMIN",f"ALTER ROLE {issuer} NOLOGIN")
    send(warm,"CONTINUE")
    assert line(warm)=="303 Database role has excessive privileges"
psql("ADMIN",f"ALTER ROLE {issuer} LOGIN")
assert app(alice,"read",2)=="303 88"
other_db="shared_other"
owner="framework_migrator"
psql("ADMIN",f"CREATE DATABASE {other_db} OWNER {owner}")
other_uri="postgresql:///?"+urlencode(dict(host=socket,user=owner,dbname=other_db))
subprocess.run([schema,"migrate"],check=True,timeout=30,env=dict(os.environ,FRAMEWORK_TEST_MIGRATION_URI=other_uri))
sql(owner,subprocess.check_output([schema,"grants"],text=True),other_db)
other_instance=sql(owner,"SELECT instance FROM fw_shared.deployment",other_db)
assert app(dict(alice,FW_SHARED_ISSUER=uri(issuer,"shared_other")),"bind",1)=="Invalid database configuration"
print("Concurrent membership revocation serialized with the data commit; warm issuer deprovision and independent DB binding refused")

instance=psql("MIGRATION","SELECT instance FROM fw_shared.deployment")
def issue(target, change=False):
    pid,tx=target
    return int(sql(issuer,f"SELECT fw_shared.issue('{instance}',{pid},'{tx}',2,2,{str(change).lower()})"))
with ExitStack() as stack:
    backends=[]
    for _ in range(17):
        child=stack.enter_context(process(sql_args(data),dict(os.environ,PGPASSWORD=passwords[data])))
        send(child,"BEGIN; SELECT pg_backend_pid()||','||pg_current_xact_id()::text;")
        backends.append((child,tuple(map(int,line(child).split(",")))))
    pid,tx=backends[0][1]
    assert instance!=other_instance
    for instance_id in [instance,other_instance]:
        assert sql(issuer,f"SELECT fw_shared.issue('{instance_id}',{pid},'{tx}',2,2,true)",other_db)=="-1"
    with ThreadPoolExecutor(max_workers=4) as threads:
        slots=list(threads.map(issue,[target for _,target in backends[:16]]))
    assert sorted(slots)==list(range(1,17)), slots
    assert issue(backends[16][1])==0
    current=backends[0][0]
    send(current,"SELECT count(*) FROM test_shared_notes;")
    assert line(current)=="1"
    send(current,"SELECT n FROM test_shared_labels;")
    assert line(current)=="102"
    send(current,"WITH changed AS (UPDATE test_shared_notes SET n=99 RETURNING n) SELECT count(*) FROM changed;")
    assert line(current)=="0"
    other=backends[16][0]
    send(other,"SELECT count(*) FROM test_shared_notes;")
    assert line(other)=="0"
    send(current,"ROLLBACK; SELECT count(*) FROM test_shared_notes;")
    assert line(current)=="0"
    assert issue(backends[0][1]) == -1
    assert issue(backends[16][1],True)==slots[0]
    send(other,"WITH changed AS (UPDATE test_shared_notes SET n=99 RETURNING n) SELECT count(*) FROM changed;")
    assert line(other)=="1"
    send(other,"ROLLBACK; SELECT count(*) FROM test_shared_notes;")
    assert line(other)=="0"
assert psql("MIGRATION","SELECT count(*) FROM fw_shared.slots")=="16"
assert app(bob,"read",2)=="303 88"
print("Sixteen concurrent live transaction proofs, full capacity, safe slot reuse, backend isolation and database-enforced read-only mode passed")

# A deferred owner-only fixture fault is delivered at issuer COMMIT. The sequence
# counts attempts independently of rollback. No business callback may execute.
psql("MIGRATION", """CREATE SEQUENCE fw_shared.commit_attempts;
    CREATE FUNCTION fw_shared.deferred_failure() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $$
    BEGIN PERFORM nextval('fw_shared.commit_attempts'); RAISE EXCEPTION 'owned commit control'; END $$;
    CREATE CONSTRAINT TRIGGER issuer_commit AFTER UPDATE ON fw_shared.slots DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fw_shared.deferred_failure()""")
psql("ADMIN","UPDATE test_shared_notes SET n=54 WHERE tenant_id=2")
assert app(bob,"change",2)=="303 Commit outcome is unknown; reconcile before retrying"
assert psql("MIGRATION","SELECT last_value,is_called FROM fw_shared.commit_attempts")=="1|t"
assert psql("ADMIN","SELECT n FROM test_shared_notes WHERE tenant_id=2")=="54"
psql("MIGRATION","DROP TRIGGER issuer_commit ON fw_shared.slots")
assert app(bob,"change",2)=="303 1"
psql("MIGRATION",f"GRANT UPDATE (account_id) ON fw_sessions TO {data}")
assert app(bob,"change",2)=="303 Database role has excessive privileges"
psql("MIGRATION",f"REVOKE UPDATE (account_id) ON fw_sessions FROM {data}")
assert app(bob,"read",2)=="303 88"
print("Issuer COMMIT error stopped the data operation after one attempt; fresh authorization recovered")

with process([fixture,"cursor-park","2"],cursor_settings(alice,alice_cursor)) as grant:
    assert line(grant)=="READY"
    psql("MIGRATION","DELETE FROM fw_sessions WHERE account_id=1; UPDATE fw_session_gate SET physical=(SELECT count(*) FROM fw_sessions)")
    send(grant,"CONTINUE")
    assert line(grant)==absent
print("Session removed after browser preflight was denied before membership data access")

psql("ADMIN", "INSERT INTO test_shared_notes(tenant_id,n) VALUES (2,89)")
issuer_cursor = cursor(bob).split()[2]
assert cursor(bob, issuer_cursor) == "303 89 last"
_, last_row, issuer_previous, no_next = cursor(bob, issuer_cursor, FW_CURSOR_WINDOW="1").split()
assert last_row == "89" and issuer_previous != "none" and no_next == "none"
assert cursor(bob, issuer_previous, FW_CURSOR_WINDOW="1").startswith("303 88 none ")
psql("ADMIN",f"ALTER ROLE {issuer} RENAME TO framework_retired_tenant_issuer; "
             f"CREATE ROLE {issuer} LOGIN PASSWORD '{passwords[issuer]}'; GRANT CONNECT ON DATABASE {db} TO {issuer}")
psql("MIGRATION",subprocess.check_output([schema,"grants"],text=True,timeout=5))
assert app(bob,"read",2)=="303 Database role has excessive privileges"
assert psql("MIGRATION","SELECT issuer_role='framework_retired_tenant_issuer'::regrole FROM fw_shared.deployment")=="t"
print("Reprovisioned login with the same name and grants could not reuse its predecessor's issuer identity")

assert cursor(bob, issuer_cursor) == "303 Database role has excessive privileges"
psql("MIGRATION", f"UPDATE fw_shared.deployment SET issuer_role='{issuer}'::regrole")
assert cursor(bob, issuer_cursor) == "303 invalid cursor"
assert cursor(bob, issuer_previous, FW_CURSOR_WINDOW="1") == "303 invalid cursor"
replacement_cursor = cursor(bob).split()[2]
assert cursor(bob, replacement_cursor) == "303 89 last"
print("Regranted replacement issuer could only resume cursors issued under its own role identity")

psql("ADMIN", f"ALTER ROLE {data} RENAME TO framework_retired_tenant_shared; "
              f"CREATE ROLE {data} LOGIN PASSWORD '{passwords[data]}'; GRANT CONNECT ON DATABASE {db} TO {data}")
psql("MIGRATION", subprocess.check_output([schema,"grants"],text=True,timeout=5))
assert cursor(bob, replacement_cursor) == "303 Database role has excessive privileges"
psql("MIGRATION", f"UPDATE fw_shared.deployment SET data_role='{data}'::regrole")
assert cursor(bob, replacement_cursor) == "303 invalid cursor"
data_cursor = cursor(bob).split()[2]
assert cursor(bob, data_cursor) == "303 89 last"
psql("MIGRATION", "UPDATE fw_shared.deployment SET instance=pg_catalog.gen_random_uuid()")
assert cursor(bob, data_cursor) == "303 invalid cursor"
print("Verified data role replacement and deployment changes invalidate existing cursors")
