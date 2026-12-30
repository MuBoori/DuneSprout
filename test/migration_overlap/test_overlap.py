"""Verify two independently connected application binaries across a typed rollout."""
from contextlib import contextmanager
import os
from pathlib import Path
import selectors
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_catalog as catalog

LEGACY, CURRENT, MIGRATOR = map(lambda value: Path(value).resolve(), sys.argv[1:])
ROLES = ("framework_roll_legacy", "framework_roll_current")
SOCKET = os.environ["FRAMEWORK_TEST_SOCKET"]


def migrate(command, expected):
    result = subprocess.run([MIGRATOR, command], env=os.environ, text=True,
                            capture_output=True, timeout=25)
    assert (result.returncode, result.stdout.strip()) == expected, (
        command, result.returncode, result.stdout, result.stderr)


@contextmanager
def runtime(executable, role):
    env = {key: value for key, value in os.environ.items() if not key.startswith("FRAMEWORK_")}
    env["FRAMEWORK_ENV"] = "test"
    env["FRAMEWORK_ROLL_RUNTIME_URI"] = "postgresql:///?" + urlencode(
        dict(host=SOCKET, dbname="framework_test", user=role))
    with subprocess.Popen([executable], env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE) as child:
        def expect(message):
            with selectors.DefaultSelector() as selector:
                selector.register(child.stdout, selectors.EVENT_READ)
                assert selector.select(8), ("no application response", role, message)
            assert child.stdout.readline().decode().strip() == message, (role, message)

        def send(command):
            child.stdin.write((command + "\n").encode())
            child.stdin.flush()

        def step(command, message):
            send(command)
            expect(message)

        try:
            expect("ready")
            yield step, child.pid
            step("finish", "finished")
            assert child.wait(timeout=5) == 0, child.stderr.read(1024)
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=5)


def backends():
    return catalog.psql("ADMIN", """SELECT usename || ':' || pid FROM pg_stat_activity
      WHERE datname='framework_test' AND usename IN ('framework_roll_legacy','framework_roll_current')
      ORDER BY usename""").splitlines()


def rows():
    return catalog.psql("MIGRATION", """SELECT body || '=' || COALESCE(label, 'null')
      FROM public.rolling_records ORDER BY id""").splitlines()


def main():
    catalog.require_owned_environment()
    assert all(path.is_file() for path in (LEGACY, CURRENT, MIGRATOR)), "rolling release artifacts missing"
    assert catalog.psql("ADMIN", "SHOW fsync") == "on"
    assert catalog.psql("ADMIN", "SHOW synchronous_commit") == "on"
    assert LEGACY != CURRENT and LEGACY.read_bytes() != CURRENT.read_bytes()
    catalog.psql("ADMIN", """CREATE ROLE framework_roll_legacy LOGIN;
      CREATE ROLE framework_roll_current LOGIN;
      GRANT CONNECT ON DATABASE framework_test TO framework_roll_legacy, framework_roll_current""")
    migrate("initial", (0, "applied 1"))
    catalog.psql("MIGRATION", """GRANT USAGE ON SCHEMA public TO framework_roll_legacy, framework_roll_current;
      GRANT SELECT (id,body), INSERT (body) ON public.rolling_records TO framework_roll_legacy, framework_roll_current;
      GRANT USAGE ON SEQUENCE public.rolling_records_id_seq TO framework_roll_legacy, framework_roll_current""")

    with runtime(LEGACY, ROLES[0]) as (old, old_pid):
        old("baseline", "written")
        [legacy_backend] = backends()
        migrate("expand", (0, "applied 1"))
        catalog.psql("MIGRATION", """GRANT SELECT (label), INSERT (label) ON public.rolling_records
          TO framework_roll_current""")
        assert catalog.psql("ADMIN", """SELECT (
          NOT has_column_privilege('framework_roll_legacy','public.rolling_records','label','INSERT,SELECT')
          AND has_column_privilege('framework_roll_current','public.rolling_records','label','INSERT')
          AND has_column_privilege('framework_roll_current','public.rolling_records','label','SELECT')
          AND NOT has_any_column_privilege('framework_roll_legacy','public.rolling_records','UPDATE')
          AND NOT has_any_column_privilege('framework_roll_current','public.rolling_records','UPDATE')
          AND NOT has_table_privilege('framework_roll_current','public.rolling_records','DELETE')
          AND NOT has_table_privilege('framework_roll_legacy','public.rolling_records','DELETE')
          AND NOT has_schema_privilege('framework_roll_current','public','CREATE')
          AND NOT has_schema_privilege('framework_roll_legacy','public','CREATE')
          AND NOT has_schema_privilege('framework_roll_legacy','framework_internal','USAGE')
          AND NOT has_schema_privilege('framework_roll_current','framework_internal','USAGE'))""") == "t"
        with runtime(CURRENT, ROLES[1]) as (new, new_pid):
            sessions = backends()
            assert old_pid != new_pid and len(sessions) == 2 and legacy_backend in sessions
            old("expanded", "written")
            new("expanded", "written")
            new("read-optional", "baseline=null legacy-expanded=null current-expanded=current")
            migrate("contract", (4, "database"))
            migrate("status", (0, "applied applied pending"))
            migrate("backfill", (0, "backfilled 2"))

            old("hold", "held")
            new("overlap", "written")
            assert rows() == ["baseline=backfilled", "legacy-expanded=backfilled",
                              "current-expanded=current", "current-overlap=current"]
            migrate("contract", (4, "busy"))
            migrate("status", (0, "applied applied pending"))
            old("release", "committed")
            migrate("backfill", (0, "backfilled 1"))

            old("arm", "armed")
            assert "legacy-withheld=null" not in rows()
            migrate("contract", (0, "applied 1"))
            migrate("status", (0, "applied applied applied"))
            assert backends() == sessions
            old("release", "conflict")
            new("contracted", "written")
            new("read-required", "baseline=backfilled legacy-expanded=backfilled current-expanded=current "
                "legacy-held=backfilled current-overlap=current current-contracted=current")
            [current_backend] = backends()
            assert current_backend in sessions and current_backend.startswith(ROLES[1] + ":")
            assert all("legacy-withheld" not in row for row in rows())
            migrate("rollback", (0, "rolled-back 1"))
            old("reconnect", "reconnected")
            old("rollback", "written")
            new("read-optional", "baseline=backfilled legacy-expanded=backfilled current-expanded=current "
                "legacy-held=backfilled current-overlap=current current-contracted=current legacy-rollback=null")
            after_rollback = backends()
            assert len(after_rollback) == 2 and current_backend in after_rollback
            assert legacy_backend not in after_rollback
    print("Separate legacy/current binaries and distinct live roles verified expand, held writes, contraction and rollback.")


if __name__ == "__main__":
    main()
