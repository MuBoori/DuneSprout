"""Verify bounded SQL set queries on a disposable cluster using a read-only role."""
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
psql("MIGRATION", """
 CREATE TABLE union_a(id bigint PRIMARY KEY, label text, payload jsonb NOT NULL);
 CREATE TABLE union_b(id bigint PRIMARY KEY, label text, payload jsonb NOT NULL);
 INSERT INTO union_a VALUES (1,'a','1.500'),(2,NULL,'2'),(3,'a','10'),(4,'x','4');
 INSERT INTO union_b VALUES (101,'b','1.5'),(102,NULL,'2'),(103,'a','10'),(104,'z','4'),(105,'a','10');
 ALTER TABLE union_a ADD COLUMN match_id bigint;
 ALTER TABLE union_b ADD COLUMN match_id bigint;
 UPDATE union_a SET match_id=id;
 UPDATE union_b SET match_id=id-100 WHERE id<=103;
 ALTER TABLE union_a ADD COLUMN backup text NOT NULL DEFAULT 'éTé';
 UPDATE union_a SET backup=repeat('ø',17) WHERE id=4;
 ALTER TABLE union_a ADD COLUMN outer_flag boolean DEFAULT TRUE;
 ALTER TABLE union_b ADD COLUMN secret text NOT NULL DEFAULT 'private';
 GRANT SELECT ON union_a TO framework_app;
 GRANT SELECT (id,label,payload,match_id) ON union_b TO framework_app;
""")
assert psql("APP", "SELECT has_table_privilege('union_b','INSERT,UPDATE,DELETE')") == "f"
subprocess.run([sys.argv[1]], check=True, timeout=15)
