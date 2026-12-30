"""Qualified extension smoke and authorization controls on the harness-owned cluster."""
import json
import os
from pathlib import Path
import select
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())

def run(*args, env=None):
    try:
        return subprocess.check_output([fixture, *args], env=env, text=True, timeout=15)
    except subprocess.CalledProcessError:
        log = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"
        print("\n".join(line for line in log.read_text().splitlines() if "ERROR:" in line)[-3000:],
              file=sys.stderr)
        raise

run("unavailable")
psql("ADMIN", "CREATE SCHEMA unrelated_vector; CREATE EXTENSION vector WITH SCHEMA unrelated_vector VERSION '0.8.7'")
run("unavailable")
psql("ADMIN", "DROP EXTENSION vector; DROP SCHEMA unrelated_vector; CREATE ROLE vector_reader LOGIN; "
              "GRANT CONNECT ON DATABASE framework_test TO vector_reader")
psql("ADMIN", run("provision"))
psql("MIGRATION", run("ddl"))
psql("ADMIN", """
 INSERT INTO fixture_vectors(id,embedding) OVERRIDING SYSTEM VALUE VALUES
  (1,'[3,0,0]'),(2,'[0,4,0]'),(3,'[-2,0,0]'),(4,'[0,0,0]'),(5,'[2,0,0]');
 GRANT SELECT ON fixture_vectors TO framework_app,vector_reader;
 GRANT SELECT (embedding) ON tenant_vectors TO vector_reader;
 INSERT INTO fw_tenants DEFAULT VALUES; INSERT INTO fw_tenants DEFAULT VALUES;
 INSERT INTO fw_tenant_bindings(login_name,login_oid,tenant_id,active,lock_slot)
 SELECT rolname,oid,1,true,0 FROM pg_roles WHERE rolname='vector_reader';
 INSERT INTO tenant_vectors(tenant_id,label,embedding) VALUES
  (1,'visible','[2,0,0]'),(2,'hidden','[1,0,0]');
 ANALYZE fixture_vectors;
""")
assert psql("ADMIN", "SELECT extversion FROM pg_extension WHERE extname='vector'") == "0.8.7"
assert psql("APP", "SELECT has_schema_privilege(CURRENT_USER,'fw_vector','CREATE')") == "f"
assert psql("APP", "SELECT has_column_privilege(CURRENT_USER,'fixture_vectors','embedding','UPDATE')") == "f"
psql("ADMIN", "GRANT CREATE ON SCHEMA fw_vector TO framework_app")
run("unavailable")
psql("ADMIN", "REVOKE CREATE ON SCHEMA fw_vector FROM framework_app")
print(run("public").strip())
tenant_uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                                dbname="framework_test",user="vector_reader"))
print(run("tenant",env=dict(os.environ,VECTOR_TENANT_URI=tenant_uri)).strip())
psql("MIGRATION", """ALTER TABLE tenant_vectors DROP CONSTRAINT tenant_vectors_pkey;
  CREATE UNIQUE INDEX scoped_vector_key ON tenant_vectors (tenant_id,id)""")
psql("ADMIN", "GRANT SELECT ON tenant_vectors TO framework_app")
run("tenant-keyed-only")
run("tenant-keyed-only", env=dict(os.environ,VECTOR_TENANT_URI=tenant_uri))
psql("MIGRATION", """ALTER TABLE fixture_vectors DROP CONSTRAINT fixture_vectors_pkey;
  CREATE UNIQUE INDEX partial_vector_key ON fixture_vectors (id) WHERE id > 1""")
psql("ADMIN", """INSERT INTO fixture_vectors(id,embedding) OVERRIDING SYSTEM VALUE
  VALUES (1,'[3,0,0]')""")
run("unkeyed")
psql("ADMIN", """DELETE FROM fixture_vectors WHERE ctid IN
  (SELECT ctid FROM fixture_vectors WHERE id=1 LIMIT 1)""")
psql("MIGRATION", """DROP INDEX partial_vector_key;
  ALTER TABLE fixture_vectors ADD PRIMARY KEY (id)""")
print("Exact LIMIT 1 refused duplicate identities behind a partial unique index. Scoped-only keys passed only inside tenant access.")

def names(node):
    found = [node["Index Name"]] if "Index Name" in node else []
    return found + [name for child in node.get("Plans",[]) for name in names(child)]

def check_plan(mode, radius):
    rendered_request = run("sql", mode, *(["radius"] if radius is not None else [])).strip()
    _, delimiter, query = rendered_request.partition("{|")
    assert delimiter and query.endswith("|}"), rendered_request
    query = query[:-2]
    assert all(slot in query for slot in ("$1","$2","$3")), query
    bound = "NULL" if radius is None else str(radius)
    rendered = psql("APP", "SET enable_seqscan=off; "
                    f"PREPARE vector_plan(text,bigint,float8) AS {query}; "
                    f"EXPLAIN (FORMAT JSON) EXECUTE vector_plan('[1,0,0]',NULL,{bound})")
    observed = names(json.loads(rendered)[0]["Plan"])
    if mode == "exact":
        assert not any("hnsw" in name for name in observed),observed
    else:
        assert f"fixture_vectors_hnsw_{mode}" in observed,observed
    print(f"{mode}: {observed}")

for mode in ("exact","l2","cosine"):
    for radius in (None, 0, 1):
        check_plan(mode, radius)

def next_line(child, text):
    assert select.select([child.stdout], [], [], 7)[0] and child.stdout.readline().strip() == text


with subprocess.Popen([fixture, "catalog-recheck"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as child:
    try:
        next_line(child, "ready")
        psql("ADMIN", "REVOKE USAGE ON SCHEMA fw_vector FROM framework_app")
        child.stdin.write("revoked\n")
        child.stdin.flush()
        next_line(child, "denied")
        psql("ADMIN", "GRANT USAGE ON SCHEMA fw_vector TO framework_app")
        child.stdin.write("regranted\n")
        child.stdin.flush()
        next_line(child, "recovered")
        psql("ADMIN", "CREATE SCHEMA relocated_vector; ALTER EXTENSION vector SET SCHEMA relocated_vector")
        out, err = child.communicate("moved\n", timeout=10)
        assert child.returncode == 0, (out, err)
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=5)
print("Missing extension and unapproved schema or role were refused. Live readers rechecked schema grants and extension relocation.")
