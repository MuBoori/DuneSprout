"""Catalog and effective privilege checks in the privately owned test database."""
import json
import os
import secrets
from pathlib import Path
import subprocess
import sys
import unittest
from urllib.parse import parse_qsl, urlsplit

NOTES = "20261203000001"
AUTH = "20261204010000"
QUEUE = "20261204020000"
WORK_ITEMS = "20261204020001"
EVENTS = "20261204030000"
NOTICE_LOCK = "20261204035959"
NOTICE = "20261204040000"
TENANTS = "20261204050000"
WORK_RETRIES = "20261204060000"
VERSIONS = (NOTES, AUTH, QUEUE, WORK_ITEMS, EVENTS, NOTICE_LOCK, NOTICE, TENANTS, WORK_RETRIES)
EVENT_TABLES = ("fw_event_gate", "fw_event_occurrences", "fw_event_deliveries", "fw_event_receipts",
                "demo_report_requests", "demo_report_index", "demo_report_audit")
QUEUE_TABLES = ("fw_job_gate", "fw_jobs", "demo_work_items", "demo_work_receipts")
AUTH_CHECKSUM = "4d18d3f8ab8d81bbbeff07c451194bed014d29623bdaca7e997733a17513acc5"
NOTES_CHECKSUM = "b4087817d0273c67fb92110a76970ddd13637623faee032fae724dfa2132bf52"
GATES = ("fw_session_gate", "fw_form_gate", "fw_login_gate")
BUCKETS = ("fw_form_buckets", "fw_login_buckets")
TABLES = ("fw_accounts", "fw_sessions", *GATES, *BUCKETS)
ACL = {
    "fw_accounts": ("SELECT", {"lock_slot"}),
    "fw_sessions": ("SELECT,INSERT,DELETE", {"observed_ms", "idle_end_ms", "revision"}),
    **{table: ("SELECT", {"physical", "floor_ms"}) for table in GATES},
    **{table: ("SELECT,INSERT,DELETE", {"attempts", "expires"}) for table in BUCKETS},
}


def require_owned_environment():
    socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
    root = socket.parent
    if (os.environ.get("FRAMEWORK_ENV") != "test" or socket.name != "socket" or
            root.parent.resolve() != Path("/tmp").resolve() or not root.name.startswith("fwpg-") or
            not socket.is_dir() or socket.is_symlink() or root.is_symlink() or
            socket.stat().st_uid != os.getuid() or socket.stat().st_mode & 0o077):
        raise RuntimeError("account catalog expects the owned PostgreSQL harness")
    for name, user in [
        ("APP", "framework_app"), ("MIGRATION", "framework_migrator"), ("ADMIN", "framework_admin"),
        ("ACCOUNT", "framework_account"), ("SETUP", "framework_account_setup"),
    ]:
        uri = urlsplit(os.environ[f"FRAMEWORK_TEST_{name}_URI"])
        expected = sorted([("host", str(socket)), ("dbname", "framework_test"), ("user", user)])
        if (uri.scheme, uri.netloc, uri.path, uri.fragment, sorted(parse_qsl(uri.query))) != (
                "postgresql", "", "/", "", expected):
            raise RuntimeError("account catalog expects distinct owned role connections")
    for runtime, owned in [("FRAMEWORK_DATABASE_URL", "FRAMEWORK_TEST_APP_URI"),
                           ("FRAMEWORK_MIGRATION_DATABASE_URL", "FRAMEWORK_TEST_MIGRATION_URI")]:
        if os.environ.get(runtime) != os.environ[owned]:
            raise RuntimeError("account catalog refuses ambient database configuration")


NOTES_GRANTS = """
    GRANT SELECT, INSERT, UPDATE, DELETE ON public.notes TO framework_app;
    GRANT USAGE, SELECT ON SEQUENCE public.notes_id_seq TO framework_app;
"""


