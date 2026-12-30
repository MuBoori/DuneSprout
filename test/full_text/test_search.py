"""Qualify full-text matching and generated GIN index plans on an owned server."""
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
def generated(mode):
    return subprocess.check_output([fixture, mode], text=True, timeout=10).strip()

psql("MIGRATION", """CREATE TABLE search_articles(id bigint PRIMARY KEY, body text);
    GRANT SELECT ON search_articles TO framework_app;
    INSERT INTO search_articles VALUES (1,'running foxes'), (2,'run with the fox'),
    (3,'fox runs'), (4,NULL);
    INSERT INTO search_articles SELECT n,'ordinary document' FROM generate_series(5,24000) n;""")
psql("MIGRATION", generated("ddl"))
psql("MIGRATION", "ANALYZE search_articles")
subprocess.run([fixture, "run"], check=True, timeout=20)
for mode in ("force_generic_plan", "force_custom_plan"):
    plan = json.loads(psql("APP", f"""SET plan_cache_mode={mode};
        PREPARE lookup(text) AS {generated("plan")};
        EXPLAIN (ANALYZE, FORMAT JSON) EXECUTE lookup('running foxes');"""))[0]["Plan"]
    def indexed(node):
        return node.get("Index Name") == "articles_body_search" or any(map(indexed, node.get("Plans", [])))
    assert plan["Actual Rows"] == 3 and indexed(plan), mode
drop = generated("drop")
psql("MIGRATION", """ALTER INDEX articles_body_search RENAME TO articles_body_search_original;
    CREATE TABLE other_articles(body text);
    ALTER TABLE search_articles ADD COLUMN alternative text""")
for candidate in (
    "ON other_articles USING gin (to_tsvector('pg_catalog.english'::regconfig, body))",
    "ON search_articles USING btree (body)",
    "ON search_articles USING gin (to_tsvector('pg_catalog.simple'::regconfig, body))",
    "ON search_articles USING gin (to_tsvector('pg_catalog.english'::regconfig, alternative))",
    "ON search_articles USING gin (to_tsvector('pg_catalog.english'::regconfig, body)) WHERE id > 0",
):
    psql("MIGRATION", "CREATE INDEX articles_body_search " + candidate)
    psql("MIGRATION", drop, "55000")
    assert psql("MIGRATION", """SELECT to_regclass('articles_body_search') IS NOT NULL
        AND to_regclass('articles_body_search_original') IS NOT NULL""") == "t"
    psql("MIGRATION", "DROP INDEX articles_body_search")
psql("MIGRATION", "ALTER INDEX articles_body_search_original RENAME TO articles_body_search")
# Hold the original name swap uncommitted so the rollback first observes the
# expected index, then has to recheck its identity after PostgreSQL waits.
psql("MIGRATION", """CREATE INDEX fts_race_replacement ON other_articles
    USING gin (to_tsvector('pg_catalog.english'::regconfig, body))""")
original_oid = int(psql("MIGRATION", "SELECT 'articles_body_search'::regclass::oid"))
client = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
          "-v", "VERBOSITY=sqlstate", os.environ["FRAMEWORK_TEST_MIGRATION_URI"]]
with subprocess.Popen(client, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                      text=True) as rename:
    try:
        rename.stdin.write("""BEGIN;
            ALTER INDEX articles_body_search RENAME TO articles_race_original;
            ALTER INDEX fts_race_replacement RENAME TO articles_body_search;
            SELECT 'holding';
        """)
        rename.stdin.flush()
        assert select.select([rename.stdout], [], [], 5)[0] and rename.stdout.readline().strip() == "holding"
        with subprocess.Popen([*client, "-c", "SET application_name='fts_drop_race'; " + drop],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as dropping:
            try:
                deadline = time.monotonic() + 5
                while psql("ADMIN", f"""SELECT EXISTS (SELECT FROM pg_locks l
                    JOIN pg_stat_activity a USING (pid)
                    WHERE a.application_name='fts_drop_race' AND l.relation={original_oid}
                      AND l.mode='ShareUpdateExclusiveLock' AND NOT l.granted)""") != "t":
                    assert dropping.poll() is None and time.monotonic() < deadline, "guarded drop did not wait on index"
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
    WHERE (indexrelid,indrelid) IN (('articles_race_original'::regclass,'search_articles'::regclass),
                                   ('articles_body_search'::regclass,'other_articles'::regclass))""") == "2"
psql("MIGRATION", """DROP INDEX articles_body_search;
    ALTER INDEX articles_race_original RENAME TO articles_body_search""")
psql("MIGRATION", drop)
assert psql("MIGRATION", "SELECT to_regclass('search_articles') IS NOT NULL AND to_regclass('articles_body_search') IS NULL") == "t"
print("Verified PostgreSQL English and simple configurations, phrase ordering, bounded terms, GIN plans and identity-checked rollback.")
