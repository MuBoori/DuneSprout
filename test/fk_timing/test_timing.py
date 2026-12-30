"""Exercise foreign key timing on named, table-owned PostgreSQL constraints."""
import os
from pathlib import Path
import subprocess
import sys

socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1", "-h", str(socket),
        "-U", "framework_admin", "-d", "framework_test"]
exe = str(Path(sys.argv[1]).resolve())


def sql(query):
    return subprocess.check_output([*psql, "-c", query], text=True, timeout=8).strip()


def run(mode):
    subprocess.run([exe, mode], check=True, timeout=12)


def catalog():
    return sql("""SELECT conname, condeferrable, condeferred, convalidated, confdeltype, confupdtype
                    FROM pg_constraint WHERE contype='f'
                     AND conrelid IN ('public.timing_children'::regclass,'public.timing_parts'::regclass)
                   ORDER BY conname""").splitlines()


def ledger():
    return sql("SELECT count(*) FROM framework_internal.framework_migrations")


def counts(key):
    return sql(f"""SELECT (SELECT count(*) FROM public.timing_children WHERE k={key}),
                  (SELECT count(*) FROM public.timing_parts WHERE k={key}),
                  (SELECT count(*) FROM public.timing_parents WHERE k={key})""")


run("install")
sql("GRANT SELECT(k),INSERT(k) ON public.timing_parents,public.timing_children,public.timing_parts TO framework_app")
initial = ["pair_fk|t|f|f|r|r", "single_fk|f|f|t|r|r"]
assert ledger() == "2" and catalog() == initial
oids = sql("SELECT oid FROM pg_constraint WHERE conname IN ('pair_fk','single_fk') ORDER BY conname")
run("immediate")
assert counts(13) == "0|0|0"
sql("BEGIN; SET CONSTRAINTS public.pair_fk DEFERRED; INSERT INTO public.timing_parts(k) VALUES(10); "
    "INSERT INTO public.timing_parents(k) VALUES(10); COMMIT")
run("bad-change")
assert catalog() == initial and ledger() == "2"
run("change")
assert catalog() == ["pair_fk|t|t|f|r|r", "single_fk|t|t|t|r|r"] and ledger() == "3"
assert sql("SELECT oid FROM pg_constraint WHERE conname IN ('pair_fk','single_fk') ORDER BY conname") == oids
run("drift")
run("ordered")
assert counts(11) == "1|1|1"
run("unresolved")
assert counts(12) == "0|0|0"
# RESTRICT on the referenced key still checks DELETE at statement time.
# A deferred NO ACTION key would permit the delete followed by rollback here.
blocked = subprocess.run([*psql, "-c", "BEGIN; DELETE FROM public.timing_parents WHERE k=11; ROLLBACK"],
                         text=True, capture_output=True, timeout=8)
assert blocked.returncode != 0 and ("single_fk" in blocked.stderr or "pair_fk" in blocked.stderr)
run("rollback")
assert counts(11) == "1|1|1" and catalog() == initial and ledger() == "2"
run("immediate")
assert counts(13) == "0|0|0"
run("rollback")
assert catalog() == [] and ledger() == "1"
print("Verified typed FK check timing, in-place catalog identity, staged validation independence, "
      "out-of-order writes, unresolved COMMIT reconciliation, RESTRICT and rollback.")
