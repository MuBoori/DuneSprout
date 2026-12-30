"""Verify committed and aborted PostgreSQL referential actions and the parent grant boundary."""
import os
import re
from pathlib import Path
import subprocess
import sys

socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")
exe = str(Path(sys.argv[1]).resolve())
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1", "-v", "VERBOSITY=verbose",
        "-h", str(socket), "-d", "framework_test"]


def sql(query, role="framework_admin"):
    return subprocess.check_output([*psql, "-U", role, "-c", query], text=True, timeout=10).strip()


def rejected(query, code, constraint):
    reply = subprocess.run([*psql, "-U", "framework_admin", "-c", query], text=True, capture_output=True, timeout=10)
    state = re.search(r"^ERROR:\s+([0-9A-Z]{5}):", reply.stderr, re.MULTILINE)
    name = re.search(r"^CONSTRAINT NAME:\s+(\S+)$", reply.stderr, re.MULTILINE)
    assert reply.returncode != 0 and state and name, (query, reply.stderr)
    assert (state[1], name[1]) == (code, constraint), (query, reply.stderr)


def run(mode, *args):
    subprocess.run([exe, mode, *map(str, args)], check=True, timeout=15)


def ledger():
    return int(sql("SELECT count(*) FROM framework_internal.framework_migrations"))


def catalog():
    return sql("""SELECT conname, confdeltype, confupdtype, convalidated, condeferred
                  FROM pg_constraint WHERE contype='f' AND conname IN ('cascade_fk','clear_fk','default_fk','guard_fk')
                  ORDER BY conname""").splitlines()


def state():
    return [sql(f"SELECT COALESCE(jsonb_agg(r ORDER BY r::text),'[]') FROM public.action_{table} r")
            for table in ("parents", "cascades", "clears", "defaults", "guards")]


run("base")
sql("INSERT INTO action_parents SELECT k,k FROM (VALUES (1),(10),(20),(30),(40),(50),(60),(70),(80)) rows(k); "
    "INSERT INTO action_cascades VALUES(10,10),(20,20),(30,30),(40,40),(999,999); "
    "INSERT INTO action_clears VALUES(10,10),(20,20),(30,30),(40,40); "
    "INSERT INTO action_defaults VALUES (10),(20),(30),(40); INSERT INTO action_guards VALUES(80)")
run("restrictions")
legacy = ["cascade_fk|r|r|f|f", "clear_fk|r|r|f|f", "default_fk|r|r|f|f", "guard_fk|r|r|f|f"]
assert ledger() == 2 and catalog() == legacy
before = state()
sql("GRANT SELECT(k,part) ON action_parents TO framework_app")
run("deny", 10)
assert state() == before
sql("GRANT DELETE, UPDATE(k,part) ON action_parents TO framework_app")
run("restricted", 10)
assert state() == before
run("configure")
staged = ["cascade_fk|c|c|f|t", "clear_fk|n|n|f|t", "default_fk|d|d|f|t", "guard_fk|a|r|f|t"]
assert catalog() == staged and state() == before and ledger() == 3
run("drift")
run("blocked-validation")
assert catalog() == staged and ledger() == 3
# An existing orphan stays pending while the new parent actions are in force.
assert sql("SELECT k FROM action_cascades WHERE k=999") == "999"
for table in ("action_cascades", "action_clears", "action_defaults", "action_guards"):
    assert sql(f"SELECT has_table_privilege('framework_app','{table}','DELETE') OR "
               f"has_any_column_privilege('framework_app','{table}','UPDATE')") == "f"

run("undo-delete", 10)
assert state() == before
run("delete", 10)
assert sql("SELECT count(*) FROM action_cascades WHERE k=10") == "0"
assert sql("SELECT count(*) FROM action_clears WHERE k IS NULL AND part IS NULL") == "1"
assert sql("SELECT count(*) FROM action_defaults WHERE k=1") == "1"
run("update", 20)
assert sql("SELECT k,part FROM action_cascades WHERE k=21") == "21|22"
assert sql("SELECT count(*) FROM action_clears WHERE k IS NULL AND part IS NULL") == "2"
assert sql("SELECT count(*) FROM action_defaults WHERE k=1") == "2"
# A deferred NO ACTION key can be repaired before commit.
sql("BEGIN; DELETE FROM action_parents WHERE k=80; INSERT INTO action_parents VALUES(80,80); COMMIT")
assert sql("SELECT k FROM action_guards") == "80"
rejected("DELETE FROM action_parents WHERE k=80", "23503", "guard_fk")
# PG18 distinguishes a RESTRICT action's immediate rejection from a failed FK check.
restrict_state = "23001" if int(sql("SHOW server_version_num")) >= 180000 else "23503"
rejected("BEGIN; UPDATE action_parents SET k=81 WHERE k=80; "
         "UPDATE action_parents SET k=80 WHERE k=81; COMMIT", restrict_state, "guard_fk")
# No matching default target: statement/transaction failure undoes every sibling action.
observed = state()
rejected("BEGIN; DELETE FROM action_defaults WHERE k=1; DELETE FROM action_parents WHERE k=1; "
         "DELETE FROM action_parents WHERE k=30; COMMIT", "23503", "default_fk")
assert state() == observed

sql("INSERT INTO action_parents VALUES (999,999)")
run("validate")
assert ledger() == 4 and all(row.endswith("|t|t") for row in catalog())
run("rollback")
assert ledger() == 3 and catalog() == staged
committed = state()
run("rollback")
assert ledger() == 2 and catalog() == legacy and state() == committed
run("restricted", 40)
assert state() == committed
print("Verified explicitly configured referential actions, nullable compound keys, staged validation, "
      f"grant boundaries and rollback. PostgreSQL reported RESTRICT {restrict_state}/guard_fk, "
      "NO ACTION 23503/guard_fk and SET DEFAULT 23503/default_fk.")
