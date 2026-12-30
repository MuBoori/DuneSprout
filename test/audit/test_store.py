"""Audit store on the owned PostgreSQL harness: chain, races, privileges,
capacity, commit ambiguity, tampering, paging and migration.

Each case is reported, so a red run names every failing case. Signing seeds
are generated per run into 0600 files under the owned tree and never printed.
"""
import os
import secrets
import subprocess
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "signed_url_once"))
import test_account_catalog as catalog  # noqa: E402
import statements  # noqa: E402
from account_commit_gate import owned_gate  # noqa: E402

catalog.require_owned_environment()
fixture = Path(sys.argv[1]).resolve()
grants = Path(sys.argv[2]).read_text()
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"])
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])


def uri(user, host=socket_dir):
    return "postgresql:///?" + urlencode(dict(host=str(host), dbname="framework_test", user=user))


def seed_file(name):
    path = root / name
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as handle:
        handle.write(secrets.token_bytes(32))
    return path


SENTINELS = {"AUDIT_SENTINEL_URL": f"https://audit:{secrets.token_urlsafe(12)}@example.test/x?t={secrets.token_urlsafe(9)}",
             "AUDIT_SENTINEL_PASSWORD": "Pw!" + secrets.token_urlsafe(12) + "#9"}
ENV = dict(os.environ, OCAMLRUNPARAM="b", AUDIT_TEST_SEED=str(seed_file("audit.seed")),
           AUDIT_OTHER_SEED=str(seed_file("other.seed")),
           AUDIT_OPERATOR_SEED=str(seed_file("operator.seed")),
           AUDIT_OTHER_OPERATOR_SEED=str(seed_file("other-operator.seed")),
           FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_writer"),
           FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
           AUDIT_WRITER_ACK_URI=uri("framework_audit_writer", socket_dir.parent / "ack"),
           **SENTINELS)


def run(*args, env=None, check=True, timeout=120):
    result = subprocess.run([fixture, *args], env=env or ENV, capture_output=True, text=True, timeout=timeout)
    for value in SENTINELS.values():
        assert value not in result.stdout + result.stderr, "sentinel in fixture output"
    if check and result.returncode:
        raise AssertionError(f"fixture {args[0]} exited {result.returncode}: {result.stdout[-300:]}{result.stderr[:500]}")
    return result.stdout


def append(count=1, setting="FRAMEWORK_AUDIT_WRITER_DATABASE_URL"):
    lines = run("append", str(count), setting).splitlines()
    summary = lines[-1].split()
    assert summary[0] == "probes" and summary[2] == "held" and summary[3] == "0", summary
    return lines[:-1], int(summary[1]), int(summary[5])


def verify(*expect):
    words = run("verify", *expect).split()
    assert words[-4] == "probes" and words[-2] == "held", words
    assert words[-1] == "0", ("checkout held during signature checks", words)
    return " ".join(words[:-4]), int(words[-3])


def sql(statement, role="ADMIN", error=None):
    return catalog.psql(role, statement, error=error)


def count():
    return int(sql("SELECT count(*) FROM fw_audit_entry"))


def head():
    return sql("SELECT position || ':' || capacity FROM fw_audit_head")


failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as error:  # every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(error).__name__}: {str(error)[:400]}", flush=True)
        return function
    return register


sql("CREATE ROLE framework_audit_writer LOGIN; CREATE ROLE framework_audit_reader LOGIN; "
    "GRANT CONNECT ON DATABASE framework_test TO framework_audit_writer, framework_audit_reader")


def acl():
    return sql("SELECT coalesce(string_agg(c.relname || ':' || coalesce(c.relacl::text, '') || ':' || "
               "coalesce((SELECT string_agg(a.attname || '=' || a.attacl::text, ',' ORDER BY a.attnum) "
               "FROM pg_attribute a WHERE a.attrelid = c.oid AND a.attacl IS NOT NULL), ''), ';' ORDER BY c.relname), '') "
               "FROM pg_class c WHERE c.relname IN ('fw_audit_entry', 'fw_audit_head', 'fw_operator_grant_use')")


INSTALLATION = "00112233445566778899aabbccddeeff"


def uses(grant=None):
    where = f" WHERE \"grant\" = '{grant}'" if grant else ""
    return sql(f"SELECT count(*) FROM fw_operator_grant_use{where}")


def use_rows():
    return sql("SELECT coalesce(string_agg(\"grant\" || ':' || ordinal || ':' || position, ',' "
               "ORDER BY position, ordinal), '') FROM fw_operator_grant_use")


@case("migration up, down, reapply and checksum")
def _():
    assert run("migrate", "tables") == "migrated\n"
    assert run("cycle") == "cycled not-applied stable\n"
    assert run("migrate", "v1") == "migrated\n"
    assert head() == "0:4096"
    assert sql("SELECT key_fingerprint IS NULL FROM fw_audit_head") == "t"


@case("a store before add_operator_grants refuses appends as grant_unavailable")
def _():
    assert sql("SELECT to_regclass('fw_operator_grant_use') IS NULL") == "t"
    for mode in (["install"], ["append-operation", "migrate"]):
        assert run(*mode) == "error:grant_unavailable\n", mode
    assert count() == 0 and head() == "0:4096"
    assert run("migrate", "seeded") == "migrated\n"
    assert head() == "0:4096"
    assert sql("SELECT installation IS NULL AND installation_environment IS NULL AND "
               "operator_key_fingerprint IS NULL AND key_fingerprint IS NULL FROM fw_audit_head") == "t"
    # The installing transaction's grants equal the reviewed grants file.
    assert run("seal") == "sealed\n"
    sealed = acl()
    sql(grants, role="MIGRATION")
    assert acl() == sealed, (sealed, acl())


@case("the seal pins both keys and records the installation and its environment")
def _():
    audit_pin, operator_pin, installation, environment = sql(
        "SELECT key_fingerprint, operator_key_fingerprint, installation, installation_environment "
        "FROM fw_audit_head").split("|")
    assert len(audit_pin) == 96 and len(operator_pin) == 96 and audit_pin != operator_pin
    assert (installation, environment) == (INSTALLATION, "production")
    assert run("pins") == f"pins {audit_pin} {operator_pin}\n"


@case("the key pin is set once and only at genesis")
def _():
    assert len(sql("SELECT key_fingerprint FROM fw_audit_head")) == 96
    assert run("seal-again") == "error:invalid_database_value\n"
    sql("UPDATE fw_audit_head SET key_fingerprint = NULL", role="MIGRATION")
    try:
        assert run("append-operation", "migrate") == "error:key_mismatch\n"
        assert count() == 0 and head() == "0:4096"
    finally:
        assert run("seal") == "sealed\n"
    sql("SET ROLE framework_audit_writer; UPDATE fw_audit_head SET key_fingerprint = repeat('0', 96)",
        error="42501")
    for column, value in (("operator_key_fingerprint", "repeat('0', 96)"), ("installation", "repeat('0', 32)"),
                          ("installation_environment", "'development'")):
        sql(f"SET ROLE framework_audit_writer; UPDATE fw_audit_head SET {column} = {value}", error="42501")


@case("a signer whose seed differs from the pinned key writes nothing")
def _():
    before, position = count(), head()
    assert run("append-other") == "error:key_mismatch\n"
    assert run("append-unpinned") == "error:key_mismatch\n"
    assert count() == before and head() == position


def reset_genesis():
    sql("DELETE FROM fw_audit_entry; UPDATE fw_audit_head SET position = 0, last_signature = NULL, "
        "last_time_ms = 0", role="MIGRATION")


