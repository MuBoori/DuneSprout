"""Single-use consumption store on the owned PostgreSQL harness."""
import os
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog

catalog.require_owned_environment()
fixture = Path(sys.argv[1]).resolve()
grants = Path(sys.argv[2]).read_text()
uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                         dbname="framework_test", user="framework_signed_url"))


def run(*args, check=True):
    env = dict(os.environ, OCAMLRUNPARAM="b", FRAMEWORK_TEST_SIGNED_URI=uri)
    result = subprocess.run([fixture, *args], env=env, capture_output=True, text=True, timeout=30)
    if check and result.returncode:
        raise AssertionError(f"fixture {args} exited {result.returncode}: {result.stdout}{result.stderr}")
    return result


def consume(slot, digest, expires_offset):
    return run("consume", str(slot), digest, str(expires_offset)).stdout.strip()


def rows(where):
    return catalog.psql("ADMIN", f"SELECT count(*) FROM fw_signed_url_consumed WHERE {where}")


catalog.psql("ADMIN", "CREATE ROLE framework_signed_url LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_signed_url")

# The framework migration creates tables only; it is reversible with a stable checksum.
assert run("migrate", "tables").stdout == "migrated\n"
catalog.psql("MIGRATION", grants)
assert run("store", "p.one=1").stdout == "error:invalid_configuration\n"  # unseeded slot
cycled = run("cycle").stdout
assert cycled == "cycled error:database_error stable\n", cycled
catalog.psql("MIGRATION", grants)

# The application's own seed migration provides the gate slots.
assert run("migrate", "seeded").stdout == "migrated\n"
assert catalog.psql("ADMIN", "SELECT string_agg(slot || ':' || occupied || ':' || capacity || ':' || floor_ms, ',' "
                             "ORDER BY slot) FROM fw_signed_url_gate") == "1:0:3:0,2:0:3:0,3:0:4096:0"

# Grants: allowed and denied privileges.
assert catalog.psql("ADMIN", """SELECT
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','SELECT'),
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','INSERT'),
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','DELETE'),
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','UPDATE'),
  has_table_privilege('framework_signed_url','fw_signed_url_gate','SELECT'),
  has_column_privilege('framework_signed_url','fw_signed_url_gate','occupied','UPDATE'),
  has_column_privilege('framework_signed_url','fw_signed_url_gate','floor_ms','UPDATE'),
  has_column_privilege('framework_signed_url','fw_signed_url_gate','capacity','UPDATE'),
  has_column_privilege('framework_signed_url','fw_signed_url_gate','slot','UPDATE'),
  has_table_privilege('framework_signed_url','fw_signed_url_gate','INSERT'),
  has_table_privilege('framework_signed_url','fw_signed_url_gate','DELETE')""") == "t|t|t|f|t|t|t|f|f|f|f"
catalog.psql("ADMIN", "SET ROLE framework_signed_url; CREATE TABLE intruder(x int)", error="42501")
catalog.psql("ADMIN", "SET ROLE framework_signed_url; UPDATE fw_signed_url_gate SET capacity = 5", error="42501")
catalog.psql("ADMIN", "SET ROLE framework_signed_url; DROP TABLE fw_signed_url_consumed", error="42501")
assert catalog.psql("ADMIN", """SELECT
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','TRUNCATE'),
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','REFERENCES'),
  has_table_privilege('framework_signed_url','fw_signed_url_consumed','TRIGGER'),
  has_table_privilege('framework_signed_url','fw_signed_url_gate','TRUNCATE'),
  has_table_privilege('framework_signed_url','fw_signed_url_gate','REFERENCES'),
  has_table_privilege('framework_signed_url','fw_signed_url_gate','TRIGGER'),
  has_schema_privilege('framework_signed_url','public','CREATE')""") == "f|f|f|f|f|f|f"
catalog.psql("ADMIN", "SET ROLE framework_signed_url; TRUNCATE fw_signed_url_consumed", error="42501")
# No privilege on any other table, view, materialized view, sequence or partitioned table.
others = catalog.psql("ADMIN", """SELECT count(*), count(*) FILTER (WHERE CASE WHEN c.relkind = 'S'
    THEN has_sequence_privilege('framework_signed_url', c.oid, 'USAGE,SELECT,UPDATE')
    ELSE has_table_privilege('framework_signed_url', c.oid,
      'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') END)
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  WHERE c.relkind IN ('r', 'v', 'm', 'S', 'p')
  AND n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'
  AND NOT (n.nspname = 'public' AND c.relname IN ('fw_signed_url_gate', 'fw_signed_url_consumed'))""").split("|")
