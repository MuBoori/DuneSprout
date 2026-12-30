"""Exercise JSONB under an unprivileged application role on an owned server."""
import os
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())
schema = subprocess.check_output([fixture, "schema"], text=True, timeout=10)
assert "pg_catalog.octet_length(CAST" in schema and "JSONB" in schema
psql("MIGRATION", schema + """
 INSERT INTO test_jsonb DEFAULT VALUES;
 GRANT SELECT, INSERT(document,optional), UPDATE(document) ON test_jsonb TO framework_app;
 CREATE TABLE legacy_jsonb(id bigint, document jsonb);
 INSERT INTO legacy_jsonb VALUES (1,to_jsonb(repeat('x',65536))),
   (2,(repeat('[',17) || '0' || repeat(']',17))::jsonb);
 GRANT SELECT ON legacy_jsonb TO framework_app;
""")
assert psql("APP", "SELECT has_table_privilege('test_jsonb','DELETE,TRUNCATE,TRIGGER')") == "f"
psql("APP", "INSERT INTO test_jsonb(document) VALUES (to_jsonb(repeat('x',256)))", "23514")
psql("APP", "INSERT INTO test_jsonb(optional) VALUES ('true'::jsonb)", "23514")
psql("APP", "DELETE FROM test_jsonb", "42501")
psql("MIGRATION", """
 GRANT SELECT(id,body), INSERT(body), UPDATE(body) ON versioned_jsonb TO framework_app;
 CREATE FUNCTION public.jsonb_fixture() RETURNS trigger LANGUAGE plpgsql SET search_path=pg_catalog AS $$
 BEGIN
   CASE NEW.body ->> 'mode'
     WHEN 'equivalent' THEN NEW.body := jsonb_set(NEW.body,'{score}','1.5');
     WHEN 'tamper' THEN NEW.body := '{"altered":true}';
     WHEN 'erase' THEN NEW.body := NULL;
     ELSE NULL;
   END CASE;
   RETURN NEW;
 END $$;
 ALTER TABLE versioned_jsonb DROP CONSTRAINT versioned_jsonb_body_check;
 INSERT INTO versioned_jsonb(body) VALUES
   (to_jsonb(repeat('x',65536))), ((repeat('[',17) || '0' || repeat(']',17))::jsonb);
 CREATE TRIGGER jsonb_fixture BEFORE INSERT OR UPDATE ON versioned_jsonb
 FOR EACH ROW EXECUTE FUNCTION public.jsonb_fixture();
""")
subprocess.run([fixture, "test"], check=True, timeout=15, env=os.environ.copy())