@case("position 1 is reserved for the installation entry")
def _():
    assert count() == 0 and head() == "0:4096"
    # An installed store whose head is still at position 0 lacks the
    # installation entry; it does not verify as an empty valid chain
    # (asserted after the installation entry below, so later cases run).
    empty = verify()[0]
    try:
        # A correctly signed chain whose first entry is not the installation
        # entry (a store written before that entry was mandatory) fails.
        now = sql("SELECT floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint")
        fields = run("forge-first", now).strip().split("|")
        assert len(fields) == 10, len(fields)
        time_ms, application, version, operation, effect, environment, phase, trace, key_id, signature = fields
        sql(f"""INSERT INTO fw_audit_entry (position, time_ms, application, version, operation, effect_kind,
              environment, phase, outcome, code, exit_status, trace, login, key_id, signature)
            VALUES (1, {time_ms}, '{application}', '{version}', '{operation}', '{effect}', '{environment}',
              '{phase}', NULL, NULL, NULL, '{trace}', 'framework_audit_writer', '{key_id}', '{signature}');
            UPDATE fw_audit_head SET position = 1, last_signature = '{signature}', last_time_ms = {time_ms}""",
            role="MIGRATION")
        assert verify()[0] == "install_missing", verify()
        reset_genesis()
        # At position 0 only the installation entry is appended, so an
        # ordinary write between the installing commit and the installation
        # entry is refused and takes no position.
        assert run("append-operation", "migrate") == "error:not_installed\n"
        assert count() == 0 and head() == "0:4096"
    finally:
        reset_genesis()
    assert run("install") == "ok 1\n"
    assert run("install") == "error:already_installed\n"
    assert run("append-operation", "audit:install") == "error:already_installed\n"
    assert count() == 1 and head() == "1:4096"
    assert sql("SELECT operation || '/' || phase || '/' || outcome || '/' || exit_status FROM fw_audit_entry") == \
        "audit:install/outcome/succeeded/0"
    assert verify()[0] == "verified 1 head 1"
    assert empty == "install_missing", empty


@case("bindings name the dedicated logins")
def _():
    assert run("bindings") == "bindings audit_writer true audit_reader true\n"


@case("writer privileges are append-only")
def _():
    writer = "framework_audit_writer"
    assert sql(f"""SELECT
      has_table_privilege('{writer}','fw_audit_entry','INSERT'),
      has_table_privilege('{writer}','fw_audit_entry','SELECT'),
      has_table_privilege('{writer}','fw_audit_entry','UPDATE'),
      has_table_privilege('{writer}','fw_audit_entry','DELETE'),
      has_table_privilege('{writer}','fw_audit_entry','TRUNCATE'),
      has_table_privilege('{writer}','fw_audit_head','SELECT'),
      has_column_privilege('{writer}','fw_audit_head','position','UPDATE'),
      has_column_privilege('{writer}','fw_audit_head','last_signature','UPDATE'),
      has_column_privilege('{writer}','fw_audit_head','last_time_ms','UPDATE'),
      has_column_privilege('{writer}','fw_audit_head','capacity','UPDATE'),
      has_column_privilege('{writer}','fw_audit_head','id','UPDATE'),
      has_table_privilege('{writer}','fw_audit_head','INSERT'),
      has_table_privilege('{writer}','fw_audit_head','DELETE'),
      has_schema_privilege('{writer}','public','CREATE')""") == "t|f|f|f|f|t|t|t|t|f|f|f|f|f"
    assert sql(f"""SELECT
      has_table_privilege('{writer}','fw_operator_grant_use','INSERT'),
      has_table_privilege('{writer}','fw_operator_grant_use','SELECT'),
      has_column_privilege('{writer}','fw_operator_grant_use','grant','SELECT'),
      has_column_privilege('{writer}','fw_operator_grant_use','ordinal','SELECT'),
      has_column_privilege('{writer}','fw_operator_grant_use','position','SELECT'),
      has_table_privilege('{writer}','fw_operator_grant_use','UPDATE'),
      has_table_privilege('{writer}','fw_operator_grant_use','DELETE'),
      has_table_privilege('{writer}','fw_operator_grant_use','TRUNCATE'),
      has_column_privilege('{writer}','fw_audit_head','installation','UPDATE'),
      has_column_privilege('{writer}','fw_audit_head','installation_environment','UPDATE'),
      has_column_privilege('{writer}','fw_audit_head','operator_key_fingerprint','UPDATE')""") == \
        "t|f|t|f|t|f|f|f|f|f|f"
    # The writer reads exactly the entry columns a carried grant and the
    # upgrade gate need: position, phase, trace, message version and grant.
    assert sql(f"""SELECT string_agg(attname || '=' || has_column_privilege('{writer}', 'fw_audit_entry', attname,
      'SELECT')::text, ',' ORDER BY attnum) FROM pg_attribute WHERE attrelid = 'fw_audit_entry'::regclass
      AND attnum > 0 AND NOT attisdropped""") == (
        "position=true,time_ms=false,application=false,version=false,operation=false,effect_kind=false,"
        "environment=false,phase=true,outcome=false,code=false,exit_status=false,trace=true,login=false,"
        "key_id=false,signature=false,message_version=true,grant=true,grant_key=false")
    for statement in ("UPDATE fw_audit_entry SET operation = 'x'", "DELETE FROM fw_audit_entry",
                      "TRUNCATE fw_audit_entry", "SELECT signature FROM fw_audit_entry",
                      "SELECT operation FROM fw_audit_entry", "SELECT grant_key FROM fw_audit_entry",
                      "UPDATE fw_audit_head SET capacity = 1", "DELETE FROM fw_audit_head",
                      "INSERT INTO fw_audit_head (id, position, capacity, last_time_ms) VALUES (2, 0, 1, 0)",
                      "CREATE TABLE intruder (x int)", "DROP TABLE fw_audit_entry",
                      "ALTER TABLE fw_audit_entry DROP CONSTRAINT fw_audit_entry_position",
                      "SELECT count(*) FROM notes", "SELECT count(*) FROM framework_internal.schema_migrations",
                      "UPDATE fw_operator_grant_use SET ordinal = 2", "DELETE FROM fw_operator_grant_use",
                      "TRUNCATE fw_operator_grant_use", "SELECT ordinal FROM fw_operator_grant_use",
                      "UPDATE fw_audit_head SET installation = repeat('1', 32)",
                      "UPDATE fw_audit_head SET installation_environment = 'test'",
                      "UPDATE fw_audit_head SET operator_key_fingerprint = repeat('1', 96)"):
        sql(f"SET ROLE {writer}; {statement}", error="42501")
    others = sql(f"""SELECT count(*), count(*) FILTER (WHERE CASE WHEN c.relkind = 'S'
        THEN has_sequence_privilege('{writer}', c.oid, 'USAGE,SELECT,UPDATE')
        ELSE has_table_privilege('{writer}', c.oid, 'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
          OR has_any_column_privilege('{writer}', c.oid, 'SELECT,INSERT,UPDATE,REFERENCES') END)
      FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE c.relkind IN ('r', 'v', 'm', 'S', 'p') AND n.nspname NOT IN ('pg_catalog', 'information_schema')
      AND n.nspname NOT LIKE 'pg\\_%' AND NOT (n.nspname = 'public'
      AND c.relname IN ('fw_audit_entry', 'fw_audit_head', 'fw_operator_grant_use'))""").split("|")
    assert int(others[0]) > 0 and others[1] == "0", others


@case("reader privileges are select-only")
def _():
    reader = "framework_audit_reader"
    for statement in ("INSERT INTO fw_audit_entry (position) VALUES (1)", "UPDATE fw_audit_head SET position = 0",
                      "DELETE FROM fw_audit_entry", "TRUNCATE fw_audit_head", "SELECT count(*) FROM notes",
                      "INSERT INTO fw_operator_grant_use VALUES (repeat('0', 32), 1, 1)",
                      "DELETE FROM fw_operator_grant_use", "UPDATE fw_operator_grant_use SET ordinal = 1"):
        sql(f"SET ROLE {reader}; {statement}", error="42501")
    assert sql(f"SET ROLE {reader}; SELECT count(*) FROM fw_operator_grant_use") == uses()
    # The installation entry is the only entry so far.
    assert sql(f"SET ROLE {reader}; SELECT count(*) FROM fw_audit_entry") == "1" == str(count())


