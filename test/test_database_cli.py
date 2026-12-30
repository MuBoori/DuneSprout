from concurrent.futures import ThreadPoolExecutor
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from urllib.parse import urlencode

from discovery_schema import DiscoverySchema
from catalog_output_checks import qualify_catalog_output

CLI = str(pathlib.Path(sys.argv.pop()).resolve())
TABLE_SCHEMA = DiscoverySchema(json.loads(
    (pathlib.Path(__file__).resolve().parents[1] / "docs/db-table-v1.schema.json").read_text()))

SHOW_SCHEMA = DiscoverySchema(json.loads(
    (pathlib.Path(__file__).resolve().parents[1] / "docs/db-show-v1.schema.json").read_text()))

SCAFFOLD_SCHEMA = DiscoverySchema(json.loads(
    (pathlib.Path(__file__).resolve().parents[1] / "docs/make-migration-output-v1.schema.json").read_text()))

MIGRATION_SCHEMA = DiscoverySchema(json.loads(
    (pathlib.Path(__file__).resolve().parents[1] / "docs/migrate-output-v1.schema.json").read_text()))

NOTES_SCHEMA = DiscoverySchema(json.loads(
    (pathlib.Path(__file__).resolve().parents[1] / "docs/notes-output-v2.schema.json").read_text()))

