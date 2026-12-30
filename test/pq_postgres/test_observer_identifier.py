"""Compare provisioned observer IDs with PostgreSQL's unsigned physical IDs."""
import os
from pathlib import Path
import subprocess
import sys


def main():
    script = Path(sys.argv[1]).read_text()
    bind_start = script.index("INSERT INTO public.fw_wal_observer_scope")
    bind_end = script.index(";", bind_start) + 1
    binding = script[bind_start:bind_end]
    catalog = "pg_catalog.pg_control_system()"
    assert binding.count(catalog) == 1
    psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
            "-d", os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
    setup = "CREATE ROLE fw_wal_observer LOGIN;\n" + script
    # Exercise the installed INSERT with a synthetic catalog row for each
    # signed SQL representation, retaining the real table constraint.
    exercise = """
CREATE FUNCTION pg_temp.fixture_control(OUT system_identifier bigint, OUT unused int)
LANGUAGE sql AS $$SELECT current_setting('fixture.identifier')::bigint, 0$$;
"""
    cases = [(1, 1), (2**63-1, 2**63-1), (-2**63, 2**63), (-1, 2**64-1)]
    for signed, _ in cases:
        exercise += f"SET fixture.identifier = '{signed}';\n"
        exercise += "DELETE FROM public.fw_wal_observer_scope;\n"
        exercise += binding.replace(catalog, "pg_temp.fixture_control()")
        exercise += "\nSELECT system_identifier FROM public.fw_wal_observer_scope;\n"
    result = subprocess.run(psql, input=setup + exercise, text=True, capture_output=True, timeout=20)
    if result.returncode:
        raise RuntimeError(result.stderr)
    assert result.stdout.splitlines() == [str(expected) for _, expected in cases]


if __name__ == "__main__":
    main()
