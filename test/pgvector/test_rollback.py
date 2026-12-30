"""Exercise restrictive typed HNSW rollback against an owned migration ledger."""
import os
from pathlib import Path
import select
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
provision, fixture = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
name = "vector_entries_l2"
table = "vector_migration_entries"


def run(action):
    subprocess.run([fixture, action], check=True, timeout=20)


def sql(query):
    return psql("ADMIN", query)


def oid(index=name):
    return sql(f"SELECT pg_catalog.to_regclass('public.{index}')::oid")


def ledger():
    return sql("SELECT count(*) FROM framework_internal.framework_migrations")


def refused(replacement, original):
    assert ledger() == "2"
    run("blocked")
    assert oid() == replacement and oid(name + "_original") == original and ledger() == "2"


sql("CREATE ROLE vector_reader LOGIN")
sql(subprocess.check_output([provision, "provision"], text=True, timeout=6))
run("apply")
assert ledger() == "2"
original = oid()
assert original
sql(f"INSERT INTO {table}(embedding,other_embedding) VALUES ('[1,0,0]','[0,1,0]')")
sql("CREATE TABLE public.vector_other (embedding fw_vector.vector(3) NOT NULL)")
sql(f"ALTER INDEX {name} RENAME TO {name}_original")
refused("", original)
for ddl in (
    f"CREATE INDEX {name} ON {table}(id)",
    f"CREATE INDEX {name} ON vector_other USING hnsw (embedding fw_vector.vector_l2_ops)",
    f"CREATE INDEX {name} ON {table} USING hnsw (other_embedding fw_vector.vector_l2_ops)",
    f"CREATE INDEX {name} ON {table} USING hnsw (embedding fw_vector.vector_cosine_ops)",
    f"CREATE INDEX {name} ON {table} USING hnsw (embedding fw_vector.vector_l2_ops) WHERE id > 0",
    f"CREATE INDEX {name} ON {table} USING hnsw (embedding fw_vector.vector_l2_ops) WITH (m=8)",
):
    sql(ddl)
    refused(oid(), original)
    sql(f"DROP INDEX {name}")
sql(f"ALTER INDEX {name}_original RENAME TO {name}")
sql("ALTER EXTENSION vector DROP OPERATOR CLASS fw_vector.vector_l2_ops USING hnsw")
run("blocked")
assert oid() == original and ledger() == "2"
sql("ALTER EXTENSION vector ADD OPERATOR CLASS fw_vector.vector_l2_ops USING hnsw")
sql(f"""ALTER TABLE {table} ALTER COLUMN embedding TYPE fw_vector.vector(4)
        USING '[1,0,0,0]'::fw_vector.vector(4)""")
wrong_dimension = oid()
run("blocked")
assert oid() == wrong_dimension and ledger() == "2"
sql(f"""ALTER TABLE {table} ALTER COLUMN embedding TYPE fw_vector.vector(3)
        USING '[1,0,0]'::fw_vector.vector(3)""")
original = oid()
sql(f"CREATE INDEX {name}_replacement ON {table} USING hnsw (embedding fw_vector.vector_l2_ops)")
replacement = oid(name + "_replacement")
args = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-d", "framework_test", "-U", "framework_admin"]
with subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as substitution:
    substitution.stdin.write(
        f"BEGIN; ALTER INDEX {name} RENAME TO {name}_original; "
        f"ALTER INDEX {name}_replacement RENAME TO {name}; SELECT 'ready';\n")
    substitution.stdin.flush()
    assert select.select([substitution.stdout], [], [], 5)[0]
    assert substitution.stdout.readline().strip() == "ready"
    with subprocess.Popen([fixture, "blocked"], stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as reader:
        try:
            deadline = time.monotonic() + 4
            waiting = f"SELECT EXISTS(SELECT FROM pg_catalog.pg_locks WHERE relation={original} AND NOT granted)"
            while sql(waiting) != "t" and reader.poll() is None and time.monotonic() < deadline:
                time.sleep(0.04)
            assert sql(waiting) == "t", "rollback did not wait on the originally inspected index"
        finally:
            out, err = substitution.communicate("COMMIT;\n", timeout=8)
        assert substitution.returncode == 0, (out, err)
        out, err = reader.communicate(timeout=12)
        assert reader.returncode == 0, (out, err)
assert oid() == replacement and oid(name + "_original") == original and ledger() == "2"

sql(f"DROP INDEX {name}; ALTER INDEX {name}_original RENAME TO {name}")
run("rollback")
assert oid() == "" and ledger() == "1"
assert sql(f"SELECT count(*) FROM {table}") == "1"
run("apply")
assert oid() and ledger() == "2"
print("Guarded HNSW rollback preserved the migration ledger and replacement OIDs on mismatch and concurrent substitution.")