assert int(others[0]) > 0 and others[1] == "0", others

D1 = "A" * 43
assert consume(1, D1, 60) == "admitted"
assert consume(1, D1, 60) == "replayed"
assert consume(1, "B" * 43, -1) == "expired"
assert rows("digest = repeat('B',43)") == "0"
# Only digests are stored: columns are exactly slot, digest, expires_ms.
assert catalog.psql("ADMIN", "SELECT string_agg(column_name, ',' ORDER BY column_name) FROM information_schema.columns "
                             "WHERE table_name = 'fw_signed_url_consumed'") == "digest,expires_ms,slot"
assert catalog.psql("ADMIN", "SELECT slot, length(digest) FROM fw_signed_url_consumed") == "1|43"

# Capacity 3 on slot 2: fill with live rows, then Full without change; slot 3 still admits.
for d in ("C", "D", "E"):
    assert consume(2, d * 43, 60) == "admitted"
before = catalog.psql("ADMIN", "SELECT occupied FROM fw_signed_url_gate WHERE slot = 2")
assert consume(2, "F" * 43, 60) == "full"
assert catalog.psql("ADMIN", "SELECT occupied FROM fw_signed_url_gate WHERE slot = 2") == before == "3"
assert rows("slot = 2") == "3" and rows("digest = repeat('F',43)") == "0"
# Replay takes precedence over capacity: a consumed digest at a full slot is refused as replayed.
for d in ("C", "D", "E"):
    assert consume(2, d * 43, 60) == "replayed", d
assert catalog.psql("ADMIN", "SELECT occupied FROM fw_signed_url_gate WHERE slot = 2") == "3"
assert rows("slot = 2") == "3"
assert consume(2, "F" * 43, 60) == "full"
assert consume(3, "F" * 43, 60) == "admitted"

# Expired rows occupy capacity until swept; one consumption sweeps at most 8.
catalog.psql("ADMIN", "UPDATE fw_signed_url_consumed SET expires_ms = 1 WHERE slot = 2")
assert consume(2, "G" * 43, 60) == "admitted"
assert catalog.psql("ADMIN", "SELECT occupied, (SELECT count(*) FROM fw_signed_url_consumed WHERE slot = 2) "
                             "FROM fw_signed_url_gate WHERE slot = 2") == "1|1"
# Twelve expired rows on slot 3 are swept eight at a time, oldest first.
catalog.psql("ADMIN", "INSERT INTO fw_signed_url_consumed SELECT 3, rpad('sweep' || i, 43, 'x'), i "
                      "FROM generate_series(1, 12) i; "
                      "UPDATE fw_signed_url_gate SET occupied = occupied + 12 WHERE slot = 3")
assert consume(3, "L" * 43, 60) == "admitted"
assert rows("slot = 3 AND digest LIKE 'sweep%'") == "4"
assert rows("slot = 3 AND digest LIKE 'sweep%' AND expires_ms <= 8") == "0"
assert catalog.psql("ADMIN", "SELECT occupied = (SELECT count(*) FROM fw_signed_url_consumed WHERE slot = 3) "
                             "FROM fw_signed_url_gate WHERE slot = 3") == "t"

