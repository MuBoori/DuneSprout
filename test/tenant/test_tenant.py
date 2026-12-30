"""Verify typed tenant operations, forced policies and grant changes in an owned cluster."""
from contextlib import contextmanager
import json
import os
from pathlib import Path
import select
import secrets
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
demo, fixture = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
passwords = {}


def cli(*args):
    result = json.loads(subprocess.check_output([demo, *args, "--json"], timeout=20))
    assert result["ok"], result
    return result["data"]

def generated(*args):
    return subprocess.check_output([fixture, *args], text=True, timeout=5)

def as_role(role, statement, error=None):
    result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
          "-v", "VERBOSITY=sqlstate", "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-d", "framework_test",
          "-U", role], input=statement, text=True, capture_output=True, timeout=10,
                        env=dict(os.environ,PGPASSWORD=passwords.get(role,"")))
    if error:
        assert result.returncode and error in result.stderr, (result.returncode, result.stderr)
    else:
        assert result.returncode == 0, result.stderr
    return result.stdout.strip()

def line(proc):
    assert select.select([proc.stdout], [], [], 7)[0], "fixture did not respond"
    response = proc.stdout.readline().rstrip("\n")
    if not response and proc.poll() is not None:
        raise AssertionError(proc.stderr.read())
    return response

def send(proc, message):
    proc.stdin.write(message+"\n")
    proc.stdin.flush()

def command(proc, message):
    send(proc, message)
    return line(proc)

def tenant_uri(role):
    return "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                               dbname="framework_test",user=role,password=passwords[role]))

@contextmanager
def client(role, tenant):
    with subprocess.Popen([fixture, "serve", role, str(tenant)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True, env=dict(os.environ,TENANT_FIXTURE_URI=tenant_uri(role))) as proc:
        try:
            assert line(proc) == "ready"
            yield proc
            send(proc, "quit")
            assert proc.wait(timeout=5) == 0, proc.stderr.read()
        finally:
            if proc.poll() is None:
                proc.kill()

@contextmanager
def provisioner():
    with subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_MIGRATION_URI"]], text=True, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()

def waiting(role):
    deadline = time.monotonic()+2
    while psql("ADMIN", f"""SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='{role}'
            AND wait_event_type='Lock' AND cardinality(pg_blocking_pids(pid))>0)""") != "t":
        assert time.monotonic() < deadline, f"{role} did not wait on its conflicting lock"

alpha, beta, unmapped = "tenant_alpha", "tenant_beta", "tenant_unmapped"

def new_role(role):
    passwords[role] = secrets.token_hex(32)
    psql("ADMIN", f"SET password_encryption='scram-sha-256'; CREATE ROLE {role} LOGIN PASSWORD '{passwords[role]}'; "
                  f"GRANT CONNECT ON DATABASE framework_test TO {role}")
    psql("MIGRATION", generated("grants",role))

generated("declarations")
before = cli("migrate","--pretend")
pending = [row["version"] for row in before if row["version"] >= "20261204050000"]
assert pending[0] == "20261204050000"
generated("migrate-prior")
for row in cli("migrate:status"):
    assert row["state"] == ("pending" if row["version"] in pending else "applied")
assert [row["version"] for row in cli("migrate")] == pending
assert cli("migrate") == []
psql("MIGRATION",generated("extra"))
psql("MIGRATION", """CREATE TABLE tenant_partitioned_notes(id bigint NOT NULL,
    tenant_id bigint NOT NULL REFERENCES fw_tenants(id), body text NOT NULL)
    PARTITION BY LIST (tenant_id);
    CREATE TABLE tenant_partitioned_notes_a PARTITION OF tenant_partitioned_notes FOR VALUES IN (1);
    CREATE TABLE tenant_partitioned_notes_b PARTITION OF tenant_partitioned_notes FOR VALUES IN (2)""")
psql("MIGRATION",generated("partition-protect"))
peer = "tenant_peer"
for actor in (alpha,beta,unmapped,peer):
    new_role(actor)
# The disposable harness keeps its administrative roles on its private socket.
# Tenant logins additionally authenticate to PostgreSQL using per-role ephemeral secrets.
hba = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent/"data"/"pg_hba.conf"
hba.write_text("local framework_test tenant_alpha,tenant_beta,tenant_unmapped,tenant_old,tenant_peer scram-sha-256\n"+hba.read_text())
assert psql("ADMIN","SELECT pg_reload_conf()") == "t"
deadline = time.monotonic()+3
while True:
    wrong = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"],"-XqAtw","-h",os.environ["FRAMEWORK_TEST_SOCKET"],
        "-d","framework_test","-U",beta,"-c","SELECT 1"], env=dict(os.environ, PGPASSWORD=passwords[alpha]),
        capture_output=True, text=True, timeout=4)
    if wrong.returncode:
        assert "password authentication failed" in wrong.stderr
        break
    assert time.monotonic() < deadline, "tenant login still accepted a different credential"
