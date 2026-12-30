"""Installed startup command against an explicitly owned authority database."""
from pathlib import Path
import os
import select
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import require_owned_environment

require_owned_environment()
program, schema, watch = map(Path, sys.argv[1:])
program = program.resolve()
authority = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).resolve()
work = authority.parent
receiver = work / "receiver"
receiver.mkdir(mode=0o700)
config = work / "wal-startup.conf"

def sql(statement, database="postgres"):
    return subprocess.check_output(
        [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
         "-h", authority, "-U", "framework_admin", "-d", database],
        input=statement, text=True, timeout=8).strip()


sql("CREATE DATABASE fw_wal_authority")
def authority_sql(statement):
    return sql(statement, database="fw_wal_authority")

authority_sql("""
    REVOKE ALL ON DATABASE fw_wal_authority FROM PUBLIC;
    REVOKE ALL ON SCHEMA public FROM PUBLIC;
    CREATE ROLE fw_wal_floor_reader LOGIN; CREATE ROLE fw_wal_floor_writer LOGIN;
    GRANT CONNECT ON DATABASE fw_wal_authority TO fw_wal_floor_reader,fw_wal_floor_writer;
    GRANT USAGE ON SCHEMA public TO fw_wal_floor_reader,fw_wal_floor_writer;
""")
authority_sql(schema.read_text())
authority_sql("BEGIN; SET LOCAL search_path = pg_catalog, pg_temp;\n"
              + schema.with_name("reader-view.sql").read_text() + """
    INSERT INTO public.fw_wal_floor VALUES
      ('18446744073709551615', 1, 'fw_replication', 'published_primary', 6,
        'fw_wal_floor_reader', 'fw_wal_floor_reader'::regrole::oid,
        'fw_wal_floor_writer', 'fw_wal_floor_writer'::regrole::oid);
    GRANT SELECT(cluster_id,timeline,physical_role,endpoint_key,floor)
      ON public.fw_wal_floor TO fw_wal_floor_reader,fw_wal_floor_writer;
    GRANT SELECT(reader,reader_oid) ON public.fw_wal_floor TO fw_wal_floor_reader;
    GRANT SELECT ON public.fw_wal_floor_reader TO fw_wal_floor_reader;
    GRANT UPDATE(floor) ON public.fw_wal_floor TO fw_wal_floor_writer;
    COMMIT;
""")
base = dict(
    version="1", sql_role="fw_sql_reader", physical_role="fw_replication",
    sql_sequence="6", sql_bundle="/fixture/private/sql.bundle", sql_sha384="a"*96,
    physical_sequence="7", physical_bundle="/fixture/private/physical.bundle", physical_sha384="b"*96,
    authority_directory=str(authority), authority_login="fw_wal_floor_reader", authority_database="fw_wal_authority",
    receiver_directory=str(receiver), system_identifier="18446744073709551615", timeline="1",
    endpoint_key="published_primary", retry_count="2", retry_initial_ms="200", retry_maximum_ms="800")


def serialize(fields):
    return "".join(f"{name}={value}\n" for name, value in fields.items())


def check(expected=None, *, fields=None, raw=None, mode=0o600, args=("--verify",), pipe=False, linked=False):
    fields = base if fields is None else fields
    body = serialize(fields) if raw is None else raw
    environment = dict(os.environ, PGHOST="/missing/ambient-socket", PGHOSTADDR="invalid-numeric-address",
                       PGUSER="ambient-login", DATABASE_URL="ambient_credential_marker")
    if pipe:
        result = subprocess.run([program, *args], input=body, text=True, capture_output=True,
                                env=environment, timeout=8)
    else:
        config.write_text(body)
        config.chmod(mode)
        second_name = work / "linked.conf"
        if linked:
            os.link(config, second_name)
        try:
            with config.open("rb") as source:
                result = subprocess.run([program, *args], stdin=source, text=True, capture_output=True,
                                        env=environment, timeout=8)
        finally:
            if linked:
                second_name.unlink()
    decision = (result.returncode, result.stdout, result.stderr)
    if expected is None:
        assert decision == (0, "verified_startup\n", ""), decision
    else:
        status = 2 if expected == "arguments" else 1
        assert decision == (status, "", f"wal_startup_refused {expected}\n"), decision


check()
# Rotate the socket directory, preserving the live Unix socket. A fresh
# approval can reach the same database, while the prior approval must retire.
with subprocess.Popen([watch.resolve(), config], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      text=True) as observed:
    try:
        assert select.select([observed.stdout], [], [], 5)[0] and observed.stdout.readline() == "ready\n"
        old = authority.with_name("original-authority-dir")
        name = ".s.PGSQL.5432"
        authority.rename(old)
        try:
            authority.mkdir(mode=0o700)
            (old / name).rename(authority / name)
            check()
            output, _ = observed.communicate(input="check\n", timeout=5)
            assert observed.returncode == 0 and output == "floor_unavailable\n", output
        finally:
            if (authority / name).exists():
                (authority / name).rename(old / name)
            if authority.exists():
                authority.rmdir()
            old.rename(authority)
    finally:
        if observed.poll() is None:
            observed.kill()
            observed.wait(timeout=5)
alias = authority.with_name(authority.name.swapcase())
if alias != authority and alias.exists() and alias.samefile(authority):
    check("configuration", fields=base | {"receiver_directory": alias})
check("private_input", pipe=True)
check("private_input", mode=0o640)
check("private_input", linked=True)
check("arguments", args=())
check("arguments", args=("--verify", "--execute"))
check("configuration", raw=serialize(base) + "command=ambient_credential_marker\n")
check("configuration", raw=serialize(base) + "physical_role=fw_other\n")
check("configuration", raw=serialize(base).rstrip())
check("configuration", raw="a"*8193)
for field, value in [("version", "2"), ("timeline", "01"), ("physical_sha384", "A"*96),
                     ("sql_bundle", "/one/../two"), ("authority_login", "fw_sql_reader"),
                     ("receiver_directory", authority), ("retry_count", "9")]:
    check("configuration", fields=base | {field: value})
for field, value in [("timeline", "2"), ("physical_role", "other_replication"),
                     ("endpoint_key", "other_primary")]:
    check("floor_binding_missing", fields=base | {field: value})
check("floor_unavailable", fields=base | {"authority_login": "fw_wal_floor_writer"})
missing_authority = work / "missing-authority"
missing_authority.mkdir(mode=0o700)
check("floor_unavailable", fields=base | {"authority_directory": missing_authority})
receiver.chmod(0o755)
check("receiver_directory")
receiver.chmod(0o700)
authority_sql("UPDATE public.fw_wal_floor SET floor=7")
check("generation_refused")
check(fields=base | {"physical_sequence": "8"})
print("Private startup input, scoped PG authority, unavailable store and revoked generation qualified")