def account_grants():
    statements = []
    for table, (rights, update) in ACL.items():
        statements.append(f"GRANT {rights}, UPDATE ({','.join(sorted(update))}) "
                          f"ON public.{table} TO framework_account;")
    statements.extend([
        "GRANT USAGE ON SEQUENCE public.fw_sessions_id_seq TO framework_account;",
        "GRANT SELECT, INSERT ON public.fw_accounts TO framework_account_setup;",
        "GRANT USAGE ON SEQUENCE public.fw_accounts_id_seq TO framework_account_setup;",
    ])
    return "\n".join(statements)


def install_accounts():
    psql("MIGRATION", account_grants())


def setup(email, password, *, role="SETUP", mode="test"):
    env = dict(os.environ, FRAMEWORK_ENV=mode,
               FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL=os.environ[f"FRAMEWORK_TEST_{role}_URI"])
    result = subprocess.run([SETUP, email], env=env, input=password, capture_output=True, timeout=15)
    return result.returncode, result.stdout, result.stderr


def cli(*args, executable=None):
    result = subprocess.run([executable or CLI, *args, "--json"], capture_output=True, text=True, timeout=20)
    if result.returncode or result.stderr:
        raise AssertionError(f"CLI {args[0]} exited {result.returncode}")
    return json.loads(result.stdout)["data"]


def psql(role, statement, error=None):
    result = subprocess.run(
        [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
         "-v", "VERBOSITY=sqlstate", os.environ[f"FRAMEWORK_TEST_{role}_URI"]],
        input=statement, capture_output=True, text=True, timeout=10,
    )
    if error is None and result.returncode:
        raise AssertionError(f"PostgreSQL {role} exited {result.returncode}: {result.stderr}")
    if error is not None and (result.returncode == 0 or error not in result.stderr):
        raise AssertionError(f"PostgreSQL {role}: expected {error}, got {result.returncode}: {result.stderr}")
    return result.stdout.strip()