psql("MIGRATION", """INSERT INTO fw_tenants DEFAULT VALUES; INSERT INTO fw_tenants DEFAULT VALUES;
    INSERT INTO fw_tenant_bindings(login_name, login_oid, tenant_id,active,lock_slot)
    SELECT rolname,oid::bigint,CASE rolname WHEN 'tenant_beta' THEN 2 ELSE 1 END,true,0
    FROM pg_roles WHERE rolname IN ('tenant_alpha','tenant_beta','tenant_peer')""")
psql("ADMIN", """INSERT INTO tenant_partitioned_notes VALUES
    (5,1,'one-five'),(6,1,'one-six'),(5,2,'two-five'),(7,2,'two-seven')""")

for relation in ("demo_tenant_notes","tenant_attachments"):
    assert psql("ADMIN", f"""SELECT c.relrowsecurity AND c.relforcerowsecurity AND NOT p.polpermissive
        AND p.polcmd='*' AND p.polroles=ARRAY[0::oid] FROM pg_class c JOIN pg_policy p ON p.polrelid=c.oid
        WHERE c.oid='public.{relation}'::regclass AND p.polname='fw_tenant_boundary_v1'""") == "t"
    for role in (alpha,beta):
        assert psql("ADMIN",f"""SELECT has_table_privilege('{role}','{relation}','TRUNCATE,REFERENCES,TRIGGER')
              OR has_column_privilege('{role}','{relation}','tenant_id','UPDATE')
              OR has_column_privilege('{role}','{relation}','id','INSERT,UPDATE')""") == "f"
for column in ("login_name","login_oid","tenant_id","active","id"):
    assert psql("ADMIN",f"SELECT has_column_privilege('tenant_alpha','fw_tenant_bindings','{column}','UPDATE')") == "f"
assert psql("ADMIN","SELECT has_column_privilege('tenant_alpha','fw_tenant_bindings','lock_slot','UPDATE')") == "t"
as_role(alpha,"UPDATE fw_tenant_bindings SET lock_slot=1 WHERE login_name='tenant_alpha'","42501")
for role in (alpha,beta,unmapped):
    as_role(role, "SELECT id FROM fw_tenants", "42501")
    as_role(role, "UPDATE fw_tenant_bindings SET active=false", "42501")
    as_role(role, "TRUNCATE demo_tenant_notes", "42501")