@case("append and verify three entries")
def _():
    # Position 1 is the installation entry.
    lines, probes, busy = append(3)
    assert lines == ["ok 2", "ok 3", "ok 4"] and probes == 3 and busy == 0, (lines, probes)
    assert verify() == ("verified 4 head 4", 4)
    assert head() == "4:4096"
    assert sql("SELECT string_agg(phase || '/' || coalesce(outcome, '-') || '/' || coalesce(code, '-') || '/' "
               "|| coalesce(exit_status::text, '-') || '/' || login || '/' || key_id || '/' || length(signature), "
               "',' ORDER BY position) FROM fw_audit_entry") == (
        "outcome/succeeded/-/0/framework_audit_writer/audit-test/4412,"
        "outcome/failed/audit_unavailable/4/framework_audit_writer/audit-test/4412,"
        "intent/-/-/-/framework_audit_writer/audit-test/4412,"
        "outcome/failed/audit_unavailable/4/framework_audit_writer/audit-test/4412")


@case("signing holds no checkout and the probe detects one")
def _():
    assert run("probe-control") == "control held free\n"


@case("no sentinel in any stored column")
def _():
    assert run("sentinel") == "sentinel refused true\n"
    for operation in ("migrate", "make:migration"):
        assert run("append-operation", operation).startswith("ok ")
    dump = sql("SELECT string_agg(row_to_json(e)::text, ' ') FROM fw_audit_entry e") + \
        sql("SELECT row_to_json(h)::text FROM fw_audit_head h")
    for value in SENTINELS.values():
        assert value not in dump and value.lower() not in dump.lower()


def inherit_false(login):
    """PostgreSQL 16 added per-grant INHERIT FALSE; older servers have no such
    syntax, and the NOINHERIT rows above cover the same reach."""
    if int(sql("SHOW server_version_num")) < 160000:
        print(f"NOTE inherit-false row for {login} skipped: server before PostgreSQL 16", flush=True)
        return []
    return [(f"CREATE ROLE audit_hidden; GRANT DELETE ON fw_audit_entry TO audit_hidden; "
             f"GRANT audit_hidden TO {login} WITH INHERIT FALSE",
             f"REVOKE audit_hidden FROM {login}; REVOKE DELETE ON fw_audit_entry FROM audit_hidden; "
             f"DROP ROLE audit_hidden")]


