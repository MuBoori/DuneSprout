"""Exercise the rebuilt application's reviewed migration in a disposable database."""
from pathlib import Path
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_account_catalog import cli, psql, require_owned_environment


def main(executable, version, checksum):
    require_owned_environment()

    def command(*args):
        return cli(*args, executable=executable)

    rows = command("migrate:status")
    assert all(row["state"] == "pending" for row in rows)
    assert (rows[-1]["version"], rows[-1]["checksum"]) == (version, checksum)
    for entry in rows[:-1]:
        command("migrate", "--expect-version", entry["version"], "--expect-checksum", entry["checksum"])

    def table_exists():
        return psql("MIGRATION", "SELECT to_regclass('public.discovery_workflow_items') IS NOT NULL") == "t"

    pin = ["--expect-version", version, "--expect-checksum", checksum]
    preview = command("migrate", *pin, "--pretend")
    assert len(preview) == 1 and preview[0]["version"] == version
    assert not table_exists()
    assert command("migrate", *pin) == preview
    assert command("migrate:status")[-1]["state"] == "applied"
    assert psql("MIGRATION", "INSERT INTO public.discovery_workflow_items (label) VALUES ('reviewed') RETURNING label") == "reviewed"
    rollback = command("migrate:rollback", *pin, "--pretend")
    assert len(rollback) == 1 and table_exists()
    assert command("migrate:rollback", *pin) == rollback
    assert not table_exists()
    rows = command("migrate:status")
    assert rows[-1]["state"] == "pending" and all(row["state"] == "applied" for row in rows[:-1])


if __name__ == "__main__":
    main(*sys.argv[1:])