with client(alpha,1) as a, client(beta,2) as b, client(unmapped,1) as unknown, client(alpha,2) as mismatch:
    assert command(a,"login-mismatch") == command(a,"generic-pool") == "invalid"
    assert command(unknown,"list") == command(mismatch,"list") == "unsafe"
    psql("MIGRATION", "REVOKE DELETE ON public.demo_tenant_notes FROM tenant_alpha")
    assert psql("ADMIN", """SELECT NOT has_table_privilege('tenant_alpha','public.demo_tenant_notes',
        'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') AND
        has_column_privilege('tenant_alpha','public.demo_tenant_notes','id','SELECT')""") == "t"
    # Stop before the first repository read, or after an enlisted callback has
    # returned while its outer unit remains open. Owner DDL waits for either.
    for hold, outcome in [("hold-definition", "read"), ("hold-enlisted-definition", "conflict")]:
        assert command(a, hold) == "authorized"
        with provisioner() as owner:
            send(owner, "BEGIN; ALTER TABLE public.demo_tenant_notes ADD COLUMN ddl_probe integer; ROLLBACK;")
            owner.stdin.close()
            waiting("framework_migrator")
            assert command(a, "finish") == outcome
            assert owner.wait(timeout=4) == 0, owner.stderr.read()
    # If DDL is first, the post-lock authorization must see the committed
    # catalog. This callback only reports whether it was admitted.
    with provisioner() as owner:
        send(owner, "BEGIN; ALTER POLICY fw_tenant_boundary_v1 ON public.demo_tenant_notes RENAME TO ddl_probe;")
        send(owner, r"\echo held")
        assert line(owner) == "held"
        send(a, "admit-only")
        waiting(alpha)
        send(owner, "COMMIT;")
        owner.stdin.close()
        assert owner.wait(timeout=4) == 0, owner.stderr.read()
        assert line(a) == "unsafe"
    psql("MIGRATION", "ALTER POLICY ddl_probe ON public.demo_tenant_notes RENAME TO fw_tenant_boundary_v1")
    assert command(a, "admit-only") == "admitted"
    psql("MIGRATION", "GRANT DELETE ON public.demo_tenant_notes TO tenant_alpha")
    print("Verified primary tenant relation locks before business reads, through outer rollback, and after waiting DDL.")
    assert command(a,"partition-delete ordinary-layout 5") == "unsafe"
    assert command(a,"partition-delete ordinary-batch 5") == "invalid"
    assert command(a,"partition-update 5,7 foreign") == "conflict"
    assert command(a,"partition-update 5,6 complete") == "2"
    assert command(b,"partition-delete partitioned 5") == "1"
    assert psql("ADMIN","SELECT tenant_id,id,body FROM tenant_partitioned_notes ORDER BY tenant_id,id") == (
        "1|5|complete\n1|6|complete\n2|7|two-seven")
    as_role(alpha,"SELECT count(*) FROM tenant_partitioned_notes_a","42501")
    assert command(a,"create shared first") == "1,shared,first"
    assert command(b,"create shared second") == "2,shared,second"
    assert command(a,"list") == "rows 1,shared,first"
    assert command(a,"page") == "1" and command(b,"page") == "2"
    assert command(a,"offset") == "1/1" and command(b,"offset") == "1/2"
    assert command(a,"cross-offset") == "rollback_only"
    assert command(a,"cross-page") == "rollback_only"
    assert command(b,"list") == "rows 2,shared,second"
    assert command(a,"find 2") == command(b,"find 1") == "none"
    assert command(a,"batch-update 1,2 foreign") == "conflict"
    assert command(a,"batch-delete id 1,2") == "conflict"
    assert command(a,"batch-delete tenant 1") == "invalid"
    assert command(a,"find 1") == "1,shared,first"
    assert command(b,"find 2") == "2,shared,second"
    extra_a = command(a,"create bounded-a initial").split(",")[0]
    extra_b = command(a,"create bounded-b initial").split(",")[0]
    assert command(a,f"batch-update {extra_a},{extra_b} changed") == "2"
    assert command(a,f"find {extra_a}") == f"{extra_a},bounded-a,changed"
    assert command(a,f"find {extra_b}") == f"{extra_b},bounded-b,changed"
    assert command(a,f"batch-delete id {extra_a},{extra_b}") == "2"
    assert command(a,f"find {extra_a}") == command(a,f"find {extra_b}") == "none"
    assert command(a,"upsert unscoped no no") == "invalid"
    psql("MIGRATION", """CREATE UNIQUE INDEX tenant_upsert_extra ON demo_tenant_notes(tenant_id,body);
                         GRANT UPDATE(note_key) ON demo_tenant_notes TO tenant_alpha""")
    assert command(a,"upsert over-granted first fresh") == "invalid"
    assert command(a,"batch-update-forbidden 1 new-key") == "invalid"
    psql("MIGRATION", """REVOKE UPDATE(note_key) ON demo_tenant_notes FROM tenant_alpha;
                         DROP INDEX tenant_upsert_extra""")
    assert command(mismatch,"upsert scoped no no") == "unsafe"
    assert command(a,"upsert scoped alice new-a") == "2"
    assert command(b,"upsert scoped bob new-b") == "2"
    assert psql("ADMIN","SELECT tenant_id,note_key,body FROM demo_tenant_notes ORDER BY tenant_id,note_key") == (
        "1|shared|alice\n1|upsert-fresh|new-a\n2|shared|bob\n2|upsert-fresh|new-b")
    psql("ADMIN", """DELETE FROM demo_tenant_notes WHERE note_key='upsert-fresh';
                    UPDATE demo_tenant_notes SET body=CASE tenant_id WHEN 1 THEN 'first' ELSE 'second' END""")
    assert command(a,"update 2 foreign") == command(b,"remove 1") == "false"
    assert command(a,"update 1 local") == "true"
    assert command(a,"cross 1") == "rollback_only"
    assert command(a,"escape") == command(a,"sibling") == "closed"
    assert command(a,"find 1") == "1,shared,local"
    assert command(b,"find 2") == "2,shared,second"
    # Direct SQL establishes the database boundary independently of repository predicates.
    assert as_role(alpha,"SELECT count(*) FROM demo_tenant_notes") == "1"
    assert as_role(unmapped,"SELECT count(*) FROM demo_tenant_notes") == "0"
    assert as_role(alpha,"UPDATE demo_tenant_notes SET body='x' WHERE id=2 RETURNING id") == ""
    as_role(alpha, "INSERT INTO demo_tenant_notes(tenant_id,note_key,body) VALUES(2,'no','no')","42501")
    as_role(alpha, "UPDATE demo_tenant_notes SET tenant_id=2 WHERE id=1","42501")
    assert command(a,"attach 1 own") == command(b,"attach 2 own") == "attached"
    assert command(a,"attach 2 other") == "conflict"
    assert command(a,"batch-layout-rollback") == "rollback_only"
    assert psql("ADMIN","SELECT count(*) FROM tenant_attachments WHERE label='layout-rollback'") == "0"
    assert command(a,"batch-layout") == "invalid"
    assert psql("ADMIN","SELECT count(*) FROM tenant_attachments WHERE label='layout-mismatch'") == "0"
    assert as_role(alpha,"SELECT count(*) FROM tenant_attachments") == "1"
    assert command(a,"lengths") == "5"
    assert command(b,"lengths") == "6"
    assert command(a,"related-same 1") == "1"
    assert command(a,"related-same 2") == ""
    assert command(b,"related-same 2") == "2"
    assert command(a,"related-cross 1") == "invalid"
    assert command(a,"join-same 1") == "1:1"
    # Both tenants have note_key=shared, but the right input must still enforce RLS.
    assert command(a,"join-same 2") == "1:-"
    assert command(b,"join-same 2") == "2:2"
    assert command(a,"join-cross 1") == "invalid"
    assert command(a,"union-same 1") == "1,1"
    assert command(a,"union-same 2") == ""
    assert command(b,"union-same 2") == "2,2"
    assert command(a,"union-cross 1") == "invalid"
    print("Verified same-table UNION and joins and cross-table refusal under a dedicated tenant role.")
    assert command(a,"attach-batch 1 2") == "conflict"
    assert psql("ADMIN","SELECT count(*) FROM tenant_attachments WHERE label LIKE 'batch-%'") == "0"
    assert command(b,"attach-batch 2 2") == "2"
    assert psql("ADMIN","SELECT array_agg(tenant_id ORDER BY label) FROM tenant_attachments WHERE label LIKE 'batch-%'") == "{2,2}"
    assert command(a,'attach-json 1 alpha-json {"owned":true,"score":1}') == "attached"
    assert command(b,'attach-json 2 beta-json {"owned":true,"score":2}') == "attached"
    assert command(a,"search json") == "alpha-json"
    assert command(b,"search json") == "beta-json"
    assert command(a,"search beta") == command(b,"search alpha") == ""
    assert command(mismatch,"search json") == "unsafe"
    assert command(a,'json {"owned":true}') == "alpha-json"
    assert command(b,'json {"owned":true}') == "beta-json"
    assert command(a,'json {"score":2}') == ""
    assert command(b,'json {"score":1}') == ""
    as_role(alpha,"INSERT INTO tenant_attachments(tenant_id,note_id,label) VALUES(1,1,'same')")
    as_role(beta,"INSERT INTO tenant_attachments(tenant_id,note_id,label) VALUES(2,2,'same')")
    as_role(alpha,"INSERT INTO tenant_attachments(tenant_id,note_id,label) VALUES(1,2,'other')","23503")
    # Explicit force applies to the table owner, which has no tenant binding.
    assert as_role("framework_migrator","SELECT count(*) FROM demo_tenant_notes") == "0"

    assert command(a,"hold 1 prior") == "holding"
    with provisioner() as owner:
        send(owner,"UPDATE fw_tenant_bindings SET active=false WHERE login_name='tenant_alpha';")
        owner.stdin.close()
        waiting("framework_migrator")
        assert command(a,"finish") == "1"
        assert owner.wait(timeout=4) == 0, owner.stderr.read()
    assert command(a,"list") == "unsafe"
    assert command(a,"page") == "unsafe"
    assert command(a,"offset") == "unsafe"
    assert as_role(alpha,"SELECT count(*) FROM demo_tenant_notes") == "0"
    assert psql("ADMIN","SELECT body FROM demo_tenant_notes WHERE id=1") == "prior"

    psql("MIGRATION","UPDATE fw_tenant_bindings SET active=true WHERE login_name='tenant_alpha'")
    with provisioner() as owner:
        send(owner,"BEGIN; UPDATE fw_tenant_bindings SET active=false WHERE login_name='tenant_alpha';")
        send(owner,r"\echo locked")
        assert line(owner) == "locked"
        send(a,"update 1 late")
        waiting(alpha)
        send(owner,"COMMIT;")
        owner.stdin.close()
        assert owner.wait(timeout=4) == 0
        assert line(a) == "unsafe"
    assert psql("ADMIN","SELECT body FROM demo_tenant_notes WHERE id=1") == "prior"
    assert command(b,"list") == "rows 2,shared,second"
    psql("MIGRATION","UPDATE fw_tenant_bindings SET active=true WHERE login_name='tenant_alpha'")
    psql("MIGRATION","GRANT TRUNCATE ON demo_tenant_notes TO tenant_alpha")
    assert command(a,"list") == "unsafe"
    psql("MIGRATION","REVOKE TRUNCATE ON demo_tenant_notes FROM tenant_alpha")
    psql("MIGRATION","GRANT UPDATE(tenant_id) ON demo_tenant_notes TO tenant_alpha")
    assert command(a,"list") == "unsafe"
    as_role(alpha,"UPDATE demo_tenant_notes SET tenant_id=2 WHERE id=1","42501")
    psql("MIGRATION","REVOKE UPDATE(tenant_id) ON demo_tenant_notes FROM tenant_alpha")
    psql("MIGRATION","CREATE POLICY another_permissive ON demo_tenant_notes USING (true) WITH CHECK (true)")
    assert as_role(alpha,"SELECT count(*) FROM demo_tenant_notes WHERE tenant_id=2") == "0"
    assert command(a,"find 1") == "1,shared,prior"
    for privilege, revoke, restore in (
        ("LOGIN", "ALTER ROLE tenant_alpha NOLOGIN", "ALTER ROLE tenant_alpha LOGIN"),
        ("CONNECT", "REVOKE CONNECT ON DATABASE framework_test FROM tenant_alpha",
         "GRANT CONNECT ON DATABASE framework_test TO tenant_alpha"),
    ):
        psql("ADMIN",revoke)
        assert command(a,"list") == "unsafe", privilege
        psql("ADMIN",restore)
        assert command(a,"find 1") == "1,shared,prior", privilege
    psql("ADMIN","CREATE ROLE tenant_operators; GRANT pg_monitor TO tenant_operators; GRANT tenant_operators TO tenant_alpha")
    assert command(a,"list") == "unsafe"
    psql("ADMIN","REVOKE tenant_operators FROM tenant_alpha")
    psql("ADMIN","CREATE ROLE tenant_privileged BYPASSRLS; GRANT tenant_privileged TO tenant_alpha")
    assert command(a,"list") == "unsafe"
    psql("ADMIN","REVOKE tenant_privileged FROM tenant_alpha")
    assert command(a,"list") == "rows 1,shared,prior"
    psql("MIGRATION","ALTER TABLE demo_tenant_notes NO FORCE ROW LEVEL SECURITY")
    assert command(a,"list") == "unsafe"
    psql("MIGRATION","ALTER TABLE demo_tenant_notes FORCE ROW LEVEL SECURITY")

