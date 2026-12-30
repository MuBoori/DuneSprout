"""Confirm framework connections preserve Unicode across ambient libpq settings."""
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
psql("ADMIN", "ALTER ROLE framework_app SET client_encoding = 'LATIN1'")
psql("MIGRATION", """CREATE VIEW encoding_probe AS SELECT
    current_setting('client_encoding')::text AS encoding, 'Ã©'::text AS label;
    GRANT SELECT ON encoding_probe TO framework_app""")
psql("ADMIN", "CREATE DATABASE legacy_text OWNER framework_migrator TEMPLATE template0 ENCODING 'SQL_ASCII'")
def legacy_uri(role):
    return os.environ[f"FRAMEWORK_TEST_{role}_URI"].replace("dbname=framework_test", "dbname=legacy_text")

client = [os.environ["FRAMEWORK_TEST_PSQL"], "-XwqAt", "-v", "ON_ERROR_STOP=1", legacy_uri("MIGRATION")]
subprocess.run([*client, "-c", """CREATE TABLE legacy_text(content text);
    GRANT SELECT, INSERT ON legacy_text TO framework_app;
    INSERT INTO legacy_text VALUES(convert_from(decode('c0af','hex'),'SQL_ASCII'));"""], check=True)
subprocess.run([sys.argv[1], "legacy"], env={**os.environ, "FRAMEWORK_LEGACY_TEST_URI": legacy_uri("APP")},
               check=True, timeout=15)
assert subprocess.check_output([*client, "-c", "SELECT count(*) FROM legacy_text"], text=True).strip() == "1"
for override in (None, "LATIN1", "SQL_ASCII"):
    env = os.environ.copy()
    env.pop("PGCLIENTENCODING", None)
    if override is not None:
        env["PGCLIENTENCODING"] = override
    subprocess.run([sys.argv[1]], env=env, check=True, timeout=15)
print("Verified fixed client encoding and exact Unicode text under role and environment overrides.")