class AccountCatalog(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        require_owned_environment()
        cls.preview = cli("migrate", "--pretend")
        cls.before = cli("migrate:status")
        cls.before_objects = psql("ADMIN", """
            SELECT NOT EXISTS (SELECT FROM pg_tables WHERE schemaname='public'),
                   to_regnamespace('framework_internal') IS NULL;
        """)
        cls.applied = cli("migrate")
        psql("MIGRATION", NOTES_GRANTS)
        install_accounts()

    def test_actual_manifest_and_no_preview_effect(self):
        migrations = cli("inspect")["migrations"]
        self.assertEqual(migrations[0], dict(version=NOTES, name="create_notes",
                                            checksum=NOTES_CHECKSUM, reversible=True))
        self.assertEqual([row["state"] for row in self.before], ["pending"] * len(VERSIONS))
        self.assertEqual(self.before_objects, "t|t")
        self.assertEqual([row["version"] for row in self.preview], list(VERSIONS))
        self.assertEqual([row["version"] for row in self.applied], list(VERSIONS))
        self.assertEqual([row["version"] for row in migrations], list(VERSIONS))
        self.assertEqual(migrations[1], dict(version=AUTH, name="create_account_login",
                                            checksum=AUTH_CHECKSUM, reversible=True))
        self.assertEqual([(row["name"], row["reversible"]) for row in migrations[2:]],
                         [("create_queue_storage", False), ("create_work_items", False), ("create_event_delivery", False),
                          ("add_recipient_session_lock", False), ("create_notification_inbox", False),
                           ("create_tenant_storage", False), ("create_work_retries", False)])

    def test_catalog_tables_seeds_encoding_and_indexes(self):
        tables = psql("ADMIN", "SELECT tablename FROM pg_tables WHERE schemaname='public' ORDER BY tablename;")
        self.assertEqual(tables.splitlines(), sorted((*TABLES, *QUEUE_TABLES, *EVENT_TABLES, "fw_notice_inbox", "fw_tenants", "fw_tenant_bindings", "demo_tenant_notes", "demo_work_retries", "notes")))
        self.assertEqual(psql("ADMIN", "SELECT pg_encoding_to_char(encoding), datcollate, datctype, datlocprovider "
                              "FROM pg_catalog.pg_database WHERE datname=current_database();"), "UTF8|C|C|c")
        collation = psql("ADMIN", """
            SELECT c.relname, a.attname, x.collname, x.collisdeterministic
            FROM pg_attribute a JOIN pg_class c ON c.oid = a.attrelid
            JOIN pg_collation x ON x.oid = a.attcollation
            WHERE c.relnamespace = 'public'::regnamespace
              AND (c.relname, a.attname) IN (('fw_accounts','email_key'),
                ('fw_sessions','session_digest'), ('fw_sessions','csrf_digest'),
                ('fw_form_buckets','key'), ('fw_login_buckets','key'))
            ORDER BY 1,2;
        """)
        self.assertEqual(collation.splitlines(), [
            "fw_accounts|email_key|default|t", "fw_form_buckets|key|default|t",
            "fw_login_buckets|key|default|t", "fw_sessions|csrf_digest|default|t",
            "fw_sessions|session_digest|default|t",
        ])
        auth_table_names = ", ".join(f"'{table}'" for table in TABLES)
        indexes = psql("ADMIN", f"""
            SELECT indexname, substring(indexdef FROM '\\(.*\\)$')
            FROM pg_indexes WHERE schemaname='public' AND tablename IN ({auth_table_names})
            ORDER BY indexname;
        """)
        self.assertEqual(indexes.splitlines(), [
            "fw_accounts_email_key_key|(email_key)", "fw_accounts_pkey|(id)",
            "fw_form_buckets_expires_key_idx|(expires, key)", "fw_form_buckets_key_key|(key)",
            "fw_form_gate_id_key|(id)", "fw_login_buckets_expires_key_idx|(expires, key)",
            "fw_login_buckets_key_key|(key)", "fw_login_gate_id_key|(id)",
            "fw_session_gate_gate_key_key|(gate_key)", "fw_sessions_idle_end_ms_id_idx|(idle_end_ms, id)",
            "fw_sessions_pkey|(id)", "fw_sessions_session_digest_key|(session_digest)",
        ])
        for table, expected in [
            ("fw_session_gate", "1|1|256|0|0"),
            ("fw_form_gate", "1|1|0|256|60000|120|20|1|0"),
            ("fw_login_gate", "1|1|0|256|60000|60|12|5|0"),
        ]:
            with self.subTest(table=table):
                self.assertEqual(psql("ADMIN", f"TABLE public.{table};"), expected)
        self.assertEqual(psql("ADMIN", """
            SELECT confdeltype, confupdtype, condeferrable, condeferred
            FROM pg_constraint WHERE conrelid='public.fw_sessions'::regclass AND contype='f';
        """), "r|r|f|f")

    def test_future_objects_are_initially_owner_only(self):
        # The discriminator runs even with an older compiled manifest.
        psql("MIGRATION", "CREATE TABLE public.account_acl_probe (id bigint GENERATED ALWAYS AS IDENTITY, active bool);")
        try:
            rights = psql("ADMIN", """
                SELECT has_table_privilege('framework_app','public.account_acl_probe','INSERT'),
                       has_table_privilege('framework_app','public.account_acl_probe','UPDATE'),
                       has_sequence_privilege('framework_app','public.account_acl_probe_id_seq','USAGE');
            """)
            result = subprocess.run(
                [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1",
                 "-v", "VERBOSITY=sqlstate", os.environ["FRAMEWORK_TEST_APP_URI"]],
                input="INSERT INTO public.account_acl_probe(active) VALUES (true); "
                      "UPDATE public.account_acl_probe SET active = false;",
                capture_output=True, text=True, timeout=10,
            )
            rows = psql("MIGRATION", "SELECT active FROM public.account_acl_probe;")
            self.assertEqual((rights, result.returncode, result.stderr.strip(), rows),
                             ("f|f|f", 3, "ERROR:  42501", ""))
        finally:
            psql("MIGRATION", "DROP TABLE public.account_acl_probe;")

    def test_notes_remains_usable_with_explicit_rights(self):
        note = cli("notes:create", "Lawful fixture control")
        self.assertEqual(cli("notes:find", note["id"])["body"], "Lawful fixture control")
        cli("notes:update", note["id"], "Updated")
        self.assertEqual(cli("notes:find", note["id"])["body"], "Updated")
        cli("notes:delete", note["id"])
        self.assertIsNone(cli("notes:find", note["id"]))

    def test_effective_privilege_matrix(self):
        for role in ("framework_app", "framework_account", "framework_account_setup"):
            with self.subTest(role=role):
                attrs = psql("ADMIN", f"""
                    SELECT rolcanlogin, rolsuper, rolcreatedb, rolcreaterole, rolreplication, rolbypassrls,
                           EXISTS(SELECT 1 FROM pg_auth_members WHERE member=oid)
                    FROM pg_roles WHERE rolname='{role}';
                """)
                self.assertEqual(attrs, "t|f|f|f|f|f|f")
                self.assertEqual(psql("ADMIN", f"""
                    SELECT has_database_privilege('{role}',current_database(),'CONNECT'),
                           has_database_privilege('{role}',current_database(),'CREATE,TEMP'),
                           has_schema_privilege('{role}','public','USAGE'),
                           has_schema_privilege('{role}','public','CREATE'),
                           has_schema_privilege('{role}','framework_internal','USAGE,CREATE');
                """), "t|f|t|f|f")

        relations = sorted((*TABLES, "notes"))
        for role in ("framework_app", "framework_account", "framework_account_setup"):
            for table in relations:
                expected_table = set()
                updates = set()
                if role == "framework_account" and table in ACL:
                    rights, updates = ACL[table]
                    expected_table = set(rights.split(","))
                if role == "framework_account_setup" and table == "fw_accounts":
                    expected_table = {"SELECT", "INSERT"}
                if role == "framework_app" and table == "notes":
                    expected_table = {"SELECT", "INSERT", "UPDATE", "DELETE"}
                with self.subTest(role=role, table=table):
                    table_acl = psql("ADMIN", f"""
                        SELECT p FROM unnest(ARRAY['SELECT','INSERT','UPDATE','DELETE','TRUNCATE',
                            'REFERENCES','TRIGGER']) p
                        WHERE has_table_privilege('{role}','public.{table}',p);
                    """)
                    self.assertEqual(set(table_acl.splitlines()), expected_table)
                    columns = psql("ADMIN", f"""
                        SELECT a.attname, p FROM pg_attribute a
                        CROSS JOIN unnest(ARRAY['SELECT','INSERT','UPDATE','REFERENCES']) p
                        WHERE a.attrelid='public.{table}'::regclass AND a.attnum>0 AND NOT a.attisdropped
                        AND (has_column_privilege('{role}', a.attrelid, a.attnum, p)
                            IS DISTINCT FROM has_table_privilege('{role}',a.attrelid,p));
                    """)
                    self.assertEqual(set(columns.splitlines()), {f"{column}|UPDATE" for column in updates})
                    self.assertEqual(psql("ADMIN", f"""
                        SELECT has_table_privilege('{role}','public.{table}',
                            'SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION,
                            DELETE WITH GRANT OPTION,TRUNCATE WITH GRANT OPTION,REFERENCES WITH GRANT OPTION,
                            TRIGGER WITH GRANT OPTION'),
                            has_any_column_privilege('{role}','public.{table}',
                            'SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION,
                            REFERENCES WITH GRANT OPTION');
                    """), "f|f")

        for role, table, expected in [
            ("framework_app", "notes", "t|t|f|f"), ("framework_app", "fw_accounts", "f|f|f|f"),
            ("framework_app", "fw_sessions", "f|f|f|f"), ("framework_account", "notes", "f|f|f|f"),
            ("framework_account", "fw_accounts", "f|f|f|f"), ("framework_account", "fw_sessions", "t|f|f|f"),
            ("framework_account_setup", "notes", "f|f|f|f"), ("framework_account_setup", "fw_accounts", "t|f|f|f"),
            ("framework_account_setup", "fw_sessions", "f|f|f|f"),
        ]:
            with self.subTest(role=role, sequence=table):
                sequence = f"public.{table}_id_seq"
                self.assertEqual(psql("ADMIN", f"""
                    SELECT has_sequence_privilege('{role}','{sequence}','USAGE'),
                           has_sequence_privilege('{role}','{sequence}','SELECT'),
                           has_sequence_privilege('{role}','{sequence}','UPDATE'),
                           has_sequence_privilege('{role}','{sequence}',
                             'USAGE WITH GRANT OPTION,SELECT WITH GRANT OPTION,UPDATE WITH GRANT OPTION');
                """), expected)

        self.assertEqual(psql("ADMIN", """
            SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
            WHERE n.nspname IN ('public','framework_internal') AND relkind IN ('r','S')
            AND pg_get_userbyid(c.relowner) <> 'framework_migrator';
        """), "0")
        self.assertEqual(psql("ADMIN", """
            SELECT count(*) FROM (
              SELECT c.relacl AS acl FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
                WHERE n.nspname IN ('public','framework_internal')
              UNION ALL SELECT a.attacl FROM pg_attribute a JOIN pg_class c ON c.oid=a.attrelid
                JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname IN ('public','framework_internal')
              UNION ALL SELECT nspacl FROM pg_namespace WHERE nspname IN ('public','framework_internal')
              UNION ALL SELECT datacl FROM pg_database WHERE datname=current_database()
              UNION ALL SELECT defaclacl FROM pg_default_acl WHERE defaclrole='framework_migrator'::regrole
            ) rights CROSS JOIN LATERAL aclexplode(acl) grant_entry WHERE grantee=0;
        """), "0")
        self.assertEqual(psql("ADMIN", """
            SELECT count(*) FROM pg_default_acl d, LATERAL aclexplode(d.defaclacl) a
            WHERE d.defaclrole='framework_migrator'::regrole AND a.grantee<>d.defaclrole;
        """), "0")
        ledger = psql("ADMIN", """
            SELECT relname FROM pg_class WHERE relnamespace='framework_internal'::regnamespace
              AND relkind='r';
        """)
        self.assertTrue(ledger.isidentifier())
        for role in ("APP", "ACCOUNT", "SETUP"):
            psql(role, "CREATE TABLE public.account_probe (id bigint);", error="42501")
            psql(role, f"TABLE framework_internal.{ledger};", error="42501")
        for table in TABLES:
            psql("APP", f"TABLE public.{table};", error="42501")
        psql("ACCOUNT", "TABLE public.notes;", error="42501")

    def test_setup_credentials_constraints_and_runtime_writes(self):
        password = b"\x00" + secrets.token_bytes(31)
        other_password = b"\x01" + secrets.token_bytes(31)
        first = "First.TEST+LABEL@Example.Test"
        second = "Second@Test.Example"
        self.assertEqual(setup(first, password, mode="production"), (2, b"", b"Invalid local account setup input\n"))
        self.assertEqual(setup(first, b""), (2, b"", b"Invalid local account setup input\n"))
        self.assertEqual(setup(first, b"x" * 1025), (2, b"", b"Invalid local account setup input\n"))
        self.assertEqual(setup(first, password), (0, b"Provisioned account\n", b""))
        self.assertEqual(setup(second, other_password), (0, b"Provisioned account\n", b""))
        self.assertEqual(setup(first.upper(), other_password), (4, b"", b"Account already exists\n"))
        self.assertEqual(setup("other@test.example", password, role="ACCOUNT"), (5, b"", b"Account setup unavailable\n"))
        self.assertEqual(psql("ACCOUNT", """
            SELECT count(*), count(DISTINCT id), count(DISTINCT verifier),
                   bool_and(id>0 AND active AND generation=1 AND credential_revision=1 AND lock_slot=0
                            AND verifier LIKE 'fw-argon2id-v1$%' AND email_key=lower(email_key))
            FROM public.fw_accounts;
        """), "2|2|2|t")
        self.assertEqual(psql("ACCOUNT", """
            SELECT count(*) FROM public.fw_accounts WHERE email_key='first.test+label@example.test';
        """), "1")
        for column, value in [
            ("active", "false"), ("generation", "2"), ("credential_revision", "2"),
            ("verifier", "'x'"), ("email_key", "'changed@test.example'"),
        ]:
            psql("ACCOUNT", f"UPDATE public.fw_accounts SET {column}={value};", error="42501")
        psql("ACCOUNT", "INSERT INTO public.fw_accounts DEFAULT VALUES;", error="42501")
        psql("ACCOUNT", "DELETE FROM public.fw_accounts;", error="42501")
        self.assertEqual(psql("ACCOUNT", """
            UPDATE public.fw_accounts SET lock_slot=lock_slot WHERE email_key='first.test+label@example.test'
            RETURNING lock_slot;
        """), "0")

        account = """INSERT INTO public.fw_accounts
            (email_key,verifier,active,generation,credential_revision,lock_slot) VALUES"""
        psql("SETUP", account + " ('first.test+label@example.test','x',true,1,1,0);", error="23505")
        psql("SETUP", account + " (repeat('x',193),'x',true,1,1,0);", error="23514")
        psql("SETUP", account + " ('over@test.example',repeat('x',129),true,1,1,0);", error="23514")
        psql("MIGRATION", account + """
            ('bad@test.example','invalid',true,1,1,0);
            INSERT INTO public.fw_accounts (email_key,verifier,active,generation,credential_revision,lock_slot)
              SELECT 'generation@test.example',verifier,true,0,1,0 FROM public.fw_accounts
              WHERE email_key='first.test+label@example.test';
            INSERT INTO public.fw_accounts (email_key,verifier,active,generation,credential_revision,lock_slot)
              SELECT 'revision@test.example',verifier,true,1,0,0 FROM public.fw_accounts
              WHERE email_key='first.test+label@example.test';
            INSERT INTO public.fw_accounts (email_key,verifier,active,generation,credential_revision,lock_slot)
              SELECT 'disabled@test.example',verifier,false,1,1,0 FROM public.fw_accounts
              WHERE email_key='first.test+label@example.test';
        """)
        result = subprocess.run([REPOSITORY], input=password, capture_output=True, timeout=30)
        if result.returncode:
            self.fail(result.stdout.decode() + result.stderr.decode())
        print(result.stdout.decode().strip())

        session = """INSERT INTO public.fw_sessions
            (session_digest,csrf_digest,account_id,generation,revision,opened_ms,observed_ms,idle_end_ms,absolute_end_ms)
            VALUES """
        self.assertEqual(psql("ACCOUNT", session +
                             "(repeat('A',43),repeat('B',42)||'A',NULL,0,1,0,0,1,2) RETURNING id>0;"), "t")
        psql("ACCOUNT", session + "(repeat('A',43),'A',NULL,0,1,0,0,1,2);", error="23505")
        psql("ACCOUNT", session + "(repeat('C',44),'A',NULL,0,1,0,0,1,2);", error="23514")
        psql("ACCOUNT", session + "('C',repeat('A',44),NULL,0,1,0,0,1,2);", error="23514")
        psql("ACCOUNT", session + "('C','A',NULL,0,1,-1,0,1,2);", error="23514")
        psql("ACCOUNT", session + "('C','A',NULL,0,1,0,0,1,253402300800000);", error="23514")
        psql("ACCOUNT", session + "('C','A',9223372036854775807,1,1,0,0,1,2);", error="23503")
        original_link = psql("ACCOUNT", session + """('B','A',(SELECT id FROM public.fw_accounts
            WHERE email_key='first.test+label@example.test'),1,1,0,0,1,2) RETURNING id,account_id;""")
        retained_link = """
            SELECT s.id,a.id FROM public.fw_sessions s JOIN public.fw_accounts a ON s.account_id=a.id
            WHERE s.session_digest='B' AND a.email_key='first.test+label@example.test';
        """
        # PostgreSQL 18 reports parent-side RESTRICT as restrict_violation.
        # Inserting a child with no parent still reports foreign_key_violation.
        server_version = int(psql("MIGRATION", "SHOW server_version_num;"))
        restrict_error = "23001" if server_version >= 180000 else "23503"
        psql("MIGRATION", "DELETE FROM public.fw_accounts WHERE email_key='first.test+label@example.test';",
             error=restrict_error)
        self.assertEqual(psql("ACCOUNT", retained_link), original_link)
        psql("MIGRATION", "UPDATE public.fw_accounts SET id=DEFAULT "
             "WHERE email_key='first.test+label@example.test';", error=restrict_error)
        self.assertEqual(psql("ACCOUNT", retained_link), original_link)
        for table in BUCKETS:
            psql("ACCOUNT", f"INSERT INTO public.{table}(key,attempts,expires) VALUES (repeat('x',257),1,0);",
                 error="23514")
            psql("ACCOUNT", f"INSERT INTO public.{table}(key,attempts,expires) VALUES ('x',1,-1);", error="23514")
        self.assertEqual(psql("ACCOUNT", "SELECT count(*) FROM public.fw_sessions;"), "2")

    def test_setup_invalid_generated_id_rolls_back(self):
        psql("MIGRATION", "ALTER SEQUENCE public.fw_accounts_id_seq MINVALUE -2 RESTART WITH -2;")
        try:
            result = setup("invalid-id@test.example", secrets.token_bytes(32))
            self.assertEqual(result, (5, b"", b"Account setup unavailable\n"))
            persisted = psql("MIGRATION", """
                SELECT count(*) FROM public.fw_accounts WHERE email_key='invalid-id@test.example';
            """)
            self.assertEqual(persisted, "0")
        finally:
            psql("MIGRATION", "ALTER SEQUENCE public.fw_accounts_id_seq MINVALUE 1 RESTART WITH 100000;")


class HistoricalAccountMigration(unittest.TestCase):
    def test_rollback_reapply_and_reinstall_grants(self):
        require_owned_environment()
        self.assertEqual([step["version"] for step in cli("migrate", executable=HISTORICAL)], [NOTES, AUTH])
        psql("MIGRATION", NOTES_GRANTS)
        install_accounts()
        retained = cli("notes:create", "Retained across Auth reapply")

        down = cli("migrate:rollback", "--pretend", executable=HISTORICAL)
        self.assertEqual([step["version"] for step in down], [AUTH])
        self.assertIn('DROP TABLE "public"."fw_accounts"', down[0]["sql"][-1])
        self.assertEqual([row["state"] for row in cli("migrate:status")],
                         ["applied"] * 2 + ["pending"] * (len(VERSIONS) - 2))
        self.assertEqual(cli("migrate:rollback", executable=HISTORICAL), down)
        self.assertEqual([row["state"] for row in cli("migrate:status")],
                         ["applied"] + ["pending"] * (len(VERSIONS) - 1))
        self.assertEqual(psql("ADMIN", "SELECT tablename FROM pg_tables WHERE schemaname='public';"), "notes")
        self.assertEqual(cli("notes:find", retained["id"]), retained)

        self.assertEqual([step["version"] for step in cli("migrate", executable=HISTORICAL)], [AUTH])
        self.assertEqual([row["state"] for row in cli("migrate:status")],
                         ["applied"] * 2 + ["pending"] * (len(VERSIONS) - 2))
        self.assertEqual(cli("notes:find", retained["id"]), retained)
        for table in TABLES:
            psql("APP", f"TABLE public.{table};", error="42501")
            psql("ACCOUNT", f"TABLE public.{table};", error="42501")
        install_accounts()
        self.assertEqual(psql("ACCOUNT", "TABLE public.fw_session_gate;"), "1|1|256|0|0")

        self.assertEqual([step["version"] for step in cli("migrate")], [QUEUE, WORK_ITEMS, EVENTS, NOTICE_LOCK, NOTICE, TENANTS, WORK_RETRIES])
        self.assertEqual([row["state"] for row in cli("migrate:status")], ["applied"] * len(VERSIONS))
        self.assertEqual(cli("notes:find", retained["id"]), retained)
        self.assertEqual(psql("ACCOUNT", "TABLE public.fw_session_gate;"), "1|1|256|0|0")


if __name__ == "__main__":
    CLI, SETUP, REPOSITORY, HISTORICAL = map(lambda path: Path(path).resolve(), sys.argv[1:5])
    del sys.argv[1:5]
    unittest.main(verbosity=2)