as_role(alpha, "INSERT INTO demo_tenant_notes(tenant_id,note_key,body) VALUES(1,'cursor-test','second row')")
with subprocess.Popen([fixture, "cross-tenant-cursor"], text=True, stdin=subprocess.PIPE,
                      stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                      env=dict(os.environ, FIRST_TENANT_URI=tenant_uri(alpha), SECOND_TENANT_URI=tenant_uri(beta),
                               PEER_TENANT_URI=tenant_uri(peer))) as cross:
    try:
        assert line(cross) == "ready-to-revoke"
        psql("MIGRATION", "UPDATE fw_tenant_bindings SET active=false WHERE login_name='tenant_alpha'")
        send(cross, "revoked")
        assert cross.wait(timeout=8) == 0, cross.stderr.read()
        psql("MIGRATION", "UPDATE fw_tenant_bindings SET active=true WHERE login_name='tenant_alpha'")
    finally:
        if cross.poll() is None:
            cross.kill()
def portable_cursor(key, token="", *, navigation=False):
    mode = "portable-navigation" if navigation else "portable-cursor"
    return subprocess.check_output([fixture, mode, key], input=token+"\n",
        env=dict(os.environ, TENANT_FIXTURE_URI=tenant_uri(alpha)), text=True, timeout=10).strip()

