"""Separate services use an owned cluster and a real lost COMMIT acknowledgement."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from account_commit_gate import owned_gate
from test_account_catalog import require_owned_environment

require_owned_environment()
args = sys.argv[1:]
bytecode = args[:1] == ["--bytecode"]
if bytecode: args = args[1:]
binary, grants = map(lambda arg: Path(arg).resolve(), args)
command = ["ocamlrun", binary] if bytecode else [binary]
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
reader, operator = "framework_flag_reader", "framework_flag_operator"
owner, admin = "framework_migrator", "framework_admin"

def psql(role):
    return [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
            "-h", str(socket), "-U", role, "-d", "framework_test"]

def sql(role, stmt, *, denied=False):
    p = subprocess.run(psql(role), input=stmt, text=True, capture_output=True, timeout=10)
    if denied:
        assert p.returncode and "permission denied" in p.stderr, p
    else:
        assert p.returncode == 0, p.stderr
    return p.stdout.strip()

def launch(role, *args, host=socket):
    uri = "postgresql:///?" + urlencode({"host":str(host), "dbname":"framework_test", "user":role})
    return subprocess.Popen([*command, *args], text=True, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, env=dict(os.environ, FLAG_TEST_URI=uri))

def done(p, message=None):
    out, err = p.communicate(message, timeout=15)
    assert p.returncode == 0, err
    return out.strip()

def run(role, *args):
    return done(launch(role, *map(str,args)))

assert run(owner, "migrate") == "1"
assert run(owner, "migrate") == "0"
assert run(owner, "migrate-duplicate") == "refused"
assert sql(owner,"SELECT count(*) FROM public.fw_flags_pin") == "2"
assert sql(owner,"SELECT count(*) FROM framework_internal.framework_migrations") == "1"
sql(admin, f"""CREATE ROLE {reader} LOGIN NOINHERIT; CREATE ROLE {operator} LOGIN NOINHERIT;
    GRANT CONNECT ON DATABASE framework_test TO {reader},{operator};
    ALTER ROLE {reader} SET default_transaction_isolation='repeatable read'""")
sql(owner, grants.read_text())
def key(n): return f"{n:032x}"
def address(n): return f"beta:1:u:{key(n)}:{key(20)}"

# Hold the actual common row lock until both independent first-use processes wait.
holder = subprocess.Popen(psql(owner), stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
try:
    holder.stdin.write("BEGIN; SELECT guard FROM public.fw_flags_gate WHERE slot=1 FOR UPDATE;\n")
    holder.stdin.flush()
    assert holder.stdout.readline().strip() == "0"
    children = [launch(reader,"resolve","1") for _ in range(2)]
    deadline = time.monotonic() + 10
    while sql(admin,f"SELECT count(*) FROM pg_stat_activity WHERE usename='{reader}' AND wait_event_type='Lock'") != "2":
        assert time.monotonic() < deadline
        time.sleep(.03)
    holder.communicate("COMMIT;\n",timeout=5)
    assert [done(p) for p in children] == ["false","false"]
finally:
    if holder.poll() is None: holder.kill(); holder.wait()
assert sql(owner,"SELECT count(*) FROM public.fw_flag_assignments") == "1"
assert run(reader,"changed") == "pin_mismatch"
assert run(operator,"resolve",1) == "unavailable"
assert run(operator,"fallback") == "false"
sql(owner,f"UPDATE public.fw_flag_assignments SET label='undeclared' WHERE address='{address(1)}'")
assert run(reader,"fallback") == "corrupt"
sql(owner,f"UPDATE public.fw_flag_assignments SET label='false' WHERE address='{address(1)}'")
assert run(reader,"change","set",1,0,1) == "unavailable"
for stmt in ("UPDATE public.fw_flag_assignments SET label='x' WHERE false",
             "INSERT INTO public.fw_flag_overrides(address,label) VALUES ('x','true')",
             "UPDATE public.fw_flags_gate SET revision=1 WHERE false",
             "SELECT * FROM public.fw_flag_audit", "DELETE FROM public.fw_flags_pin WHERE false"):
    sql(reader,stmt,denied=True)
sql(operator,"DELETE FROM public.fw_flag_audit WHERE false",denied=True)

for n in range(1,8):
    route = f"options:1:u:{key(n)}:{key(20)}"
    bucket = int(hashlib.sha256(("framework-flags-rollout-v1|"+route).encode()).hexdigest()[:12],16) % 10000
    expected = "trial" if bucket < 5000 else "base"
    assert run(reader,"rollout",n) == run(reader,"rollout",n) == expected

watcher = launch(reader,"watch")
try:
    assert watcher.stdout.readline().strip() == "false"
    # Force a database error after the override write. Both the mutation and audit must roll back.
    sql(owner,f"REVOKE INSERT ON public.fw_flag_audit FROM {operator}")
    assert run(operator,"change","set",2,0,1) == "unavailable"
    assert run(operator,"audit",2) == "missing"
    assert sql(owner,"SELECT count(*) FROM public.fw_flag_overrides") == "0"
    sql(owner,f"GRANT INSERT ON public.fw_flag_audit TO {operator}")
    with owned_gate() as gate:
        gate.armed.set()
        child = launch(operator,"change","set","3","0","1",host=socket.parent/"ack")
        try:
            assert gate.confirmed.wait(timeout=8)
            assert run(operator,"audit",3) == "1/set:true/"+address(1)
            assert run(reader,"resolve",2) == "false"
        finally:
            gate.release.set()
        assert done(child) == "commit_unknown"
    assert done(watcher,"again\n") == "true"
finally:
    if watcher.poll() is None: watcher.kill(); watcher.wait()
# Restart only the fsync-enabled disposable server created by with_postgres.
data = socket.parent/"data"
assert data.resolve().parent == socket.resolve().parent and data.is_dir() and not data.is_symlink()
boot = sql(admin,"SELECT pg_postmaster_start_time()")
ctl = Path(os.environ["FRAMEWORK_TEST_PSQL"]).with_name("pg_ctl")
subprocess.run([ctl,"-D",data,"-l",socket.parent/"server.log","-m","fast","-w","restart"],
               check=True,capture_output=True,timeout=30)
assert sql(admin,"SELECT pg_postmaster_start_time()") != boot
assert run(reader,"resolve",1) == "true" and run(reader,"resolve",2) == "false"
assert run(operator,"audit",3) == "1/set:true/"+address(1)
assert run(operator,"change","off",4,0,1) == "conflict"
assert run(operator,"change","off",3,0,1) == "conflict"
assert run(operator,"change","set",3,0,1) == "1/set:true/"+address(1)
assert run(operator,"change","reset",5,1,1) == "2/reset/"+address(1)
assert run(operator,"audit-details",3) == "/".join([key(101),key(3),"false","absent"])
assert run(operator,"audit-details",5) == "/".join([key(101),key(5),"false","true"])
assert run(reader,"resolve",1) == "false"
assert run(operator,"change","purge",6,2,1) == "3/purge/"+address(1)
assert sql(owner,f"SELECT count(*) FROM public.fw_flag_assignments WHERE address='{address(1)}'") == "0"
assert run(reader,"resolve",1) == "false"
assert run(operator,"audit",3) == "1/set:true/"+address(1)
# A fresh resolver may also lose its first-use acknowledgement. Inspect the stored
# assignment independently and preserve the original operator history.
with owned_gate() as gate:
    gate.armed.set()
    child = launch(reader, "resolve", "99", host=socket.parent/"ack")
    try:
        assert gate.confirmed.wait(timeout=8)
        assert sql(owner,f"SELECT label FROM public.fw_flag_assignments WHERE address='{address(99)}'") == "false"
    finally:
        gate.release.set()
    assert done(child) == "commit_unknown"
assert run(reader,"resolve",99) == "false"
assert run(operator,"rotate",100,3) == "conflict"
assert run(operator,"fill-epoch") == "256"
assert run(operator,"change","purge",101,256,2) == "audit_full"
assert run(operator,"audit",101) == "missing"
assert run(operator,"rotate",102,256) == "257/advance/epoch"
assert run(operator,"change","purge",103,257,2) == "258/purge/"+address(2)
assert run(operator,"at",1) == run(operator,"audit",3) == "1/set:true/"+address(1)
assert run(operator,"at",257) == run(operator,"audit",102)
assert run(operator,"at",259) == "missing"
# Fill the assignment relation to its reviewed bound as the disposable migration
# owner. Existing reads survive saturation; an authorized per-scope purge frees room.
sql(owner,"""INSERT INTO public.fw_flag_assignments(address,label)
  SELECT 'fixture:'||g,'false' FROM generate_series(1,
    4096-(SELECT count(*)::int FROM public.fw_flag_assignments)) AS g""")
assert run(reader,"resolve",100) == "full"
assert run(reader,"resolve",1) == "false"
assert run(operator,"change","purge",104,258,1) == "259/purge/"+address(1)
assert run(reader,"resolve",100) == "false"
contenders = [launch(operator,"change","set",str(op),"259",str(op)) for op in (105,106)]
decisions = [done(p) for p in contenders]
assert sum(result.startswith("260/set:true/") for result in decisions) == 1 and decisions.count("conflict") == 1
assert sorted(run(operator,"audit",op) == "missing" for op in (105,106)) == [False,True]
winner = next(op for op,result in zip((105,106),decisions) if result.startswith("260/"))
sql(owner,"""INSERT INTO public.fw_flag_overrides(address,label)
  SELECT 'fixture:'||g,'false' FROM generate_series(1,
    4096-(SELECT count(*)::int FROM public.fw_flag_overrides)) AS g""")
assert run(operator,"change","set",107,260,102) == "full"
assert run(operator,"audit",107) == "missing"
assert run(operator,"change","reset",108,260,winner) == "261/reset/"+address(winner)
assert run(operator,"change","set",109,261,102) == "262/set:true/"+address(102)
assert run(reader,"resolve",102) == "true"
print("Durable typed flags, concurrent first use, independent rollout, isolation, live invalidation, rollback, lost ACK and role denials verified.")
