"""Check structure-first validation against the runtime role's actual SQL reads."""
import json
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = Path(sys.argv[1]).resolve()
psql("MIGRATION", """
    CREATE TABLE batch_source (id bigint PRIMARY KEY, available boolean NOT NULL);
    INSERT INTO batch_source VALUES (1,true), (2,false), (3,true);
    CREATE VIEW batch_visible_options AS SELECT id FROM batch_source WHERE available;
    GRANT SELECT ON batch_visible_options TO framework_app;
""")
psql("ADMIN", "ALTER ROLE framework_app SET log_statement='all'")
log = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"


def check(ids, expected, reads):
    start = log.stat().st_size
    wire = json.dumps([{"id": item} for item in ids])
    output = subprocess.check_output([fixture], input=wire + "\n", text=True, timeout=10)
    assert output.strip() == expected, (output, expected)
    with log.open("rb") as stream:
        stream.seek(start)
        observed = sum(b"SELECT" in line and b'"batch_visible_options"' in line and
                       (b"execute " in line or b"statement:" in line) for line in stream)
    assert observed == reads, (ids, observed, reads)


check([3, 1], "3,1", 2)
check([3, "1"], "invalid input", 0)
check([1, 3, 1], "invalid input", 0)
check([1, 2, 3], "ineligible 1", 2)
check([1, 4, 3], "ineligible 1", 2)
psql("MIGRATION", "REVOKE SELECT ON batch_visible_options FROM framework_app")
# PostgreSQL may reject a prepared query at parse time before it logs execution.
output = subprocess.check_output([fixture], input='[{"id":1}]\n', text=True, timeout=10)
assert output.strip() == "lookup unavailable"
print("Malformed and duplicate batches issued zero option queries. Ordered reads stopped on the first hidden or missing option, and grant loss propagated as a lookup failure.")