with tempfile.TemporaryDirectory() as keydir:
    key = Path(keydir) / "cursor-key"
    key.write_bytes(secrets.token_bytes(32))
    key.chmod(0o600)
    predecessor = portable_cursor(key)
    assert portable_cursor(key, predecessor) == "last"
    predecessor_previous, no_next = portable_cursor(key, predecessor, navigation=True).split()
    assert predecessor_previous != "none" and no_next == "none"
    no_previous, restarted_next = portable_cursor(key, predecessor_previous, navigation=True).split()
    assert no_previous == "none" and restarted_next != "none"
    with client(alpha,1) as original:
        assert command(original,"find 1") == "1,shared,prior"
        psql("ADMIN","ALTER ROLE tenant_alpha RENAME TO tenant_old")
        assert command(original,"list") == "unsafe"
    passwords["tenant_old"] = passwords[alpha]
    with client("tenant_old",1) as renamed:
        assert command(renamed,"list") == "unsafe"
    assert as_role("tenant_old","SELECT count(*) FROM demo_tenant_notes") == "0"
    psql("ADMIN","DROP OWNED BY tenant_old; DROP ROLE tenant_old")
    new_role(alpha)
    with client(alpha,1) as replacement:
        assert command(replacement,"list") == "unsafe"
        assert as_role(alpha,"SELECT count(*) FROM demo_tenant_notes") == "0"
        assert portable_cursor(key, predecessor) == "unsafe"
        assert portable_cursor(key, predecessor_previous, navigation=True) == "unsafe"
        psql("MIGRATION","""UPDATE fw_tenant_bindings SET login_oid=(SELECT oid::bigint FROM pg_roles
                            WHERE rolname='tenant_alpha') WHERE login_name='tenant_alpha'""")
        assert command(replacement,"find 1") == "1,shared,prior"
        assert portable_cursor(key, predecessor) == "invalid"
        assert portable_cursor(key, predecessor_previous, navigation=True) == "invalid"
        replacement_cursor = portable_cursor(key)
        assert portable_cursor(key, replacement_cursor) == "last"
        # Delete an unreferenced own row through the normal repository entry point.
        row = command(replacement,"create removable temporary").split(",")[0]
        assert command(replacement,"remove "+row) == "true"