@case("excess grants are refused at checkout")
def _():
    before, positions = count(), head()
    accepted = []  # every row runs; all accepted rows are reported together
    for grant, revoke in [
        # A table-level REVOKE also revokes the column grants, so each
        # restore re-applies the reviewed column set.
        ("GRANT SELECT ON fw_audit_entry TO framework_audit_writer",
         "REVOKE SELECT ON fw_audit_entry FROM framework_audit_writer; "
         "GRANT SELECT (position, phase, trace, message_version, \"grant\") ON fw_audit_entry "
         "TO framework_audit_writer"),
        ("GRANT DELETE ON fw_audit_entry TO framework_audit_writer",
         "REVOKE DELETE ON fw_audit_entry FROM framework_audit_writer"),
        ("GRANT UPDATE (capacity) ON fw_audit_head TO framework_audit_writer",
         "REVOKE UPDATE (capacity) ON fw_audit_head FROM framework_audit_writer"),
        ("GRANT UPDATE (installation) ON fw_audit_head TO framework_audit_writer",
         "REVOKE UPDATE (installation) ON fw_audit_head FROM framework_audit_writer"),
        ("GRANT UPDATE (operator_key_fingerprint) ON fw_audit_head TO framework_audit_writer",
         "REVOKE UPDATE (operator_key_fingerprint) ON fw_audit_head FROM framework_audit_writer"),
        ("GRANT SELECT ON fw_operator_grant_use TO framework_audit_writer",
         "REVOKE SELECT ON fw_operator_grant_use FROM framework_audit_writer; "
         "GRANT SELECT (\"grant\", position) ON fw_operator_grant_use TO framework_audit_writer"),
        ("GRANT SELECT (ordinal) ON fw_operator_grant_use TO framework_audit_writer",
         "REVOKE SELECT (ordinal) ON fw_operator_grant_use FROM framework_audit_writer"),
        ("GRANT UPDATE (ordinal) ON fw_operator_grant_use TO framework_audit_writer",
         "REVOKE UPDATE (ordinal) ON fw_operator_grant_use FROM framework_audit_writer"),
        ("GRANT DELETE ON fw_operator_grant_use TO framework_audit_writer",
         "REVOKE DELETE ON fw_operator_grant_use FROM framework_audit_writer"),
        ("GRANT INSERT ON fw_operator_grant_use TO framework_audit_writer WITH GRANT OPTION",
         "REVOKE GRANT OPTION FOR INSERT ON fw_operator_grant_use FROM framework_audit_writer"),
        # Missing privileges are refused too.
        ("REVOKE INSERT ON fw_operator_grant_use FROM framework_audit_writer",
         "GRANT INSERT ON fw_operator_grant_use TO framework_audit_writer"),
        ("REVOKE SELECT (\"grant\") ON fw_operator_grant_use FROM framework_audit_writer",
         "GRANT SELECT (\"grant\") ON fw_operator_grant_use TO framework_audit_writer"),
        ("REVOKE SELECT (position) ON fw_operator_grant_use FROM framework_audit_writer",
         "GRANT SELECT (position) ON fw_operator_grant_use TO framework_audit_writer"),
        ("REVOKE SELECT (trace) ON fw_audit_entry FROM framework_audit_writer",
         "GRANT SELECT (trace) ON fw_audit_entry TO framework_audit_writer"),
        ("REVOKE SELECT (message_version) ON fw_audit_entry FROM framework_audit_writer",
         "GRANT SELECT (message_version) ON fw_audit_entry TO framework_audit_writer"),
        ("GRANT SELECT (signature) ON fw_audit_entry TO framework_audit_writer",
         "REVOKE SELECT (signature) ON fw_audit_entry FROM framework_audit_writer"),
        ("GRANT SELECT (grant_key) ON fw_audit_entry TO framework_audit_writer",
         "REVOKE SELECT (grant_key) ON fw_audit_entry FROM framework_audit_writer"),
        ("REVOKE SELECT (\"grant\") ON fw_audit_entry FROM framework_audit_writer",
         "GRANT SELECT (\"grant\") ON fw_audit_entry TO framework_audit_writer"),
        ("GRANT INSERT ON fw_audit_entry TO framework_audit_writer WITH GRANT OPTION",
         "REVOKE GRANT OPTION FOR INSERT ON fw_audit_entry FROM framework_audit_writer"),
        ("GRANT SELECT ON notes TO framework_audit_writer", "REVOKE SELECT ON notes FROM framework_audit_writer"),
        ("CREATE ROLE audit_extra; GRANT SELECT ON notes TO audit_extra; GRANT audit_extra TO framework_audit_writer",
         "REVOKE audit_extra FROM framework_audit_writer; REVOKE SELECT ON notes FROM audit_extra; DROP ROLE audit_extra"),
        # A non-inheriting login reaches a member role's privileges with SET ROLE.
        ("CREATE ROLE audit_deleter; GRANT DELETE ON fw_audit_entry TO audit_deleter; "
         "ALTER ROLE framework_audit_writer NOINHERIT; GRANT audit_deleter TO framework_audit_writer",
         "REVOKE audit_deleter FROM framework_audit_writer; ALTER ROLE framework_audit_writer INHERIT; "
         "REVOKE DELETE ON fw_audit_entry FROM audit_deleter; DROP ROLE audit_deleter"),
        # Predefined roles grant no table privilege but server-side effects.
        ("GRANT pg_execute_server_program TO framework_audit_writer",
         "REVOKE pg_execute_server_program FROM framework_audit_writer"),
        # Relations outside the public schema count too.
        ("CREATE SCHEMA audit_other; CREATE TABLE audit_other.kept (x int); "
         "GRANT SELECT ON audit_other.kept TO framework_audit_writer", "DROP SCHEMA audit_other CASCADE"),
        # A SECURITY DEFINER function runs with its owner's privileges.
        ("CREATE FUNCTION audit_prune() RETURNS void LANGUAGE sql SECURITY DEFINER "
         "AS $$DELETE FROM fw_audit_entry WHERE position > 0$$", "DROP FUNCTION audit_prune()"),
        # CREATE on another schema lets the login plant objects (for example
        # a function or operator that shadows a later lookup).
        ("CREATE SCHEMA audit_create; GRANT CREATE ON SCHEMA audit_create TO framework_audit_writer",
         "DROP SCHEMA audit_create CASCADE"),
        # Owning a schema implies its privileges; with CREATE revoked from the
        # owner, ownership still allows granting it back.
        ("CREATE SCHEMA audit_owned AUTHORIZATION framework_audit_writer", "DROP SCHEMA audit_owned CASCADE"),
        ("CREATE SCHEMA audit_owned AUTHORIZATION framework_audit_writer; "
         "REVOKE ALL ON SCHEMA audit_owned FROM framework_audit_writer", "DROP SCHEMA audit_owned CASCADE"),
        # Privileges outside relations: large objects (ACL, PUBLIC ACL,
        # ownership, lo_compat_privileges) and foreign-data wrapper or server USAGE.
        ("SELECT lo_from_bytea(424201, 'x'); GRANT SELECT ON LARGE OBJECT 424201 TO framework_audit_writer",
         "SELECT lo_unlink(424201)"),
        ("SELECT lo_from_bytea(424202, 'x'); GRANT UPDATE ON LARGE OBJECT 424202 TO PUBLIC",
         "SELECT lo_unlink(424202)"),
        ("SELECT lo_from_bytea(424203, 'x'); ALTER LARGE OBJECT 424203 OWNER TO framework_audit_writer",
         "SELECT lo_unlink(424203)"),
        ("ALTER ROLE framework_audit_writer SET lo_compat_privileges = on", "ALTER ROLE framework_audit_writer RESET lo_compat_privileges"),
        ("CREATE FOREIGN DATA WRAPPER audit_fdw; GRANT USAGE ON FOREIGN DATA WRAPPER audit_fdw TO framework_audit_writer",
         "DROP FOREIGN DATA WRAPPER audit_fdw CASCADE"),
        ("CREATE FOREIGN DATA WRAPPER audit_fdw; CREATE SERVER audit_server FOREIGN DATA WRAPPER audit_fdw; "
         "GRANT USAGE ON FOREIGN SERVER audit_server TO framework_audit_writer", "DROP FOREIGN DATA WRAPPER audit_fdw CASCADE"),
    ] + inherit_false("framework_audit_writer"):
        sql(grant, role="MIGRATION" if not any(w in grant for w in ("ROLE", "pg_", "SCHEMA", "LARGE OBJECT", "lo_", "FOREIGN")) else "ADMIN")
        try:
            lines, _, _ = append(1)
            if lines != ["error:unsafe_role"]:
                accepted.append(("writer", grant, lines))
        finally:
            sql(revoke, role="MIGRATION" if not any(w in revoke for w in ("ROLE", "pg_", "SCHEMA", "LARGE OBJECT", "lo_", "FOREIGN")) else "ADMIN")
    for grant, revoke in [
        ("GRANT INSERT ON fw_audit_entry TO framework_audit_reader",
         "REVOKE INSERT ON fw_audit_entry FROM framework_audit_reader"),
        ("GRANT UPDATE (position) ON fw_audit_head TO framework_audit_reader",
         "REVOKE UPDATE (position) ON fw_audit_head FROM framework_audit_reader"),
        ("GRANT INSERT ON fw_operator_grant_use TO framework_audit_reader",
         "REVOKE INSERT ON fw_operator_grant_use FROM framework_audit_reader"),
        ("REVOKE SELECT ON fw_operator_grant_use FROM framework_audit_reader",
         "GRANT SELECT ON fw_operator_grant_use TO framework_audit_reader"),
        ("GRANT SELECT ON notes TO framework_audit_reader", "REVOKE SELECT ON notes FROM framework_audit_reader"),
        ("CREATE ROLE audit_mover; GRANT UPDATE ON fw_audit_head TO audit_mover; "
         "ALTER ROLE framework_audit_reader NOINHERIT; GRANT audit_mover TO framework_audit_reader",
         "REVOKE audit_mover FROM framework_audit_reader; ALTER ROLE framework_audit_reader INHERIT; "
         "REVOKE UPDATE ON fw_audit_head FROM audit_mover; DROP ROLE audit_mover"),
        ("CREATE FUNCTION audit_prune() RETURNS void LANGUAGE sql SECURITY DEFINER "
         "AS $$DELETE FROM fw_audit_entry WHERE position > 0$$", "DROP FUNCTION audit_prune()"),
        ("CREATE SCHEMA audit_create; GRANT CREATE ON SCHEMA audit_create TO framework_audit_reader",
         "DROP SCHEMA audit_create CASCADE"),
        ("CREATE SCHEMA audit_owned AUTHORIZATION framework_audit_reader", "DROP SCHEMA audit_owned CASCADE"),
        # Privileges outside relations: large objects (ACL, PUBLIC ACL,
        # ownership, lo_compat_privileges) and foreign-data wrapper or server USAGE.
        ("SELECT lo_from_bytea(424211, 'x'); GRANT SELECT ON LARGE OBJECT 424211 TO framework_audit_reader",
         "SELECT lo_unlink(424211)"),
        ("SELECT lo_from_bytea(424212, 'x'); GRANT UPDATE ON LARGE OBJECT 424212 TO PUBLIC",
         "SELECT lo_unlink(424212)"),
        ("SELECT lo_from_bytea(424213, 'x'); ALTER LARGE OBJECT 424213 OWNER TO framework_audit_reader",
         "SELECT lo_unlink(424213)"),
        ("ALTER ROLE framework_audit_reader SET lo_compat_privileges = on", "ALTER ROLE framework_audit_reader RESET lo_compat_privileges"),
        ("CREATE FOREIGN DATA WRAPPER audit_fdw; GRANT USAGE ON FOREIGN DATA WRAPPER audit_fdw TO framework_audit_reader",
         "DROP FOREIGN DATA WRAPPER audit_fdw CASCADE"),
        ("CREATE FOREIGN DATA WRAPPER audit_fdw; CREATE SERVER audit_server FOREIGN DATA WRAPPER audit_fdw; "
         "GRANT USAGE ON FOREIGN SERVER audit_server TO framework_audit_reader", "DROP FOREIGN DATA WRAPPER audit_fdw CASCADE"),
    ] + inherit_false("framework_audit_reader"):
        sql(grant, role="MIGRATION" if not any(w in grant for w in ("ROLE", "SCHEMA", "LARGE OBJECT", "lo_", "FOREIGN")) else "ADMIN")
        try:
            outcomes = (verify()[0], run("read", "0").strip())
            if outcomes != ("store unsafe_role", "error:unsafe_role"):
                accepted.append(("reader", grant, outcomes))
        finally:
            sql(revoke, role="MIGRATION" if not any(w in revoke for w in ("ROLE", "SCHEMA", "LARGE OBJECT", "lo_", "FOREIGN")) else "ADMIN")
    for login, grant, outcome in accepted:
        print(f"ACCEPTED {login}: {grant} -> {outcome}", flush=True)
    assert not accepted, f"{len(accepted)} excess grants accepted"
    assert count() == before and head() == positions
    # The wrong login is refused even with the writer's exact privileges.
    env = dict(ENV, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=uri("framework_audit_reader"))
    assert run("append", "1", "FRAMEWORK_AUDIT_WRITER_DATABASE_URL", env=env).splitlines()[0] == "error:unsafe_role"
    assert append(1)[0] == [f"ok {before + 1}"]