# Race: two processes, one fresh digest. An admin session holds the slot's gate row
# lock until both consumers are observed waiting, so their transactions overlap.
assert rows("digest = repeat('H',43)") == "0"
holder = subprocess.Popen([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
                           os.environ["FRAMEWORK_TEST_ADMIN_URI"]],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
procs = []
try:
    holder.stdin.write("BEGIN;\nSELECT 1 FROM fw_signed_url_gate WHERE slot = 3 FOR UPDATE;\n")
    holder.stdin.flush()
    deadline = time.monotonic() + 10
    while catalog.psql("ADMIN", "SELECT count(*) FROM pg_locks l JOIN pg_stat_activity a USING (pid) "
                                "WHERE l.granted AND l.locktype = 'transactionid' "
                                "AND a.state = 'idle in transaction' AND a.query LIKE '%FOR UPDATE%'") != "1":
        assert time.monotonic() < deadline, "admin lock holder did not start"
        time.sleep(0.05)
    procs = [subprocess.Popen([fixture, "consume", "3", "H" * 43, "60"],
                              env=dict(os.environ, FRAMEWORK_TEST_SIGNED_URI=uri),
                              stdout=subprocess.PIPE, text=True) for _ in range(2)]
    deadline = time.monotonic() + 20
    while catalog.psql("ADMIN", "SELECT count(DISTINCT pid) FROM pg_locks l JOIN pg_stat_activity a USING (pid) "
                                "WHERE NOT l.granted AND a.usename = 'framework_signed_url'") != "2":
        assert all(p.poll() is None for p in procs), "a consumer finished before both were waiting"
        assert time.monotonic() < deadline, "both consumers were not observed waiting on the gate lock"
        time.sleep(0.05)
    holder.stdin.write("COMMIT;\n")
    holder.stdin.close()
    assert holder.wait(timeout=10) == 0, holder.stderr.read()
    outcomes = sorted(p.communicate(timeout=30)[0].strip() for p in procs)
finally:
    for p in [holder, *procs]:
        if p.poll() is None:
            p.kill()
            p.wait()
assert outcomes == ["admitted", "replayed"], outcomes

# Backward database clock vs floor: push the floor into the future.
catalog.psql("ADMIN", "UPDATE fw_signed_url_gate SET floor_ms = 253402300799000 WHERE slot = 3")
occupied = catalog.psql("ADMIN", "SELECT occupied FROM fw_signed_url_gate WHERE slot = 3")
r = run("consume", "3", "I" * 43, "60", check=False)
assert r.stdout.strip() == "error:invalid_database_value", r
assert rows("digest = repeat('I',43)") == "0"
assert catalog.psql("ADMIN", "SELECT occupied, floor_ms FROM fw_signed_url_gate WHERE slot = 3") == \
    f"{occupied}|253402300799000"

# Store construction refusals.
for args, expected in [(["store", "p.one=1", "p.one=2"], "error:invalid_configuration"),
                       (["store", "p.one=1", "p.two=1"], "error:invalid_configuration"),
                       (["store", "p.one=9"], "error:invalid_configuration"),
                       (["store"], "error:invalid_configuration"),
                       (["store", *[f"p.n{i}={i}" for i in range(1, 66)]], "error:invalid_configuration"),
                       (["store", "p.one=1", "p.two=2"], "ok")]:
    assert run(*args, check=False).stdout.strip() == expected, args
# A gate row with an out-of-range capacity is refused at construction.
catalog.psql("ADMIN", "ALTER TABLE fw_signed_url_gate DROP CONSTRAINT fw_signed_url_gate_capacity; "
                      "UPDATE fw_signed_url_gate SET capacity = 65537 WHERE slot = 1")
assert run("store", "p.one=1", check=False).stdout.strip() == "error:invalid_configuration"
catalog.psql("ADMIN", "UPDATE fw_signed_url_gate SET capacity = 3 WHERE slot = 1")
assert run("store", "p.one=1", check=False).stdout.strip() == "ok"

# Sweep, then re-presentation with a past expiry. J's row is hand-edited to an
# expired value (it does not age naturally), so K's admission sweeps it. Presenting
# J again with an expiry 5 s in the database's past is refused as expired, not
# re-admitted, by the database-time comparison in the locked transaction. This does
# not simulate a skewed application clock: the store fixture passes the expiry in
# directly (the lagging-listener case is in test_wire.py).
catalog.psql("ADMIN", "UPDATE fw_signed_url_gate SET floor_ms = 0 WHERE slot = 3")
assert consume(3, "J" * 43, 2) == "admitted"
catalog.psql("ADMIN", "UPDATE fw_signed_url_consumed SET expires_ms = 1 WHERE digest = repeat('J',43)")
assert consume(3, "K" * 43, 60) == "admitted"          # sweeps J
assert rows("digest = repeat('J',43)") == "0"
assert consume(3, "J" * 43, -5) == "expired"           # the app-supplied expiry is in DB past
assert rows("digest = repeat('J',43)") == "0"

print("Single-use store: replay, race, capacity, sweep, clock floor, grants and migration cycle verified.")
