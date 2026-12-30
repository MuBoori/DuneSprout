"""Public relation reads against owned PostgreSQL, including actual statement counts."""
from pathlib import Path
import os
import subprocess
import sys
sys.path.insert(0,str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql,require_owned_environment
require_owned_environment()
fixture=str(Path(sys.argv[1]).resolve())
psql("MIGRATION","""CREATE TABLE relation_authors(id bigint PRIMARY KEY);
CREATE TABLE relation_books(id bigint PRIMARY KEY, author_id bigint, title text);
CREATE TABLE relation_bios(id bigint PRIMARY KEY, author_id bigint);
CREATE TABLE relation_credits(id bigint PRIMARY KEY, author_id bigint NOT NULL, book_id bigint NOT NULL, position bigint NOT NULL);
CREATE TABLE relation_events(id bigint PRIMARY KEY, kind text NOT NULL,author_id bigint,book_id bigint);
INSERT INTO relation_authors VALUES (1),(2),(3);
INSERT INTO relation_books VALUES (5,2,'other'),(2,1,'second'),(1,1,'first'),(3,1,'third'),(4,NULL,'orphan');
INSERT INTO relation_bios VALUES (1,1);
INSERT INTO relation_credits VALUES (1,1,2,13),(2,1,1,8);
INSERT INTO relation_events VALUES (1,'author',1,NULL),(2,'book',NULL,2),(3,'future',1,2),
(4,'book',1,NULL),(5,'AUTHOR',1,NULL);
GRANT SELECT ON relation_authors,relation_books,relation_bios,relation_credits,relation_events TO framework_app;""")
psql("MIGRATION",subprocess.check_output([fixture,"constraints"],text=True,timeout=5))
psql("ADMIN","ALTER ROLE framework_app SET log_statement='all'")
log=Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent/"server.log"
start=log.stat().st_size
subprocess.run([fixture,"read"],check=True,timeout=15)
with log.open("rb") as inp:
    inp.seek(start)
    emitted=sum(b"WITH args AS (SELECT" in line for line in inp)
assert emitted==13, emitted
start=log.stat().st_size
subprocess.run([fixture,"compare-queries"],check=True,timeout=15)
with log.open("rb") as inp:
    inp.seek(start)
    statements=[line for line in inp if b"WITH args AS (SELECT" in line]
assert len(statements)==5, len(statements)
print("The same four parent groups used one eager query or four individually measured lazy queries")
psql("MIGRATION", """ALTER TABLE relation_authors ADD COLUMN fw_deleted_ms bigint;
    ALTER TABLE relation_books ADD COLUMN fw_deleted_ms bigint;
    UPDATE relation_authors SET fw_deleted_ms=1 WHERE id=3;
    UPDATE relation_books SET fw_deleted_ms=1 WHERE id=2;
    INSERT INTO relation_books VALUES (8,1,'first',NULL);
    INSERT INTO relation_credits VALUES (3,2,3,13)""")
start = log.stat().st_size
subprocess.run([fixture,"filter"],check=True,timeout=15)
with log.open("rb") as inp:
    inp.seek(start)
    filters = [line for line in inp if b"WITH fw_related AS NOT MATERIALIZED" in line]
assert len(filters) == 9, len(filters)
print("Each reviewed parent existence or absence filter executed one PostgreSQL statement.")
psql("MIGRATION", "INSERT INTO relation_authors(id) VALUES (4)")
for minimum, expected in ((1, ["1|3", "2|1", "4|0"]), (5, ["1|1", "2|1", "4|0"])):
    oracle = psql("MIGRATION", f"""SELECT a.id, count(b.id)
      FROM relation_authors a LEFT JOIN relation_books b
        ON b.author_id=a.id AND b.id >= {minimum} AND b.fw_deleted_ms IS NULL
      WHERE a.fw_deleted_ms IS NULL GROUP BY a.id ORDER BY a.id""").splitlines()
    assert oracle == expected, oracle
start = log.stat().st_size
subprocess.run([fixture, "thresholds"], check=True, timeout=15)
with log.open("rb") as inp:
    inp.seek(start)
    thresholds = [line for line in inp if b"WITH fw_related AS NOT MATERIALIZED" in line]
assert len(thresholds) == 73, len(thresholds)
assert sum(b" AND EXISTS (SELECT" in line and b"OFFSET" not in line for line in thresholds) == 6
assert sum(b" AND NOT EXISTS (SELECT" in line and b"OFFSET" not in line for line in thresholds) == 6
assert any(b"LIMIT 1 OFFSET 1000" in line for line in thresholds)
assert any(b"LIMIT 1001" in line and b"count(*)" in line for line in thresholds)
print("Threshold selectors matched exact grouped PostgreSQL counts and spent one statement each.")
psql("MIGRATION","ALTER TABLE relation_bios DROP CONSTRAINT relation_unique_bio; INSERT INTO relation_bios VALUES (2,1)")
subprocess.run([fixture,"duplicate"],check=True,timeout=15)
print("Thirteen actual SELECTs across eager, nested, lazy and budget controls; missing and duplicate one-to-one, nullable belongs-to, ordered fanout and scope isolation passed")