@case("full capacity returns full and adds no row")
def _():
    position = int(sql("SELECT position FROM fw_audit_head"))
    sql(f"UPDATE fw_audit_head SET capacity = {position}")
    try:
        before = count()
        assert append(2)[0] == ["error:full", "error:full"]
        assert count() == before and head() == f"{position}:{position}"
    finally:
        sql("UPDATE fw_audit_head SET capacity = 4096")
    assert append(1)[0] == [f"ok {position + 1}"]
    assert verify()[0] == f"verified {position + 1} head {position + 1}"


@case("two processes append one gap-free chain")
def _():
    start = count()
    def racer(_):
        return run("append", "50", "FRAMEWORK_AUDIT_WRITER_DATABASE_URL", timeout=300)
    with ThreadPoolExecutor(2) as pool:
        outputs = list(pool.map(racer, range(2)))
    positions = []
    for output in outputs:
        lines = output.splitlines()
        assert lines[-1].split()[3] == "0", lines[-1]
        oks = [int(line.split()[1]) for line in lines[:-1] if line.startswith("ok ")]
        assert len(oks) == 50, lines[:-1]
        positions += oks
    assert sorted(positions) == list(range(start + 1, start + 101)), positions
    assert sql("SELECT count(*) = max(position) AND min(position) = 1 FROM fw_audit_entry") == "t"
    assert verify()[0] == f"verified {start + 100} head {start + 100}"
    print("race busy retries:", sum(int(o.splitlines()[-1].split()[5]) for o in outputs), flush=True)


@case("lost commit acknowledgement is commit_unknown, visible and not retried")
def _():
    statements.enable("framework_audit_writer")
    before = count()
    seen = {}
    # The append's first COMMIT ends the pre-signing read; the second is the write.
    with owned_gate(commit_number=2) as gate:
        gate.armed.set()
        with ThreadPoolExecutor(1) as pool:
            def withheld():
                return run("append", "1", "AUDIT_WRITER_ACK_URI")
            def observed():
                pending = pool.submit(withheld)
                try:
                    assert gate.confirmed.wait(timeout=10), "missing owned COMMIT witness"
                    seen["rows"] = count()
                finally:
                    gate.release.set()
                return pending.result(timeout=60)
            output, texts = statements.texts(observed)
    assert gate.selected == 1 and gate.commits_seen == 2 and not gate.errors, (gate.selected, gate.errors)
    assert output.splitlines()[0] == "error:commit_unknown", output
    inserts = sum(1 for t in texts if t.startswith("INSERT INTO") and "fw_audit_entry" in t)
    commits = sum(1 for t in texts if t.upper() == "COMMIT")
    # One write and no retry: the read's COMMIT and the write's COMMIT only.
    assert (inserts, commits) == (1, 2), (inserts, commits)
    assert seen == {"rows": before + 1}, seen
    # A fresh connection sees the committed entry and the chain still verifies.
    assert count() == before + 1
    assert run("read", str(before)) == f"page 1 {before + 1} {before + 1} head {before + 1}\n"
    assert verify()[0] == f"verified {before + 1} head {before + 1}"


@case("pre-commit rollback control")
def _():
    before, positions = count(), head()
    sql("""CREATE FUNCTION fixture_refuse_audit() RETURNS trigger LANGUAGE plpgsql AS
      $$BEGIN RAISE EXCEPTION 'fixture refuses insert'; END$$;
      CREATE TRIGGER fixture_refuse_audit BEFORE INSERT ON fw_audit_entry
      FOR EACH ROW EXECUTE FUNCTION fixture_refuse_audit()""")
    try:
        output, texts = statements.texts(lambda: run("append", "1", "FRAMEWORK_AUDIT_WRITER_DATABASE_URL"))
    finally:
        sql("DROP TRIGGER fixture_refuse_audit ON fw_audit_entry; DROP FUNCTION fixture_refuse_audit()")
    assert output.splitlines()[0] == "error:unavailable", output
    inserts = sum(1 for t in texts if t.startswith("INSERT INTO") and "fw_audit_entry" in t)
    commits = sum(1 for t in texts if t.upper() == "COMMIT")
    # One write attempt, rolled back before COMMIT and not retried: the only
    # COMMIT is the pre-signing read's.
    assert (inserts, commits) == (1, 1), (inserts, commits)
    assert count() == before and head() == positions
    assert append(1)[0] == [f"ok {before + 1}"]


@case("owner modification and deletion are detected")
def _():
    total = count()
    original = sql("SELECT operation FROM fw_audit_entry WHERE position = 2")
    sql("UPDATE fw_audit_entry SET operation = 'rollback' WHERE position = 2")
    try:
        assert verify()[0] == "invalid 2 bad_signature"
    finally:
        sql(f"UPDATE fw_audit_entry SET operation = '{original}' WHERE position = 2")
    # Position 3 is an intent (position 1 is the installation entry).
    assert sql("SELECT phase FROM fw_audit_entry WHERE position = 3") == "intent"
    sql("UPDATE fw_audit_entry SET phase = 'outcome', outcome = 'succeeded', exit_status = 0 WHERE position = 3 "
        "AND phase = 'intent'")
    assert verify()[0] == "invalid 3 bad_signature"
    sql("UPDATE fw_audit_entry SET phase = 'intent', outcome = NULL, exit_status = NULL WHERE position = 3")
    assert verify()[0] == f"verified {total} head {total}"
    sql("CREATE TABLE audit_saved AS SELECT * FROM fw_audit_entry WHERE position = 3; "
        "DELETE FROM fw_audit_entry WHERE position = 3")
    try:
        assert verify()[0] == "invalid 3 gap"
    finally:
        sql("INSERT INTO fw_audit_entry SELECT * FROM audit_saved; DROP TABLE audit_saved")
    # A swapped pair of signatures is detected at the first position.
    sql("UPDATE fw_audit_entry e SET signature = s.signature FROM fw_audit_entry s "
        "WHERE (e.position, s.position) IN ((4, 5), (5, 4))")
    try:
        assert verify()[0] == "invalid 4 bad_signature"
    finally:
        sql("UPDATE fw_audit_entry e SET signature = s.signature FROM fw_audit_entry s "
            "WHERE (e.position, s.position) IN ((4, 5), (5, 4))")
    assert verify()[0] == f"verified {total} head {total}"


@case("tail truncation is detected only with an expected head")
def _():
    total = count()
    sql(f"""CREATE TABLE audit_tail AS SELECT * FROM fw_audit_entry WHERE position = {total};
        CREATE TABLE audit_head AS SELECT * FROM fw_audit_head;
        DELETE FROM fw_audit_entry WHERE position = {total};
        UPDATE fw_audit_head SET position = {total - 1},
          last_signature = (SELECT signature FROM fw_audit_entry WHERE position = {total - 1}),
          last_time_ms = (SELECT time_ms FROM fw_audit_entry WHERE position = {total - 1})""")
    try:
        assert verify()[0] == f"verified {total - 1} head {total - 1}"
        assert verify(str(total))[0] == f"truncated {total - 1} {total}"
    finally:
        sql("""INSERT INTO fw_audit_entry SELECT * FROM audit_tail;
            UPDATE fw_audit_head h SET position = s.position, last_signature = s.last_signature,
              last_time_ms = s.last_time_ms FROM audit_head s; DROP TABLE audit_tail, audit_head""")
    assert verify(str(total))[0] == f"verified {total} head {total}"
    # Deleting the newest entry without the head rewrite is a gap.
    sql(f"CREATE TABLE audit_tail AS SELECT * FROM fw_audit_entry WHERE position = {total}; "
        f"DELETE FROM fw_audit_entry WHERE position = {total}")
    try:
        assert verify()[0] == f"invalid {total} head_mismatch"
    finally:
        sql("INSERT INTO fw_audit_entry SELECT * FROM audit_tail; DROP TABLE audit_tail")


