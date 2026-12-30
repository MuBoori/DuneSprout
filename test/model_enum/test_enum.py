"""Exercise typed enum encoding and transaction receipts in a disposable cluster."""
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())


def run(action):
    return subprocess.check_output([fixture, action], text=True, timeout=15)


def sql(statement):
    return psql("MIGRATION", statement)


sql(run("ddl"))
sql("""GRANT SELECT,INSERT,UPDATE,DELETE ON enum_articles TO framework_app;
       INSERT INTO enum_articles DEFAULT VALUES""")
run("valid")
run("cursor")
run("multifield")
sql("""CREATE FUNCTION enum_change_secondary() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN NEW.review := 'draft'; RETURN NEW; END $$;
    CREATE TRIGGER enum_change_secondary BEFORE UPDATE ON enum_articles
    FOR EACH ROW EXECUTE FUNCTION enum_change_secondary()""")
run("multifield-mismatch")
assert sql("SELECT status,review IS NULL,metadata IS NULL,fw_revision FROM enum_articles WHERE id=1") == "draft|t|t|1"
sql("DROP TRIGGER enum_change_secondary ON enum_articles; DROP FUNCTION enum_change_secondary()")
assert sql("SELECT status,review IS NULL,fw_revision FROM enum_articles WHERE id=1") == "draft|t|1"
psql("MIGRATION", "UPDATE enum_articles SET status='unknown' WHERE id=1", error="23514")
psql("MIGRATION", "UPDATE enum_articles SET status=NULL WHERE id=1", error="23502")
sql("""CREATE FUNCTION enum_mutate_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.id = 1 THEN NEW.status := 'draft'; END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER enum_receipt BEFORE UPDATE ON enum_articles
  FOR EACH ROW EXECUTE FUNCTION enum_mutate_receipt()""")
run("changed")
assert sql("SELECT status,fw_revision FROM enum_articles WHERE id=1") == "draft|1"
check_constraints = sql("""SELECT conname FROM pg_constraint
  WHERE conrelid='public.enum_articles'::regclass
    AND contype='c' AND pg_get_constraintdef(oid) LIKE '%ANY%' ORDER BY conname""").splitlines()
assert len(check_constraints) == 2 and all(name.isidentifier() for name in check_constraints)
for name in check_constraints:
    sql(f'ALTER TABLE enum_articles DROP CONSTRAINT "{name}"')
sql("""CREATE OR REPLACE FUNCTION enum_mutate_receipt() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.id = 1 THEN NEW.status := 'unknown'; END IF;
  RETURN NEW;
END $$""")
run("corrupt")
assert sql("SELECT status,fw_revision FROM enum_articles WHERE id=1") == "draft|1"
sql("""DROP TRIGGER enum_receipt ON enum_articles;
UPDATE enum_articles SET status='unknown',review='unknown' WHERE id=1""")
run("unknown")
sql("UPDATE enum_articles SET status='draft' WHERE id=1")
rows_before = sql("SELECT count(*) FROM enum_articles")
run("projected-corruption")
assert sql("SELECT count(*) FROM enum_articles") == rows_before
assert sql("SELECT status,review FROM enum_articles WHERE id=1") == "draft|unknown"
sql("UPDATE enum_articles SET review=NULL WHERE id=1")
run("scopes")
print("Verified enum codecs and receipts, scoped snapshots and projections, rollback on a projected conversion error, and mutation across the read-scope boundary.")
