"""Qualify counted and simple pages on an owned private socket."""
import os
from pathlib import Path
import subprocess
import sys
import time

exe = Path(sys.argv[1]).resolve()
socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        "-h", str(socket), "-d", "framework_test", "-U", "framework_admin"]

def sql(query):
    return subprocess.check_output(psql + ["-c", query], text=True, timeout=15).strip()

sql("""CREATE TABLE offset_items(id bigint PRIMARY KEY, owner_id bigint NOT NULL, score bigint NOT NULL, value text);
INSERT INTO offset_items VALUES (1,7,1,NULL),(2,7,1,'second'),(3,7,1,'third'),(4,7,2,NULL),(5,8,1,'foreign');
INSERT INTO offset_items SELECT 100+x,10,1,NULL FROM generate_series(1,10001) x;
CREATE INDEX offset_order ON offset_items (owner_id,score,id);
CREATE TABLE offset_aliases(v0 bigint NOT NULL, sort_key bigint PRIMARY KEY, "left" bigint NOT NULL, payload text NOT NULL);
INSERT INTO offset_aliases VALUES (1,11,1,'z'),(1,12,1,'a'),(2,21,2,'m'),(2,22,2,'b');
CREATE FUNCTION offset_gate() RETURNS boolean LANGUAGE plpgsql VOLATILE AS
$$ BEGIN PERFORM pg_advisory_xact_lock_shared(173204); RETURN true; END $$;
CREATE VIEW offset_snapshot AS SELECT * FROM offset_items WHERE offset_gate();
GRANT SELECT ON offset_items,offset_snapshot,offset_aliases TO framework_app;
ALTER ROLE framework_app SET log_statement='all'""")
subprocess.run([exe, "ordinary"], check=True, timeout=20)
subprocess.run([Path(sys.argv[2]).resolve()], check=True, timeout=20)
subprocess.run([exe, "aliases"], check=True, timeout=20)
log = socket.parent / "server.log"
start = log.stat().st_size
subprocess.run([exe, "simple"], check=True, timeout=20)
with log.open("rb") as handle:
    handle.seek(start)
    statements = [line.lower() for line in handle if b'offset_items' in line]
assert statements and all(b'count(' not in line and b'count (' not in line for line in statements)
assert any(b' offset ' in line and b' limit ' in line for line in statements)

start = log.stat().st_size
with subprocess.Popen(psql, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as holder:
    try:
        holder.stdin.write("SELECT pg_advisory_lock(173204);\n\\echo locked\n")
        holder.stdin.flush()
        assert holder.stdout.readline().strip() == "" and holder.stdout.readline().strip() == "locked"
        with subprocess.Popen([exe, "snapshot"]) as reader:
            try:
                until = time.monotonic() + 8
                while sql("SELECT EXISTS(SELECT FROM pg_stat_activity WHERE usename='framework_app' "
                          "AND wait_event_type='Lock' AND wait_event='advisory')") != "t":
                    assert reader.poll() is None and time.monotonic() < until
                    time.sleep(.02)
                sql("INSERT INTO offset_items VALUES(6,7,0,'new')")
                holder.stdin.close()
                assert holder.wait(timeout=5) == 0
                assert reader.wait(timeout=10) == 0
            finally:
                if reader.poll() is None:
                    reader.kill()
    finally:
        if holder.poll() is None:
            holder.kill()
with log.open("rb") as handle:
    handle.seek(start)
    data_reads = [line.lower() for line in handle if b'offset_snapshot' in line]
assert len(data_reads) == 2
assert all(b'count(*)' in line and b' limit ' in line and b' offset ' in line for line in data_reads)
print("Verified counted snapshot across a concurrent commit, null-only rows, simple no-count SQL and bounded navigation.")