@case("a head time unlike the last entry's is a head mismatch")
def _():
    total = count()
    saved = sql("SELECT last_time_ms FROM fw_audit_head")
    # The writer may update last_time_ms; a future time would block appends.
    sql("SET ROLE framework_audit_writer; UPDATE fw_audit_head SET last_time_ms = last_time_ms + 1000000000")
    try:
        result = verify()[0]
        assert result == f"invalid {total} head_mismatch", result
    finally:
        sql(f"UPDATE fw_audit_head SET last_time_ms = {saved}")
    assert verify()[0] == f"verified {total} head {total}"


@case("an entry past the head in one snapshot is refused")
def _():
    total = count()
    sql(f"INSERT INTO fw_audit_entry SELECT {total + 1}, time_ms, application, version, operation, effect_kind, "
        f"environment, phase, outcome, code, exit_status, trace, login, key_id, signature "
        f"FROM fw_audit_entry WHERE position = {total}")
    try:
        assert verify()[0] == f"invalid {total + 1} beyond_head"
    finally:
        sql(f"DELETE FROM fw_audit_entry WHERE position = {total + 1}")


def granted(grant, uses_count=1, start=-60000, end=600000, installation=INSTALLATION, operator="own",
            env=None):
    return run("append-granted", grant, str(uses_count), str(start), str(end), installation, operator,
               env=env).strip()


@case("a granted append records the grant in the entry and its use row atomically")
def _():
    grant = secrets.token_hex(16)
    before, rows = count(), use_rows()
    out = granted(grant)
    assert out == f"ok {before + 1}", out
    assert uses(grant) == "1"
    assert sql(f"SELECT \"grant\" || ':' || ordinal || ':' || position FROM fw_operator_grant_use "
               f"WHERE \"grant\" = '{grant}'") == f"{grant}:1:{before + 1}"
    assert sql(f"SELECT message_version || ':' || \"grant\" || ':' || grant_key FROM fw_audit_entry "
               f"WHERE position = {before + 1}") == f"2:{grant}:framework-operator-1"
    # An ungranted append is a v2 entry without grant columns and no use row.
    assert append(1)[0] == [f"ok {before + 2}"]
    assert sql(f"SELECT message_version || ':' || coalesce(\"grant\", '-') || ':' || coalesce(grant_key, '-') "
               f"FROM fw_audit_entry WHERE position = {before + 2}") == "2:-:-"
    assert use_rows() == (rows + "," if rows else "") + f"{grant}:1:{before + 1}"
    assert verify()[0] == f"verified {before + 2} head {before + 2}"


@case("two processes racing one single-use grant produce one intent and one use row")
def _():
    grant = secrets.token_hex(16)
    before = count()
    with ThreadPoolExecutor(2) as pool:
        outputs = sorted(pool.map(lambda _: granted(grant), range(2)))
    assert outputs == ["error:grant_exhausted", f"ok {before + 1}"], outputs
    assert count() == before + 1 and uses(grant) == "1"
    # A bounded grant admits exactly its uses, also under a race.
    bounded = secrets.token_hex(16)
    with ThreadPoolExecutor(4) as pool:
        outputs = list(pool.map(lambda _: granted(bounded, uses_count=3), range(4)))
    assert sum(1 for o in outputs if o.startswith("ok ")) == 3, outputs
    assert outputs.count("error:grant_exhausted") == 1, outputs
    assert uses(bounded) == "3" and count() == before + 4
    assert sql(f"SELECT string_agg(ordinal::text, ',' ORDER BY ordinal) FROM fw_operator_grant_use "
               f"WHERE \"grant\" = '{bounded}'") == "1,2,3"


@case("a full grant adds no row")
def _():
    grant = secrets.token_hex(16)
    assert granted(grant, uses_count=2).startswith("ok ")
    assert granted(grant, uses_count=2).startswith("ok ")
    before, rows, position = count(), use_rows(), head()
    assert granted(grant, uses_count=2) == "error:grant_exhausted"
    assert count() == before and use_rows() == rows and head() == position


@case("database time decides expiry; an expired or future grant adds no row")
def _():
    before, rows, position = count(), use_rows(), head()
    assert granted(secrets.token_hex(16), start=-600000, end=-1000) == "error:grant_expired"
    assert granted(secrets.token_hex(16), start=120000, end=600000) == "error:grant_expired"
    assert count() == before and use_rows() == rows and head() == position


@case("an installation, environment or operator pin mismatch writes nothing")
def _():
    before, rows, position = count(), use_rows(), head()
    assert granted(secrets.token_hex(16), installation="ffeeddccbbaa99887766554433221100") == "error:grant_mismatch"
    assert granted(secrets.token_hex(16), installation="-") == "error:grant_mismatch"
    assert granted(secrets.token_hex(16), operator="other") == "error:grant_unavailable"
    for environment in ("development", "test"):
        assert run("append-env", environment) == "error:grant_mismatch\n", environment
    assert count() == before and use_rows() == rows and head() == position
    # A head pin that differs from the grant's operator key (as after an
    # owner rewrite) is grant_unavailable; an installed head cannot lose it.
    saved = sql("SELECT operator_key_fingerprint FROM fw_audit_head")
    sql("UPDATE fw_audit_head SET operator_key_fingerprint = repeat('0', 96)", role="MIGRATION")
    try:
        assert granted(secrets.token_hex(16)) == "error:grant_unavailable"
    finally:
        sql(f"UPDATE fw_audit_head SET operator_key_fingerprint = '{saved}'", role="MIGRATION")
    sql("UPDATE fw_audit_head SET operator_key_fingerprint = NULL", role="MIGRATION", error="23514")
    assert count() == before and use_rows() == rows and head() == position


@case("a fault between the intent and its use row commits neither")
def _():
    before, rows, position = count(), use_rows(), head()
    for table in ("fw_operator_grant_use", "fw_audit_entry"):
        sql(f"""CREATE FUNCTION fixture_fault() RETURNS trigger LANGUAGE plpgsql AS
          $$BEGIN RAISE EXCEPTION 'fixture fault'; END$$;
          CREATE TRIGGER fixture_fault BEFORE INSERT ON {table}
          FOR EACH ROW EXECUTE FUNCTION fixture_fault()""")
        try:
            grant = secrets.token_hex(16)
            assert granted(grant) == "error:unavailable", table
            assert uses(grant) == "0", table
        finally:
            sql(f"DROP TRIGGER fixture_fault ON {table}; DROP FUNCTION fixture_fault()")
        assert count() == before and use_rows() == rows and head() == position, table
    assert verify()[0] == f"verified {before} head {before}"


