"""Exercise keyset pages against a disposable, separately granted relation."""
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-") and socket.name == "socket"
sql = """CREATE TABLE page_items (id bigint PRIMARY KEY, owner_id bigint NOT NULL, score bigint NOT NULL);
CREATE INDEX page_items_by_score ON page_items(owner_id, score, id);
INSERT INTO page_items VALUES (1,7,1),(2,7,1),(3,7,1),(4,7,2),(5,7,3),(6,8,1);
GRANT SELECT, INSERT, DELETE ON page_items TO framework_app;"""
subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
                os.environ["FRAMEWORK_TEST_MIGRATION_URI"]], input=sql, text=True, check=True)
admin = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
         "-h", str(socket), "-U", "framework_admin"]
subprocess.run(admin + ["-d", "postgres", "-c", "CREATE DATABASE page_other"], check=True)
subprocess.run(admin + ["-d", "page_other"], input=sql, text=True, check=True)
other = "postgresql:///?" + urlencode(dict(host=str(socket), dbname="page_other", user="framework_app"))
subprocess.run([Path(sys.argv[1]).resolve()], check=True, env=dict(os.environ, PAGE_OTHER_URI=other))
