"""Exercise a generated starter's reviewed snapshot on the test harness's fresh database."""
import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema
from snapshot_catalog import read_catalog
from test_account_catalog import psql, require_owned_environment
from test_generator import run


def qualify(exe, name, env, *, drift=False):
    require_owned_environment()

    def command(*args, settings=env, code=0):
        return json.loads(run([exe, *args, "--json"], exe.parent, settings, code))

    field = {"initial_notes":"notes", "initial_accounts":"fw_accounts"}[name]
    def present():
        return psql("MIGRATION", f"SELECT to_regclass('public.{field}') IS NOT NULL") == "t"

    offline = dict(env, FRAMEWORK_ENV="unusable", FRAMEWORK_MIGRATION_DATABASE_URL="unusable")
    catalog = command("migrate:snapshots", settings=offline)
    assert DiscoverySchema(command("schema","migrate-snapshots-v1",settings=offline)["data"]["document"]).accepts(catalog)
    snapshot, = catalog["data"]
    assert snapshot["name"] == name and snapshot["migrations"] == 1
    assert snapshot["matches_manifest"] == (not drift)
    compiled = command("inspect",settings=offline)["data"]
    first = compiled["migrations"][0]
    assert snapshot["through"] == first["version"]
    commands = {c["name"]:c for c in compiled["commands"]}
    assert commands["migrate:snapshots"]["effect"] == "offline_read"
    assert commands["migrate:bootstrap"]["effect"] == "database_write"
    assert commands["migrate:bootstrap"]["variants"] == [{"flag":"--pretend","effect":"database_read"}]
    contract = DiscoverySchema(command("schema","migrate-bootstrap-v1",settings=offline)["data"]["document"])
    assert command("migrate:bootstrap",name,code=3,settings=dict(env, FRAMEWORK_ENV="production"))["error"]["code"] == "production_guard"
    assert command("migrate:bootstrap",name,"--expect-checksum","0"*64,code=4,
                   settings=dict(env, FRAMEWORK_MIGRATION_DATABASE_URL="unusable"))["error"]["code"] == "snapshot_identity_changed"
    pin = ["migrate:bootstrap", name, "--expect-checksum", snapshot["checksum"]]
    if drift:
        for flags in (["--pretend"], []):
            assert command(*pin,*flags,code=4)["error"]["code"] == "snapshot_mismatch"
        assert not present()
        print("Changed starter migration refused before snapshot initialization.")
        return
    # Clone the still-empty fixture so replay and bootstrap start with the
    # same owners and schema ACLs. The harness destroys both databases.
    def sql(database, query):
        return subprocess.check_output(
            [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
             "-h", os.environ["FRAMEWORK_TEST_SOCKET"], "-U", "framework_admin",
             "-d", database, "-c", query], text=True, timeout=15).strip()

    sql("postgres", "CREATE DATABASE starter_replay OWNER framework_migrator TEMPLATE framework_test")
    uri = "postgresql:///?" + urlencode(dict(host=os.environ["FRAMEWORK_TEST_SOCKET"],
                                            dbname="starter_replay", user="framework_migrator"))
    command("migrate", "--expect-version", first["version"], "--expect-checksum", first["checksum"],
            settings=dict(env, FRAMEWORK_MIGRATION_DATABASE_URL=uri))
    preview = command(*pin,"--pretend")
    assert contract.accepts(preview) and len(preview["data"]["sql"]) == snapshot["actions"]
    assert not present()
    applied = command(*pin)
    assert contract.accepts(applied) and applied["data"] == {k:v for k,v in preview["data"].items() if k != "sql"}
    assert present()
    replay = read_catalog(sql, "starter_replay")
    bootstrapped = read_catalog(sql, "framework_test")
    assert replay == bootstrapped, sorted(k for k in replay.keys() | bootstrapped.keys()
                                         if replay.get(k) != bootstrapped.get(k))
    status = command("migrate:status")["data"]
    assert (status[0]["state"], status[0]["batch"], status[0]["checksum"]) == ("applied",1,first["checksum"])
    assert all(row["state"] == "pending" for row in status[1:])
    assert command(*pin,code=4)["error"]["code"] == "snapshot_target_not_empty"
    print(f"{name} bootstrapped its reviewed prefix and preserved the pending suffix.")


if __name__ == "__main__":
    qualify(Path(sys.argv[1]).resolve(), sys.argv[2], os.environ, drift=sys.argv[3:] == ["--drift"])