@case("a lost acknowledgement on a granted append is commit_unknown with intent and use both visible")
def _():
    statements.enable("framework_audit_writer")
    grant = secrets.token_hex(16)
    before, rows = count(), use_rows()
    seen = {}
    with owned_gate(commit_number=2) as gate:
        gate.armed.set()
        with ThreadPoolExecutor(1) as pool:
            def withheld():
                return granted(grant, env=dict(ENV, FRAMEWORK_AUDIT_WRITER_DATABASE_URL=ENV["AUDIT_WRITER_ACK_URI"]))
            def observed():
                pending = pool.submit(withheld)
                try:
                    assert gate.confirmed.wait(timeout=10), "missing owned COMMIT witness"
                    seen["state"] = (count(), uses(grant))
                finally:
                    gate.release.set()
                return pending.result(timeout=60)
            output, texts = statements.texts(observed)
    assert gate.selected == 1 and gate.commits_seen == 2 and not gate.errors, (gate.selected, gate.errors)
    assert output == "error:commit_unknown", output
    entries_inserted = sum(1 for t in texts if t.startswith("INSERT INTO") and "fw_audit_entry" in t)
    uses_inserted = sum(1 for t in texts if t.startswith("INSERT INTO") and "fw_operator_grant_use" in t)
    commits = sum(1 for t in texts if t.upper() == "COMMIT")
    assert (entries_inserted, uses_inserted, commits) == (1, 1, 2), (entries_inserted, uses_inserted, commits)
    # Both or neither on a fresh connection: here the commit happened, so both.
    assert seen == {"state": (before + 1, "1")}, seen
    assert count() == before + 1 and uses(grant) == "1"
    assert use_rows().endswith(f"{grant}:1:{before + 1}")
    # Not retried: a rerun with the same single-use grant is exhausted.
    assert granted(grant) == "error:grant_exhausted"
    assert verify()[0] == f"verified {before + 1} head {before + 1}"


def grant_append(mode, grant, trace, phase="intent", uses_count=1):
    """One granted draft with its own trace: [consume] records a use, [carry]
    records none and needs this trace's intent use of the same grant."""
    return run("append-grant", mode, grant, str(uses_count), "-60000", "600000", INSTALLATION, "own", trace,
               phase).strip()


def grant_columns(position):
    return sql(f"SELECT phase || ':' || message_version || ':' || coalesce(\"grant\", '-') || ':' || "
               f"coalesce(grant_key, '-') || ':' || trace FROM fw_audit_entry WHERE position = {position}")


@case("a granted invocation's intent and outcome both carry a single-use grant")
def _():
    grant, trace = secrets.token_hex(16), secrets.token_hex(16)
    before = count()
    assert grant_append("consume", grant, trace) == f"ok {before + 1}"
    assert grant_append("carry", grant, trace, phase="outcome") == f"ok {before + 2}"
    assert uses(grant) == "1"
    assert sql(f"SELECT position FROM fw_operator_grant_use WHERE \"grant\" = '{grant}'") == str(before + 1)
    assert grant_columns(before + 1) == f"intent:2:{grant}:framework-operator-1:{trace}"
    assert grant_columns(before + 2) == f"outcome:2:{grant}:framework-operator-1:{trace}"
    # A bounded read-style grant carries too, without spending a use.
    bounded = secrets.token_hex(16)
    assert grant_append("consume", bounded, trace, uses_count=2) == f"ok {before + 3}"
    assert grant_append("carry", bounded, trace, phase="outcome", uses_count=2) == f"ok {before + 4}"
    assert uses(bounded) == "1"
    assert verify()[0] == f"verified {before + 4} head {before + 4}"


@case("carrying a grant needs this invocation's intent use of that grant")
def _():
    grant, trace, other_trace = secrets.token_hex(16), secrets.token_hex(16), secrets.token_hex(16)
    assert grant_append("consume", grant, trace).startswith("ok ")
    other = secrets.token_hex(16)
    assert grant_append("consume", other, other_trace).startswith("ok ")
    # A use recorded on an outcome (as the installation entry records the
    # bootstrap grant) is not an intent.
    on_outcome, outcome_trace = secrets.token_hex(16), secrets.token_hex(16)
    assert grant_append("consume", on_outcome, outcome_trace, phase="outcome").startswith("ok ")
    before, rows, position = count(), use_rows(), head()
    refused = [
        ("no use", grant_append("carry", secrets.token_hex(16), trace, phase="outcome")),
        ("another trace", grant_append("carry", grant, other_trace, phase="outcome")),
        ("another grant", grant_append("carry", other, trace, phase="outcome")),
        ("an outcome use", grant_append("carry", on_outcome, outcome_trace, phase="outcome")),
        ("an intent", grant_append("carry", grant, trace, phase="intent")),
    ]
    assert all(out == "error:grant_mismatch" for _, out in refused), refused
    assert count() == before and use_rows() == rows and head() == position


