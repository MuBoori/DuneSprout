"""Exercise bound JSONB queries and migration-owned GIN indexes on disposable PostgreSQL."""
import json
import os
import select
import time
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = Path(sys.argv[1]).resolve()


def run(mode):
    return subprocess.check_output([fixture, mode], text=True, timeout=20).strip()


def uses_index(node, expected):
    return node.get("Index Name") == expected or any(
        uses_index(child, expected) for child in node.get("Plans", []))


run("base")
psql("MIGRATION", """GRANT SELECT ON jsonb_records TO framework_app;
    INSERT INTO jsonb_records(details, optional_details) VALUES
      ('{"rare''key":"value"}',NULL), ('{"rare''key":"other"}',NULL),
      ('{"regular":1}','{"rare''key":"value"}'),
      ('{"regular":1}','{"rare''key":"other"}');
    INSERT INTO jsonb_records(details, optional_details)
      SELECT jsonb_build_object('regular', n), jsonb_build_object('regular', n)
      FROM generate_series(5,24000) AS n;""")
run("run")
add = run("add")
psql("MIGRATION", "CREATE TABLE jsonb_inherited () INHERITS (jsonb_records)")
psql("MIGRATION", add, "55000")
psql("MIGRATION", "DROP TABLE jsonb_inherited")
psql("MIGRATION", "ALTER TABLE jsonb_records ALTER COLUMN details DROP NOT NULL")
psql("MIGRATION", add, "55000")
psql("MIGRATION", "ALTER TABLE jsonb_records ALTER COLUMN details SET NOT NULL")
run("up")
psql("MIGRATION", "ANALYZE jsonb_records")
run("run")
for plan_mode in ("force_generic_plan", "force_custom_plan"):
    for mode, operand_type, value, index, rows in (
        ("key", "text", "'rare''key'", "jsonb_details_gin", 2),
        ("contains", "text", """'{"rare''key":"value"}'""", "jsonb_details_gin", 1),
        ("path", "text", """'{"rare''key":"value"}'""", "jsonb_optional_gin", 1),
    ):
        plan = json.loads(psql("APP", f"""SET plan_cache_mode={plan_mode};
            PREPARE lookup({operand_type}) AS {run(mode)};
            EXPLAIN (ANALYZE, FORMAT JSON) EXECUTE lookup({value});"""))[0]["Plan"]
        assert plan["Actual Rows"] == rows and uses_index(plan, index), (plan_mode, mode, plan)

drop = run("drop")
psql("MIGRATION", """ALTER INDEX jsonb_details_gin RENAME TO jsonb_original;
    CREATE TABLE other_jsonb(details jsonb NOT NULL);""")
for candidate in (
    "ON other_jsonb USING gin (details)",
    "ON jsonb_records USING btree (details)",
    "ON jsonb_records USING gin (details jsonb_path_ops)",
    "ON jsonb_records USING gin (optional_details)",
    "ON jsonb_records USING gin ((details || '{}'::jsonb))",
    "ON jsonb_records USING gin (details) WHERE id > 0",
    "ON jsonb_records USING gin (details) WITH (fastupdate=off)",
    "ON jsonb_records USING gin (details, optional_details)",
):
    psql("MIGRATION", "CREATE INDEX jsonb_details_gin " + candidate)
    psql("MIGRATION", drop, "55000")
    psql("MIGRATION", "DROP INDEX jsonb_details_gin")
psql("MIGRATION", "ALTER INDEX jsonb_original RENAME TO jsonb_details_gin")

# A failed second drop must roll back the first drop and retain both migration entries.
psql("MIGRATION", """ALTER INDEX jsonb_optional_gin RENAME TO jsonb_original;
    CREATE INDEX jsonb_optional_gin ON jsonb_records USING gin (optional_details jsonb_ops);""")
failed = subprocess.run([fixture, "rollback"], capture_output=True, text=True, timeout=20)
assert failed.returncode != 0
assert psql("MIGRATION", """SELECT to_regclass('jsonb_details_gin') IS NOT NULL
    AND to_regclass('jsonb_optional_gin') IS NOT NULL
    AND to_regclass('jsonb_original') IS NOT NULL
    AND (SELECT count(*) FROM framework_internal.framework_migrations) = 2""") == "t"
psql("MIGRATION", """DROP INDEX jsonb_optional_gin;
    ALTER INDEX jsonb_original RENAME TO jsonb_optional_gin;""")

# Change which table owns the name while the drop waits for the original index lock.
psql("MIGRATION", "CREATE INDEX jsonb_replacement ON other_jsonb USING gin (details)")
original_oid = int(psql("MIGRATION", "SELECT 'jsonb_details_gin'::regclass::oid"))
client = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
          "-v", "VERBOSITY=sqlstate", os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
with subprocess.Popen(client, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                      text=True) as rename:
    try:
        rename.stdin.write("""BEGIN;
            ALTER INDEX jsonb_details_gin RENAME TO jsonb_race_original;
            ALTER INDEX jsonb_replacement RENAME TO jsonb_details_gin;
            SELECT 'holding';
        """)
        rename.stdin.flush()
        assert select.select([rename.stdout], [], [], 5)[0] and rename.stdout.readline().strip() == "holding"
        with subprocess.Popen([*client, "-c", "SET application_name='jsonb_drop_race'; " + drop],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as dropping:
            try:
                deadline = time.monotonic() + 5
                while psql("ADMIN", f"""SELECT EXISTS (SELECT FROM pg_locks l
                    JOIN pg_stat_activity a USING (pid)
                    WHERE a.application_name='jsonb_drop_race' AND l.relation={original_oid}
                      AND l.mode='ShareUpdateExclusiveLock' AND NOT l.granted)""") != "t":
                    assert dropping.poll() is None and time.monotonic() < deadline
                    time.sleep(0.02)
                rename.stdin.write("COMMIT;\n\\q\n")
                rename.stdin.flush()
                assert rename.wait(timeout=5) == 0
                _, stderr = dropping.communicate(timeout=5)
                assert dropping.returncode and "55000" in stderr, stderr
            finally:
                if dropping.poll() is None:
                    dropping.terminate()
                    dropping.wait(timeout=5)
    finally:
        if rename.poll() is None:
            rename.terminate()
            rename.wait(timeout=5)
assert psql("MIGRATION", """SELECT count(*) FROM pg_index
    WHERE (indexrelid,indrelid) IN (('jsonb_race_original'::regclass,'jsonb_records'::regclass),
                                   ('jsonb_details_gin'::regclass,'other_jsonb'::regclass))""") == "2"
psql("MIGRATION", """DROP INDEX jsonb_details_gin;
    ALTER INDEX jsonb_race_original RENAME TO jsonb_details_gin;""")
run("rollback")
assert psql("MIGRATION", """SELECT to_regclass('jsonb_details_gin') IS NULL
    AND to_regclass('jsonb_optional_gin') IS NULL
    AND (SELECT count(*) FROM framework_internal.framework_migrations) = 1""") == "t"
run("run")
run("up")
run("run")
print("Verified bound JSONB correctness, generic/custom GIN plans, guarded rollback, name swap, and reapply.")