class DatabaseCliTests(unittest.TestCase):
    def setUp(self):
        self.env = dict(os.environ, FRAMEWORK_ENV="test",
                        FRAMEWORK_DATABASE_URL=os.environ["FRAMEWORK_TEST_APP_URI"],
                        FRAMEWORK_MIGRATION_DATABASE_URL=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])

    def command(self, *args, env=None, cwd=None, code=0, ok=None):
        r = subprocess.run([CLI, *args, "--json"], env=env or self.env, cwd=cwd,
                           text=True, capture_output=True, timeout=20)
        self.assertEqual(r.returncode, code, r.stdout + r.stderr)
        data = json.loads(r.stdout)
        self.assertEqual(data["schema_version"], 1)
        self.assertEqual(data["ok"], code == 0 if ok is None else ok)
        self.assertNotIn("postgresql://", r.stdout + r.stderr)
        if args[0].startswith("notes:"):
            self.assertTrue(NOTES_SCHEMA.accepts(data), args[0])
        if args[0] == "db:table" and code == 0:
            self.assertTrue(TABLE_SCHEMA.accepts(data))
        if args[0] == "db:show" and code == 0:
            self.assertTrue(SHOW_SCHEMA.accepts(data))
        if args[0] in ("make:migration", "make:migration:preview") and code == 0:
            self.assertTrue(SCAFFOLD_SCHEMA.accepts(data))
        if args[0] in ("migrate", "migrate:status", "migrate:rollback"):
            self.assertTrue(MIGRATION_SCHEMA.accepts(data), data)
        return data

    def psql_migration(self, statement):
        result = subprocess.run([os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt",
            "-v", "ON_ERROR_STOP=1", self.env["FRAMEWORK_MIGRATION_DATABASE_URL"]],
            input=statement, text=True, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout.strip()

    def grant_notes(self):
        self.psql_migration("GRANT SELECT, INSERT, UPDATE, DELETE ON public.notes TO framework_app; "
                            "GRANT USAGE, SELECT ON SEQUENCE public.notes_id_seq TO framework_app;")

    def test_catalog_operation_contracts(self):
        self.psql_migration("""CREATE TABLE schema_v2_fixture(id bigint PRIMARY KEY, label text);
                              GRANT SELECT (id,label) ON schema_v2_fixture TO framework_app""")
        try:
            qualify_catalog_output(
                lambda args, settings, status: self.command(*args, env=settings, code=status),
                self.env, table="schema_v2_fixture", index="schema_v2_fixture_pkey",
                admin_uri=os.environ["FRAMEWORK_TEST_ADMIN_URI"], newest="v4")
        finally:
            self.psql_migration("DROP TABLE schema_v2_fixture")

    def test_column_pages(self):
        result = self.command("db:columns", "absent_table")["data"]
        self.assertEqual(result, {"schema": "public", "table": "absent_table", "columns": [], "next_after": None})
        boundary = "c062" + "ü" * 29 + "a"  # 63 UTF-8 bytes
        names = sorted([f"c{n:03d}" for n in range(300)] + [boundary, "ü"])
        fields = ",".join(f'"{name}" integer' for name in reversed(names))
        self.psql_migration(f"CREATE TABLE page_columns ({fields}); GRANT SELECT ON page_columns TO framework_app")
        try:
            contract = DiscoverySchema(self.command("schema", "db-columns-v1")["data"]["document"])
            def page(*args):
                response = self.command("db:columns", "page_columns", *args)
                self.assertTrue(contract.accepts(response))
                return response["data"]
            rows, cursors = [], []
            data = page()
            while True:
                batch = [column["name"] for column in data["columns"]]
                rows.extend(batch)
                if data["next_after"] is None:
                    break
                self.assertEqual(len(batch), 64)
                self.assertEqual(data["next_after"], batch[-1])
                self.assertNotIn(batch[-1], cursors)
                cursors.append(batch[-1])
                data = page("--after", batch[-1])
            self.assertEqual(rows, names)
            self.assertEqual(len(cursors), 4)
            self.assertEqual(cursors[0], boundary)
            # The next page may be requested after a column has disappeared.
            self.psql_migration(f'ALTER TABLE page_columns DROP COLUMN "{boundary}"')
            self.assertEqual(page("--after", boundary)["columns"][0]["name"], "c063")
            self.psql_migration('REVOKE SELECT ON page_columns FROM framework_app; '
                                'GRANT SELECT ("ü") ON page_columns TO framework_app')
            self.assertEqual([c["name"] for c in page("--after", cursors[0])["columns"]], ["ü"])
            self.assertEqual(page("--after", "ü")["columns"], [])
            self.psql_migration('REVOKE SELECT ("ü") ON page_columns FROM framework_app')
            visible = ",".join(names[:63] + ["c063"])
            self.psql_migration(f"GRANT SELECT ({visible}) ON page_columns TO framework_app")
            exact = page()
            self.assertEqual(len(exact["columns"]), 64)
            self.assertIsNone(exact["next_after"])
            self.psql_migration(f"REVOKE SELECT ({visible}) ON page_columns FROM framework_app")
            self.assertEqual(page()["columns"], [])
            no_config = {k:v for k,v in self.env.items() if k != "FRAMEWORK_DATABASE_URL"}
            self.assertEqual(self.command("db:columns", "page_columns", "--after", "ü"*32,
                                          env=no_config, code=2)["error"]["code"], "invalid_column_cursor")
        finally:
            self.psql_migration("DROP TABLE page_columns")

    def test_visible_index_pages(self):
        table = "index_pages"
        self.psql_migration("CREATE TABLE index_pages (id integer PRIMARY KEY, secret integer);"
                            "GRANT SELECT (id) ON index_pages TO framework_app")
        try:
            names = [f"ix_{n:03}" for n in range(65)] + ["尾"]
            def create_index(name):
                kind = "UNIQUE INDEX" if name == "ix_007" else "INDEX"
                return f'CREATE {kind} "{name}" ON index_pages(id)'
            self.psql_migration(";".join(map(create_index, names)))
            self.psql_migration("CREATE INDEX with_include ON index_pages(id) INCLUDE(secret);"
                                "CREATE INDEX partial_ix ON index_pages(id) WHERE secret > 0;"
                                "CREATE INDEX expression_ix ON index_pages((id+1))")
            def page(*args):
                return self.command("db:indexes", table, *args)["data"]
            first = page()
            entries = first["indexes"]
            expected = sorted(names + ["index_pages_pkey"])
            self.assertEqual([row["name"] for row in entries], expected[:64])
            self.assertEqual(entries[0], {"name":"index_pages_pkey", "unique":True, "primary":True})
            self.assertIn({"name":"ix_007", "unique":True, "primary":False}, entries)
            self.assertIn({"name":"ix_008", "unique":False, "primary":False}, entries)
            self.assertEqual(first["next_after"], expected[63])
            remaining = page("--after", first["next_after"])
            self.assertIsNone(remaining["next_after"])
            self.assertEqual([row["name"] for row in remaining["indexes"]], expected[64:])
            self.assertEqual(page("--after", "尾")["indexes"], [])
            self.psql_migration("GRANT SELECT(secret) ON index_pages TO framework_app")
            self.assertIn("with_include", [r["name"] for r in page("--after","ix_064")["indexes"]])
            self.assertNotIn("partial_ix", [r["name"] for r in page("--after","ix_064")["indexes"]])
            self.psql_migration("GRANT SELECT ON index_pages TO framework_app")
            self.assertIn("partial_ix", [r["name"] for r in page("--after","ix_064")["indexes"]])
            self.assertEqual(page()["indexes"][0]["name"], "expression_ix")
            self.psql_migration("REVOKE SELECT ON index_pages FROM framework_app;"
                                "REVOKE SELECT(id,secret) ON index_pages FROM framework_app")
            self.assertEqual(page("--after", first["next_after"])["indexes"], [])
            absent = self.command("db:indexes","missing_index_table")["data"]
            self.assertEqual(absent["indexes"], [])
            bad_env = {k:v for k,v in self.env.items() if k != "FRAMEWORK_DATABASE_URL"}
            self.assertEqual(self.command("db:indexes",table,"--after","尾"*22,env=bad_env,code=2)
                             ["error"]["code"], "invalid_index_cursor")
            contract = DiscoverySchema(self.command("schema","db-indexes-v1",env=bad_env)["data"]["document"])
            empty_response = self.command("db:indexes", table)
            self.assertTrue(contract.accepts(empty_response))
            self.assertTrue(contract.accepts({**empty_response, "data":first}))
            for unexpected in ("expression", "predicate", "sql"):
                row = {**entries[0], unexpected:"unpublished"}
                self.assertFalse(contract.accepts({**empty_response, "data":{**first, "indexes":[row]}}))
        finally:
            self.psql_migration("DROP TABLE index_pages")

    def test_index_presence(self):
        clean = {k: v for k, v in self.env.items() if k != "FRAMEWORK_MIGRATION_DATABASE_URL"}
        no_config = {k: v for k, v in clean.items() if k != "FRAMEWORK_DATABASE_URL"}
        self.assertEqual(self.command("db:has-index", "public.ix_cli_table", "ix_cli_index",
                                      env=no_config, code=2)["error"]["code"], "invalid_table")
        self.assertEqual(self.command("db:has-index", "ix_cli_table", "public.ix_cli_index",
                                      env=no_config, code=2)["error"]["code"], "invalid_index")
        self.psql_migration("""CREATE TABLE public.ix_cli_table (visible int, hidden text);
            CREATE INDEX ix_cli_index ON public.ix_cli_table (visible) INCLUDE (hidden);
            GRANT SELECT (visible) ON public.ix_cli_table TO framework_app""")
        try:
            def presence(table, index):
                return self.command("db:has-index", table, index, env=clean)
            absent = presence("ix_cli_table", "absent_index")
            self.assertEqual(absent, {"schema_version": 1, "operation": "db:has-index", "ok": True,
                                      "data": {"present": False}})
            self.assertEqual(presence("ix_cli_table", "ix_cli_index"), absent)
            self.assertEqual(presence("absent_table", "ix_cli_index"), absent)
            self.psql_migration("GRANT SELECT (hidden) ON public.ix_cli_table TO framework_app")
            present = presence("ix_cli_table", "ix_cli_index")
            self.assertEqual(present, {**absent, "data": {"present": True}})
            schema = self.command("schema", "db-has-index-v1", env=no_config)["data"]["document"]
            self.assertTrue(DiscoverySchema(schema).accepts(present))
            self.assertTrue(DiscoverySchema(schema).accepts(absent))
            self.assertFalse(DiscoverySchema(schema).accepts({**present, "data": {"present": True, "index": "private"}}))
            self.psql_migration("REVOKE SELECT (hidden) ON public.ix_cli_table FROM framework_app")
            self.assertEqual(presence("ix_cli_table", "ix_cli_index"), absent)
        finally:
            self.psql_migration("DROP TABLE public.ix_cli_table")

    def test_table_inspection_grants(self):
        clean = {k:v for k,v in self.env.items() if k != "FRAMEWORK_MIGRATION_DATABASE_URL"}
        self.psql_migration("""CREATE TABLE public.catalog_fixture
            (visible bigint NOT NULL, hidden text DEFAULT 'private default', optional text);
            COMMENT ON COLUMN public.catalog_fixture.visible IS 'private comment';
            INSERT INTO public.catalog_fixture VALUES (1, 'private row', NULL);
            GRANT SELECT(visible, optional), UPDATE(hidden) ON public.catalog_fixture TO framework_app;
            CREATE VIEW public.catalog_view AS SELECT visible FROM public.catalog_fixture;
            GRANT SELECT ON public.catalog_view TO framework_app""")
        try:
            result = self.command("db:table", "catalog_fixture", env=clean)["data"]
            self.assertEqual(result, {"schema":"public", "table":"catalog_fixture", "columns":[
                {"name":"visible", "type_schema":"pg_catalog", "type":"int8", "column_not_null":True},
                {"name":"optional", "type_schema":"pg_catalog", "type":"text", "column_not_null":False}]})
            self.psql_migration("REVOKE SELECT(visible, optional) ON public.catalog_fixture FROM framework_app")
            hidden = self.command("db:table", "catalog_fixture", env=clean, code=4)["error"]
            missing = self.command("db:table", "absent_table", env=clean, code=4)["error"]
            self.assertEqual(hidden, missing)
            self.assertEqual(self.command("db:table", "catalog_view", env=clean, code=4)["error"], missing)
            self.assertEqual(hidden["code"], "not_found")
            no_config = {k:v for k,v in clean.items() if k != "FRAMEWORK_DATABASE_URL"}
            self.assertEqual(self.command("db:table", "public.catalog_fixture", env=no_config,
                                          code=2)["error"]["code"], "invalid_table")
        finally:
            self.psql_migration("DROP VIEW public.catalog_view; DROP TABLE public.catalog_fixture")

    def test_catalog_schema_and_name_visibility(self):
        self.psql_migration("""CREATE TABLE public.zz_visibility(v int);
            CREATE TABLE public."zz_visibility.Mixed"(v int);
            CREATE VIEW public.zz_visibility_view AS SELECT v FROM public.zz_visibility;
            GRANT SELECT ON public.zz_visibility, public."zz_visibility.Mixed",
                public.zz_visibility_view TO framework_app""")
        try:
            clean = {k:v for k,v in self.env.items() if k != "FRAMEWORK_MIGRATION_DATABASE_URL"}
            def listing():
                return self.command("db:show", "--after", "zz_visibilit", env=clean)["data"]["tables"]
            self.assertEqual(listing(), ["zz_visibility"])
            self.psql_migration("REVOKE USAGE ON SCHEMA public FROM framework_app")
            self.assertEqual(listing(), [])
        finally:
            self.psql_migration("""GRANT USAGE ON SCHEMA public TO framework_app;
                DROP VIEW public.zz_visibility_view;
                DROP TABLE public.zz_visibility, public."zz_visibility.Mixed" """)

    def test_catalog_effective_role_and_quoted_column_visibility(self):
        psql = os.environ["FRAMEWORK_TEST_PSQL"]

        def execute(role, statement):
            result = subprocess.run([psql, "-XqwAt", "-v", "ON_ERROR_STOP=1",
                                     os.environ[f"FRAMEWORK_TEST_{role}_URI"]],
                                    input=statement, text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            return result.stdout.strip()

        execute("ADMIN", "CREATE ROLE catalog_reader NOLOGIN; GRANT catalog_reader TO framework_app")
        try:
            self.psql_migration("""CREATE SCHEMA catalog_types;
                REVOKE ALL ON SCHEMA catalog_types FROM PUBLIC;
                CREATE DOMAIN catalog_types.private_label AS text;
                REVOKE USAGE ON DOMAIN catalog_types.private_label FROM PUBLIC;
                CREATE TABLE public.zz_role_catalog ("Résumé" catalog_types.private_label, hidden int);
                INSERT INTO public.zz_role_catalog VALUES ('approved',1);
                REVOKE USAGE ON SCHEMA public FROM framework_app;
                GRANT USAGE ON SCHEMA public TO catalog_reader;
                GRANT SELECT("Résumé"), UPDATE(hidden) ON public.zz_role_catalog TO catalog_reader""")
            self.assertEqual(execute("APP", 'SELECT "Résumé" FROM public.zz_role_catalog'), "approved")
            self.assertEqual(self.command("db:table", "zz_role_catalog")["data"]["columns"], [
                {"name":"Résumé","type_schema":"catalog_types","type":"private_label","column_not_null":False}])
            self.assertEqual(self.command("db:show", "--after", "zz_role")["data"]["tables"], ["zz_role_catalog"])
            execute("ADMIN", "REVOKE catalog_reader FROM framework_app")
            self.assertEqual(self.command("db:table", "zz_role_catalog", code=4)["error"]["code"], "not_found")
            self.assertEqual(self.command("db:show", "--after", "zz_role")["data"]["tables"], [])
        finally:
            self.psql_migration("""GRANT USAGE ON SCHEMA public TO framework_app;
                 REVOKE USAGE ON SCHEMA public FROM catalog_reader;
                 DROP TABLE IF EXISTS public.zz_role_catalog;
                 DROP DOMAIN IF EXISTS catalog_types.private_label;
                 DROP SCHEMA IF EXISTS catalog_types""")
            execute("ADMIN", "DROP ROLE catalog_reader")

    def test_catalog_pages_recheck_permissions(self):
        names = [f"zz_catalog_{i:02}" for i in range(35)]
        statements = [f"CREATE TABLE public.{n}(v int); GRANT SELECT(v) ON public.{n} TO framework_app"
                      for n in names]
        self.psql_migration(";".join(statements))
        try:
            self.psql_migration("REVOKE SELECT(v) ON public.zz_catalog_01 FROM framework_app; "
                                "GRANT UPDATE(v) ON public.zz_catalog_01 TO framework_app")
            first = self.command("db:show", "--after", "zz_catalog")["data"]
            self.assertEqual(first, {"schema":"public", "tables":[names[0], *names[2:33]],
                                     "next_after":names[32]})
            self.psql_migration("REVOKE SELECT(v) ON public.zz_catalog_33 FROM framework_app")
            second = self.command("db:show", "--after", first["next_after"])["data"]
            self.assertEqual(second, {"schema":"public", "tables":[names[34]], "next_after":None})
            self.assertEqual(self.command("db:table", second["tables"][0])["data"]["table"], names[34])
            self.assertEqual(self.command("db:show", "--after", names[-1])["data"]["tables"], [])
            self.assertIn(names[0], self.command("db:show")["data"]["tables"])
            self.assertEqual(self.command("db:show", "--after", "public.t", code=2)["error"]["code"],
                             "invalid_table")
        finally:
            self.psql_migration("DROP TABLE " + ",".join("public." + n for n in names))

    def test_table_inspection_bounds(self):
        fields = ", ".join("f" + str(i) + " int" for i in range(256))
        self.psql_migration("CREATE TABLE public.wide_catalog (" + fields + ") PARTITION BY HASH(f0); "
                            "GRANT SELECT ON public.wide_catalog TO framework_app")
        try:
            columns = self.command("db:table", "wide_catalog")["data"]["columns"]
            self.assertEqual([c["name"] for c in columns], ["f" + str(i) for i in range(256)])
            self.psql_migration("ALTER TABLE public.wide_catalog ADD COLUMN overflow int")
            self.assertEqual(self.command("db:table", "wide_catalog", code=4)["error"]["code"],
                             "invalid_database_value")
            self.psql_migration("ALTER TABLE public.wide_catalog DROP COLUMN f1")
            names = [c["name"] for c in self.command("db:table", "wide_catalog")["data"]["columns"]]
            self.assertEqual(len(names), 256)
            self.assertNotIn("f1", names)
            self.assertEqual(names[-1], "overflow")
        finally:
            self.psql_migration("DROP TABLE public.wide_catalog")

    def test_migration_contract_rejects_contradictory_results(self):
        identity = {"name":"first", "version":"20261205000001", "checksum":"0"*64}
        def accepts(operation, row):
            return MIGRATION_SCHEMA.accepts({"schema_version":1, "operation":operation,
                                             "ok":True, "data":[row]})
        for operation, opposite in [("migrate", "down"), ("migrate:rollback", "up")]:
            self.assertFalse(accepts(operation, dict(identity, direction=opposite, sql=["SELECT 1"])))
        for state, batch in [("pending", 1), ("applied", None), ("applied", 0)]:
            self.assertFalse(accepts("migrate:status", dict(identity, state=state, batch=batch)))
        self.assertFalse(accepts("migrate:status", dict(identity, state="pending", batch=None, body="extra")))

    def test_lifecycle_and_crud(self):
        names = ["create_notes", "create_account_login", "create_queue_storage", "create_work_items", "create_event_delivery", "add_recipient_session_lock", "create_notification_inbox", "create_tenant_storage", "create_work_retries"]
        versions = ["20261203000001", "20261204010000", "20261204020000", "20261204020001", "20261204030000", "20261204035959", "20261204040000", "20261204050000", "20261204060000"]
        def status():
            rows = self.command("migrate:status")["data"]
            self.assertEqual([row["version"] for row in rows], versions)
            return [row["state"] for row in rows]

        preview = self.command("migrate", "--step", "--pretend")["data"]
        self.assertEqual([step["name"] for step in preview], names)
        self.assertIn('CREATE TABLE "public"."notes"', preview[0]["sql"][0])
        self.assertIn('CREATE TABLE "public"."fw_accounts"', preview[1]["sql"][0])
        self.assertTrue(any('CREATE TABLE "public"."fw_jobs"' in sql for sql in preview[2]["sql"]))
        self.assertTrue(any('CREATE TABLE "public"."demo_work_receipts"' in sql for sql in preview[3]["sql"]))
        self.assertEqual(status(), ["pending"] * len(versions))
        self.assertEqual(self.command("migrate:status", "--pending")["data"],
                         self.command("migrate:status")["data"])
        self.assertEqual(self.command("migrate:status", "--pending=23", code=23, ok=True)["data"],
                         self.command("migrate:status")["data"])
        for invalid in ("-1", "256", "0x17"):
            result = subprocess.run([CLI, "migrate:status", "--pending=" + invalid],
                                    env=self.env, text=True, capture_output=True, timeout=10)
            self.assertEqual(result.returncode, 124)
            self.assertIn("decimal exit status", result.stderr)
        def pin(index):
            return ["--expect-version", versions[index], "--expect-checksum", preview[index]["checksum"]]

        self.assertEqual(self.command("migrate", *pin(1), code=4)["error"]["code"], "apply_target_changed")
        self.assertEqual(self.command("migrate", "--step", "--pretend", *pin(0))["data"], preview[:1])
        self.assertEqual(status(), ["pending"] * len(versions))
        # Both operators reviewed the same next step. The second cannot advance the ledger.
        with ThreadPoolExecutor(max_workers=2) as workers:
            def apply(_):
                return subprocess.run([CLI, "migrate", "--step", *pin(0), "--json"], env=self.env,
                                      text=True, capture_output=True, timeout=20)
            results = sorted(workers.map(apply, range(2)), key=lambda result: result.returncode)
        self.assertEqual([r.returncode for r in results], [0, 4])
        self.assertEqual(json.loads(results[0].stdout)["data"], preview[:1])
        self.assertEqual(json.loads(results[1].stdout)["error"]["code"], "apply_target_changed")
        self.assertEqual(status(), ["applied"] + ["pending"] * (len(versions)-1))
        self.assertEqual([r["version"] for r in self.command("migrate:status", "--pending")["data"]], versions[1:])
        self.assertEqual([step["name"] for step in self.command("migrate", "--step")["data"]], names[1:])
        self.assertEqual([r["batch"] for r in self.command("migrate:status")["data"]], list(range(1, len(names)+1)))
        self.assertEqual(status(), ["applied"] * len(versions))
        self.assertEqual(self.command("migrate")["data"], [])
        self.assertEqual(self.command("migrate:status", "--pending=23")["data"], [])
        self.grant_notes()
        body = "O'Reilly <script> & 😺'; DELETE FROM notes; --"
        note = self.command("notes:create", body)["data"]
        self.assertEqual(note["body"], body)
        self.assertEqual(self.command("notes:list")["data"][0]["id"], note["id"])
        self.command("notes:update", note["id"], "updated")
        self.assertEqual(self.command("notes:find", note["id"])["data"]["body"], "updated")
        self.command("notes:delete", note["id"])
        self.assertIsNone(self.command("notes:find", note["id"])["data"])
        retained = self.command("notes:create", "Retained after rollback refusal")["data"]
        before_rollback = self.command("migrate:status")["data"]
        table_query = "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY tablename;"
        tables = self.psql_migration(table_query)
        self.assertIn("fw_jobs", tables.splitlines())
        self.assertIn("demo_work_receipts", tables.splitlines())
        target = before_rollback[-1]
        for args, error in [
            (["--expect-checksum", target["checksum"]], "rollback_version_required"),
            (["--expect-version", target["version"], "--expect-checksum", "0"*64], "rollback_checksum_mismatch"),
            (["--expect-version", versions[0], "--expect-checksum", before_rollback[0]["checksum"]], "rollback_target_changed"),
            (["--expect-version", target["version"], "--expect-checksum", target["checksum"]], "irreversible_migration"),
        ]:
            rc = 2 if error in {"rollback_version_required", "rollback_checksum_mismatch"} else 4
            self.assertEqual(self.command("migrate:rollback", "--pretend", *args, code=rc)["error"]["code"], error)
        for args in [("--pretend", "--step", "1"), ("--step", "3")]:
            with self.subTest(args=args):
                result = self.command("migrate:rollback", *args, code=4)["error"]
                self.assertEqual(result["code"], "irreversible_migration")
                self.assertIn(versions[-1], result["message"])
                self.assertEqual(self.command("migrate:status")["data"], before_rollback)
                self.assertEqual(self.psql_migration(table_query), tables)
        self.assertEqual(self.command("notes:find", retained["id"])["data"], retained)
        self.command("notes:delete", retained["id"])

    def test_production_and_separate_credentials(self):
        env = dict(self.env, FRAMEWORK_ENV="production")
        self.assertEqual(self.command("migrate", env=env, code=3)["error"]["code"], "production_guard")
        # A production preview is a read and a forced production write a
        # migration: both need an operator grant and are refused before any
        # effect without one (test/grant/test_production.py; the operator
        # audit around granted commands is test/audit/test_cli.py).
        before = self.command("migrate:status")["data"]
        self.assertEqual(self.command("migrate", "--pretend", env=env, code=3)["error"]["code"],
                         "grant_required")
        self.assertEqual(self.command("migrate", "--force", env=env, code=3)["error"]["code"], "grant_required")
        self.assertEqual(self.command("migrate:status")["data"], before)
        self.command("migrate")
        self.assertEqual(self.command("migrate:rollback", env=env, code=3)["error"]["code"],
                         "production_guard")
        applied = self.command("migrate:status")["data"]
        result = self.command("migrate:rollback", "--force", env=env, code=3)
        self.assertEqual(result["error"]["code"], "grant_required")
        result = self.command("migrate:rollback", code=4)
        self.assertEqual(result["error"]["code"], "irreversible_migration")
        self.assertEqual(self.command("migrate:status")["data"], applied)
        env.pop("FRAMEWORK_ENV")
        self.command("migrate", env=env, code=3)
        env = dict(self.env)
        env.pop("FRAMEWORK_MIGRATION_DATABASE_URL")
        self.assertEqual(self.command("migrate", env=env, code=2)["error"]["code"], "missing_configuration")
        env["FRAMEWORK_MIGRATION_DATABASE_URL"] = "postgresql://secret_password@localhost/db?sslmode=disable"
        result = self.command("migrate", env=env, code=2)
        self.assertNotIn("secret_password", json.dumps(result))
        self.command("migrate:rollback", "--step", "0", code=2)

    def test_socket_configuration_for_default_commands(self):
        socket = pathlib.Path(os.environ["FRAMEWORK_TEST_SOCKET"])
        with tempfile.TemporaryDirectory(dir=socket.parent) as workspace:
            shared = pathlib.Path(workspace) / "shared"
            shared.mkdir(mode=0o755)
            shared.chmod(0o755)
            for operation, setting, login in (
                ("migrate:status", "FRAMEWORK_MIGRATION_DATABASE_URL", "framework_migrator"),
                ("notes:list", "FRAMEWORK_DATABASE_URL", "framework_app"),
            ):
                for directory in (str(shared), str(socket) + "/.", str(socket) + "/"):
                    with self.subTest(operation=operation, directory=directory):
                        uri = "postgresql:///?" + urlencode({"host": directory, "dbname": "framework_test", "user": login})
                        result = self.command(operation, env=dict(self.env, **{setting: uri}), code=2)
                        self.assertEqual(result["error"]["code"], "invalid_configuration")

    def test_offline_preview_matches_written_source(self):
        args = ("create_widgets", "--migration-version", "20261203123456")
        offline = dict(self.env, FRAMEWORK_MIGRATION_DATABASE_URL="unusable")
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            sentinel = root / "database"
            sentinel.write_bytes(b"occupied")
            preview = self.command("make:migration:preview", *args, cwd=root, env=offline)
            self.assertEqual(preview["operation"], "make:migration:preview")
            self.assertEqual(sentinel.read_bytes(), b"occupied")
            self.assertEqual(list(root.iterdir()), [sentinel])
            self.command("make:migration:preview", "../escape", *args[1:], cwd=root, code=2)
            sentinel.unlink()
            written = self.command("make:migration", *args, cwd=root)
            target = root / written["data"]["path"]
            self.assertEqual(preview["data"], dict(written["data"], source=target.read_text()))
            self.assertEqual(preview, self.command("make:migration:preview", *args, cwd=root))

    def test_generator_confines_paths_and_never_overwrites(self):
        with tempfile.TemporaryDirectory(prefix="framework-generator-") as directory:
            output = self.command("make:migration", "create_widgets", "--migration-version", "20261203123456", cwd=directory)
            file = pathlib.Path(directory) / output["data"]["path"]
            original = file.read_text()
            self.assertIn("Migration.create", original)
            build = pathlib.Path(CLI).parents[2]
            compiled = subprocess.run(["ocamlfind", "ocamlc", "-package", "caqti",
                "-I", str(build / "lib/db/.framework_db.objs/byte"),
                "-I", str(build / "lib/migrate/.framework_migrate.objs/byte"),
                "-w", "+8+74", "-warn-error", "+8+74", "-c", str(file)],
                cwd=directory, text=True, capture_output=True, timeout=20)
            self.assertEqual(compiled.returncode, 0, compiled.stderr)
            self.command("make:migration", "create_widgets", "--migration-version", "20261203123456", cwd=directory, code=5)
            self.assertEqual(file.read_text(), original)
            self.command("make:migration", "../escape", cwd=directory, code=2)
            self.command("make:migration", "safe", "--migration-version", "../bad", cwd=directory, code=2)
        with tempfile.TemporaryDirectory(prefix="framework-generator-") as directory, tempfile.TemporaryDirectory() as outside:
            root = pathlib.Path(directory)
            assets = root / "assets"
            assets.mkdir()
            database = root / "database"
            database.symlink_to("assets", target_is_directory=True)
            self.command("make:migration", "safe", cwd=directory, code=5)
            self.assertEqual(list(assets.iterdir()), [])
            database.unlink()
            database.mkdir()
            migrations = database / "migrations"
            migrations.symlink_to("../assets", target_is_directory=True)
            self.command("make:migration", "safe", cwd=directory, code=5)
            self.assertEqual(list(assets.iterdir()), [])
            migrations.unlink()
            database.rmdir()
            database.symlink_to(outside, target_is_directory=True)
            self.command("make:migration", "escape", cwd=directory, code=5)
            self.assertEqual(list(pathlib.Path(outside).iterdir()), [])

if __name__ == "__main__":
    unittest.main()