@case("the locked use recount refuses a use recorded after the short read")
def _():
    # The writer credentials can insert a use row without an entry of their
    # own (a documented residual); the head does not move, so only the
    # recount under the head lock sees it. Without that recount the stale
    # count inserts the entry, fails on (grant, ordinal) and retries.
    statements.enable("framework_audit_writer")
    grant = secrets.token_hex(16)
    ready, go = root / f"paused-{grant}.ready", root / f"paused-{grant}.go"
    before, position = count(), head()
    free = sql("SELECT min(position) FROM fw_audit_entry e WHERE NOT EXISTS "
               "(SELECT FROM fw_operator_grant_use u WHERE u.position = e.position)")

    def paused():
        process = subprocess.Popen([fixture, "append-granted-paused", grant, str(ready), str(go)], env=ENV,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            deadline = time.monotonic() + 30
            while not ready.exists():
                assert process.poll() is None and time.monotonic() < deadline, "fixture did not pause"
                time.sleep(0.02)
            sql(f"SET ROLE framework_audit_writer; INSERT INTO fw_operator_grant_use VALUES ('{grant}', 1, {free})")
            go.touch()
            out, err = process.communicate(timeout=60)
        finally:
            if process.poll() is None:
                process.kill()
                process.communicate()
        assert process.returncode == 0, err[-300:]
        return out.strip()

    output, texts = statements.texts(paused)
    assert output == "error:grant_exhausted signs 1", output
    inserted = sum(1 for t in texts if t.startswith("INSERT INTO") and "fw_audit_entry" in t)
    assert inserted == 0, ("entry inserted before the locked recount", inserted)
    assert count() == before and head() == position and uses(grant) == "1"
    # The forged use row points at an entry without that grant, which
    # verification reports; remove it as the table owner.
    assert verify()[0] == "grant_use_mismatch"
    sql(f"DELETE FROM fw_operator_grant_use WHERE \"grant\" = '{grant}'", role="MIGRATION")
    assert verify()[0] == f"verified {before} head {before}"


def plain(phase, trace):
    """One ungranted draft with its own trace and phase."""
    return run("append-trace", phase, trace).strip()


def forge_after(phase, grant, trace):
    """Insert a correctly signed v2 entry after the head as the table owner,
    moving the head to it; returns a function that removes it again."""
    fields = run("forge-v2-after", phase, grant, trace).strip().split("|")
    assert len(fields) == 15, fields
    (position, time_ms, application, version, operation, effect, environment, phase_, outcome, exit_status,
     trace_, key_id, grant_, grant_key, signature) = fields
    value = lambda text: "NULL" if text == "" else f"'{text}'"  # noqa: E731
    sql(f"""CREATE TABLE audit_head_forged AS SELECT * FROM fw_audit_head;
        INSERT INTO fw_audit_entry (position, time_ms, application, version, operation, effect_kind, environment,
          phase, outcome, code, exit_status, trace, login, key_id, signature, message_version, "grant", grant_key)
        VALUES ({position}, {time_ms}, '{application}', '{version}', '{operation}', '{effect}', '{environment}',
          '{phase_}', {value(outcome)}, NULL, {exit_status or 'NULL'}, '{trace_}', 'framework_audit_writer',
          '{key_id}', '{signature}', 2, {value(grant_)}, {value(grant_key)});
        UPDATE fw_audit_head SET position = {position}, last_signature = '{signature}', last_time_ms = {time_ms}""",
        role="MIGRATION")

    def restore():
        sql(f"""DELETE FROM fw_audit_entry WHERE position = {position};
            UPDATE fw_audit_head h SET position = s.position, last_signature = s.last_signature,
              last_time_ms = s.last_time_ms FROM audit_head_forged s; DROP TABLE audit_head_forged""",
            role="MIGRATION")
    return restore


@case("carrying a grant needs the intent entry's own grant, not only a use row")
def _():
    # A holder of the writer credential can insert a use row by itself (a
    # documented residual). It must not let an outcome carry a grant that
    # its intent never consumed.
    grant, trace = secrets.token_hex(16), secrets.token_hex(16)
    out = plain("intent", trace)
    assert out.startswith("ok "), out
    position = out.split()[1]
    sql(f"SET ROLE framework_audit_writer; INSERT INTO fw_operator_grant_use VALUES ('{grant}', 1, {position})")
    try:
        before, position_before = count(), head()
        assert grant_append("carry", grant, trace, phase="outcome") == "error:grant_mismatch"
        assert count() == before and head() == position_before
    finally:
        sql(f"DELETE FROM fw_operator_grant_use WHERE \"grant\" = '{grant}'", role="MIGRATION")


@case("a granted intent's grant is carried by one outcome only")
def _():
    grant, trace = secrets.token_hex(16), secrets.token_hex(16)
    before = count()
    assert grant_append("consume", grant, trace, uses_count=2) == f"ok {before + 1}"
    assert grant_append("carry", grant, trace, phase="outcome", uses_count=2) == f"ok {before + 2}"
    rows, position = use_rows(), head()
    assert grant_append("carry", grant, trace, phase="outcome", uses_count=2) == "error:grant_mismatch"
    assert count() == before + 2 and use_rows() == rows and head() == position
    assert verify()[0] == f"verified {before + 2} head {before + 2}"


@case("verify cross-checks every grant use with its entries")
def _():
    total = count()
    grant, trace = secrets.token_hex(16), secrets.token_hex(16)
    assert grant_append("consume", grant, trace) == f"ok {total + 1}"
    assert grant_append("carry", grant, trace, phase="outcome") == f"ok {total + 2}"
    open_trace = secrets.token_hex(16)
    assert plain("intent", open_trace) == f"ok {total + 3}"
    total += 3
    assert verify()[0] == f"verified {total} head {total}"
    ungranted = sql("SELECT min(position) FROM fw_audit_entry e WHERE \"grant\" IS NULL AND NOT EXISTS "
                    "(SELECT FROM fw_operator_grant_use u WHERE u.position = e.position)")
    other = secrets.token_hex(16)
    observed = []
    for change, undo in [
            # A use row at an entry that records no grant.
            (f"INSERT INTO fw_operator_grant_use VALUES ('{other}', 1, {ungranted})",
             f"DELETE FROM fw_operator_grant_use WHERE \"grant\" = '{other}'"),
            # A granted intent without its use row.
            (f"DELETE FROM fw_operator_grant_use WHERE \"grant\" = '{grant}'",
             f"INSERT INTO fw_operator_grant_use VALUES ('{grant}', 1, {total - 2})"),
            # A use row naming another grant than its entry.
            (f"UPDATE fw_operator_grant_use SET \"grant\" = '{other}' WHERE \"grant\" = '{grant}'",
             f"UPDATE fw_operator_grant_use SET \"grant\" = '{grant}' WHERE \"grant\" = '{other}'"),
            # Ordinals that do not count 1, 2, ... in position order.
            (f"UPDATE fw_operator_grant_use SET ordinal = 2 WHERE \"grant\" = '{grant}'",
             f"UPDATE fw_operator_grant_use SET ordinal = 1 WHERE \"grant\" = '{grant}'"),
            # A use row at the outcome that carries the grant.
            (f"INSERT INTO fw_operator_grant_use VALUES ('{grant}', 2, {total - 1})",
             f"DELETE FROM fw_operator_grant_use WHERE \"grant\" = '{grant}' AND ordinal = 2")]:
        sql(change, role="MIGRATION")
        try:
            observed.append((change, verify()[0]))
        finally:
            sql(undo, role="MIGRATION")
    assert all(result == "grant_use_mismatch" for _, result in observed), observed
    assert verify()[0] == f"verified {total} head {total}"
    # Signed outcomes whose grant differs from their intent's, or a second
    # outcome carrying an intent's grant.
    for phase, forged_grant, forged_trace in (("outcome", other, open_trace), ("outcome", "-", trace),
                                              ("outcome", grant, trace), ("outcome", other, secrets.token_hex(16))):
        restore = forge_after(phase, forged_grant, forged_trace)
        try:
            observed.append(((phase, forged_grant == grant, forged_trace == trace), verify()[0]))
        finally:
            restore()
    assert all(result == "grant_use_mismatch" for _, result in observed), observed
    assert verify()[0] == f"verified {total} head {total}"


@case("verify cross-checks the head installation and environment with the installation entry")
def _():
    total = count()
    for column, value in (("installation", "repeat('f', 32)"), ("installation_environment", "'test'")):
        saved = sql(f"SELECT {column} FROM fw_audit_head")
        sql(f"UPDATE fw_audit_head SET {column} = {value}", role="MIGRATION")
        try:
            assert verify()[0] == "installation_mismatch", column
        finally:
            sql(f"UPDATE fw_audit_head SET {column} = '{saved}'", role="MIGRATION")
    assert verify()[0] == f"verified {total} head {total}"


@case("a v1 entry after v2 entries is version_order")
def _():
    total = count()
    fields = run("forge-v1-after").strip().split("|")
    assert len(fields) == 11, fields
    position, time_ms, application, version, operation, effect, environment, phase, trace, key_id, signature = fields
    assert int(position) == total + 1
    sql(f"""CREATE TABLE audit_head_saved AS SELECT * FROM fw_audit_head;
        INSERT INTO fw_audit_entry (position, time_ms, application, version, operation, effect_kind, environment,
          phase, outcome, code, exit_status, trace, login, key_id, signature, message_version)
        VALUES ({position}, {time_ms}, '{application}', '{version}', '{operation}', '{effect}', '{environment}',
          '{phase}', NULL, NULL, NULL, '{trace}', 'framework_audit_writer', '{key_id}', '{signature}', 1);
        UPDATE fw_audit_head SET position = {position}, last_signature = '{signature}', last_time_ms = {time_ms}""",
        role="MIGRATION")
    try:
        assert verify()[0] == f"invalid {position} version_order"
    finally:
        sql(f"""DELETE FROM fw_audit_entry WHERE position = {position};
            UPDATE fw_audit_head h SET position = s.position, last_signature = s.last_signature,
              last_time_ms = s.last_time_ms FROM audit_head_saved s; DROP TABLE audit_head_saved""",
            role="MIGRATION")
    assert verify()[0] == f"verified {total} head {total}"


@case("pages hold at most 256 entries and verification crosses them")
def _():
    total = count()
    if total < 300:
        lines, probes, _ = append(300 - total)
        assert lines[-1] == "ok 300" and probes == 300 - total, lines[-3:]
    assert run("read", "0") == "page 256 1 256 head 300\n"
    assert run("read", "256") == "page 44 257 300 head 300\n"
    assert run("read", "300") == "page 0 0 0 head 300\n"
    result, probes = verify()
    assert result == "verified 300 head 300" and probes == 300, (result, probes)
    # A transaction per page: the reader commits at least twice.
    statements.enable("framework_audit_reader")
    _, texts = statements.texts(lambda: verify())
    begins = sum(1 for t in texts if t.upper().startswith("BEGIN"))
    assert begins >= 2, begins


if failures:
    print(f"{len(failures)} audit store cases failed: {', '.join(failures)}")
    sys.exit(1)
print("Audit store: chain, race, privileges, capacity, commit ambiguity, tampering, paging and migration verified.")
