"""Versioned model operations, grants and transaction boundaries on an owned server."""
from contextlib import ExitStack, contextmanager
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import os
import select
import subprocess
import sys
from urllib.parse import parse_qsl, urlencode, urlsplit, urlunsplit

sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
from test_account_catalog import require_owned_environment, psql
from account_commit_gate import owned_gate

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())
conflict = "Database constraint conflict"
invalid = "Database value does not match its declared type or bound"


def app(*args, env=None):
    run = subprocess.run([fixture,*args], text=True, capture_output=True, env=env, timeout=15)
    assert run.returncode==0, (args,run.stderr)
    return run.stdout.strip()


@contextmanager
def pending(key, body):
    with subprocess.Popen([fixture,"wait",key,body], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as child:
        try:
            assert select.select([child.stdout],[],[],6)[0] and child.stdout.readline().strip()=="READY"
            yield child
        finally:
            if child.poll() is None:
                child.terminate()
                child.wait(timeout=5)


def finish(child):
    out,err=child.communicate("CONTINUE\n",timeout=8)
    assert child.returncode==0,err
    return out.strip()


app("migrate")
psql("MIGRATION", app("grants"))
psql("MIGRATION", """CREATE TABLE tracked_observations(tag text NOT NULL);
 GRANT SELECT,INSERT(tag) ON tracked_observations TO framework_app;
 GRANT SELECT(id,body,folder_id),INSERT(body),UPDATE(body),DELETE ON tracked_notes TO framework_app;
 GRANT SELECT(id) ON tracked_folders TO framework_app;
 INSERT INTO tracked_folders DEFAULT VALUES""")
psql("MIGRATION", app("soft-grants") + """
 GRANT SELECT(id,body,folder_id),INSERT(body),UPDATE(body) ON soft_notes TO framework_app;""")
created=app("soft-create").split()
assert created[:1]==["created"] and created[2:]==["1","false"],created
soft_id=created[1]
psql("MIGRATION",f"UPDATE soft_notes SET folder_id=1 WHERE id={int(soft_id)}")
assert app("soft-live",soft_id)==f"found {soft_id} 2 false"
assert app("soft-only",soft_id)=="none"
assert app("soft-relation",soft_id)=="1"
assert app("soft-delete-rollback",soft_id)==conflict
assert app("soft-delete-stale",soft_id)==f"deleted {soft_id} 3 true"
assert app("soft-live",soft_id)=="none"
assert app("soft-with",soft_id)==app("soft-only",soft_id)==f"found {soft_id} 3 true"
assert app("soft-relation",soft_id)=="0"
assert psql("APP","SELECT has_column_privilege('soft_notes','fw_deleted_ms','INSERT')")=="f"
psql("APP","INSERT INTO soft_notes (body,fw_deleted_ms) VALUES ('forged',0)","42501")
assert psql("APP","SELECT has_table_privilege('soft_notes','DELETE')")=="f"
assert app("soft-force",soft_id).startswith("Database")
assert app("soft-only",soft_id)==f"found {soft_id} 3 true"
with subprocess.Popen([fixture,"soft-restore-wait",soft_id],stdin=subprocess.PIPE,stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE,text=True) as child:
    try:
        assert select.select([child.stdout],[],[],6)[0] and child.stdout.readline().strip()=="READY"
        assert app("soft-restore",soft_id)==f"restored {soft_id} 4 false"
        assert finish(child)==conflict
    finally:
        if child.poll() is None: child.kill()
assert app("soft-relation",soft_id)=="1"
assert app("soft-delete",soft_id)==f"deleted {soft_id} 5 true"
psql("MIGRATION",app("soft-force-grant"))
assert app("soft-force",soft_id)=="removed"
assert app("soft-with",soft_id)=="none"
print("Verified default and explicit tombstone visibility, relation scope, rollback, stale restore, reserved INSERT and authorized permanent deletion.")
assert app("invalid")=="invalid"
assert app("hooks")=="hooks"
assert psql("APP","SELECT count(*) FROM tracked_observations")=="6"
assert psql("APP","SELECT count(id) FROM tracked_notes")=="0"
assert app("recursion")=="recursion"
assert app("veto")=="veto"
first=app("create","draft").split()
key=first[0]
assert first[1:3]==["1","draft"] and first[3]==first[4]
for col, lit in [("fw_incarnation","'other'"),("fw_revision","50"),("fw_created_ms","0"),("fw_updated_ms","0"),("id","42")]:
    assert psql("APP",f"SELECT has_column_privilege('tracked_notes','{col}','UPDATE')")=="f"
    psql("APP",f"UPDATE tracked_notes SET {col}={lit} WHERE id={key}","42501" if col!="id" else "428C9")
    psql("APP",f"INSERT INTO tracked_notes(body,{col}) VALUES('forged',{lit})","42501" if col!="id" else "428C9")
assert app("other-pool",key)==invalid

with ExitStack() as stack, ThreadPoolExecutor(2) as workers:
    waiting=[stack.enter_context(pending(key,s)) for s in ("left","right")]
    outcomes=[future.result() for future in [workers.submit(finish, child) for child in waiting]]
    assert outcomes.count(conflict)==1
state=app("find",key).split()
assert state[0]==key and state[1]=="2" and state[2] in ("left","right") and state[3]==first[3]
psql("MIGRATION",f"UPDATE tracked_notes SET folder_id=1 WHERE id={key}")
fresh=app("relation",key).split()
assert fresh[:3]==[key,"4","bulk"] and fresh[3]==first[3] and int(fresh[4])>=int(state[4])

# An administrator restores the same business key. The new incarnation must reject the old snapshot.
old_incarnation=psql("APP",f"SELECT fw_incarnation FROM tracked_notes WHERE id={key}")
with pending(key,"unexpected") as waiting:
    psql("MIGRATION",f"""DELETE FROM tracked_notes WHERE id={key};
         INSERT INTO tracked_notes(id,body) OVERRIDING SYSTEM VALUE VALUES({key},'bulk');
         UPDATE tracked_notes SET body=body WHERE id={key};
         UPDATE tracked_notes SET body=body WHERE id={key};
         UPDATE tracked_notes SET body=body WHERE id={key};
         ALTER TABLE tracked_notes DISABLE TRIGGER fw_model_track_v1;
         UPDATE tracked_notes SET fw_created_ms={int(fresh[3])},fw_updated_ms={int(fresh[4])} WHERE id={key};
         ALTER TABLE tracked_notes ENABLE TRIGGER fw_model_track_v1""")
    assert psql("APP",f"SELECT fw_incarnation FROM tracked_notes WHERE id={key}")!=old_incarnation
    assert app("find",key).split()==fresh
    assert finish(waiting)==conflict
assert app("find",key).split()[1:3]==["4","bulk"]

psql("MIGRATION",f"""ALTER TABLE tracked_notes DISABLE TRIGGER fw_model_track_v1;
    UPDATE tracked_notes SET fw_revision=9223372036854775807 WHERE id={key};
    ALTER TABLE tracked_notes ENABLE TRIGGER fw_model_track_v1""")
assert app("replace",key,"exhausted")==conflict
psql("APP",f"UPDATE tracked_notes SET body='exhausted' WHERE id={key}","23514")
assert app("find",key).split()[1:3]==["9223372036854775807","bulk"]
assert app("confirm")=="dispatched"
with owned_gate() as gate, ThreadPoolExecutor(1) as workers:
    uri=urlsplit(os.environ["FRAMEWORK_TEST_APP_URI"])
    params=dict(parse_qsl(uri.query))
    params["host"]=str(Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent/"ack")
    proxy=urlunsplit((uri.scheme,uri.netloc,uri.path,urlencode(params),uri.fragment))
    gate.armed.set()
    req=workers.submit(app,"confirm",env=dict(os.environ,FRAMEWORK_TEST_APP_URI=proxy))
    assert gate.confirmed.wait(5),gate.errors
    assert psql("APP","SELECT count(id) FROM tracked_notes WHERE body='confirmed'")=="2"
    gate.release.set()
    assert req.result().startswith("Commit outcome is unknown") and gate.selected==1
damaged=app("create","bounded").split()[0]
psql("MIGRATION",f"""ALTER TABLE tracked_notes DROP CONSTRAINT tracked_notes_body_check;
  UPDATE tracked_notes SET body=repeat('x',121) WHERE id={int(damaged)}""")
assert app("find",damaged)==invalid
print("Verified model lifecycle order and rollback, first/write revisions, concurrent stale writers, row replacement, "
      "raw and relationship updates, immutable metadata, overflow, and confirmed-only notifications")