as_role(alpha, "DELETE FROM demo_tenant_notes WHERE note_key='cursor-test'")
assert psql("ADMIN","SELECT tenant_id,body FROM demo_tenant_notes ORDER BY tenant_id") == "1|prior\n2|second"
# Fenced writers use the same narrow control-file observation grant as the
# ordinary fenced unit. Tenant table and binding privileges stay unchanged.
psql("ADMIN", "GRANT EXECUTE ON FUNCTION pg_catalog.pg_control_system() TO tenant_alpha")
system, timeline = psql("ADMIN", "SELECT system_identifier,(pg_control_checkpoint()).timeline_id FROM pg_control_system()").split("|")
system = int(system) % (1 << 64)
with client(alpha, 1) as a, client(beta, 2) as b:
    assert command(a, "work-controls") == "ok"
    assert psql("ADMIN", "SELECT count(*) FROM demo_tenant_notes WHERE note_key IN ('rolled-back','off-thread')") == "0"
    observed = command(a, f"fenced-edit {system} {timeline} fenced first")
    assert observed == "first-updated", observed
    assert "fenced" not in command(b, "list")
    assert command(a, "hold-enlisted") == "joined"
    with provisioner() as owner:
        send(owner, "UPDATE fw_tenant_bindings SET active=false WHERE login_name='tenant_alpha';")
        owner.stdin.close()
        waiting("framework_migrator")
        assert command(a, "finish") == "committed"
        assert owner.wait(timeout=4) == 0, owner.stderr.read()
    assert command(a, "list") == "unsafe"
assert psql("ADMIN", "SELECT tenant_id,body FROM demo_tenant_notes WHERE note_key='fenced'") == "1|first-updated"
print("Verified tenant-enlisted write fence, rollback veto, off-fiber refusal and binding lock through commit.")
print("Verified two tenant logins, reusable forced policies, scoped reads/writes, composite ownership, "
      "both revocation orders, stale grants and renamed/recreated roles.")
