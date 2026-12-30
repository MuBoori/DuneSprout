"""Verify PostgreSQL enforces typed defaults and named CHECKs independently of the application."""
import json
import os
from pathlib import Path
import subprocess
import sys

socket = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert socket.parent.name.startswith("fwpg-")
exe = str(Path(sys.argv[1]).resolve())
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqwAt", "-v", "ON_ERROR_STOP=1", "-h", str(socket),
        "-d", "framework_test", "-U", "framework_admin"]


def sql(statement):
    return subprocess.check_output([*psql, "-c", statement], text=True, timeout=8).strip()


def run(mode):
    subprocess.run([exe, mode], check=True, timeout=12)


def rejected(statement, constraint):
    reply = subprocess.run([*psql, "-v", "VERBOSITY=verbose", "-c", statement],
                           text=True, capture_output=True, timeout=8)
    assert reply.returncode != 0, constraint
    assert "23514:" in reply.stderr and f'check constraint "{constraint}"' in reply.stderr, reply.stderr


def state():
    return sql("SELECT convalidated FROM pg_constraint WHERE conrelid='inventory'::regclass AND conname='inventory_limits'")


def count():
    return int(sql("SELECT count(*) FROM framework_internal.framework_migrations"))


marker = "O'Brien \\ draft\n雪 🙂"
# PostgreSQL 19 removed support for nonstandard ordinary string literals.
settings = ("off", "on") if int(sql("SHOW server_version_num")) < 190000 else ("on",)
for setting in settings:
    sql("ALTER ROLE framework_migrator SET standard_conforming_strings=" + setting)
    sql("ALTER ROLE framework_migrator SET backslash_quote=off")
    run("initial")
    assert count() == 1
    first = json.loads(sql("INSERT INTO inventory DEFAULT VALUES RETURNING row_to_json(inventory)::text"))
    assert first["quantity"] == 2 and first["capacity"] == 10 and first["reserve"] == 3
    assert first["label"] == marker and first["tag"] is None and first["active"] is True
    assert first["expires_ms"] == 253402300799999
    assert first["lower"] == -(2**63) and first["upper"] == 2**63-1
    sql("INSERT INTO inventory(quantity) VALUES (20)")
    run("immediate")
    assert count() == 1 and state() == ""
    assert sql("SELECT count(*) FROM pg_attribute WHERE attrelid='inventory'::regclass AND attname='slot' AND NOT attisdropped") == "0"
    assert sql("INSERT INTO inventory DEFAULT VALUES RETURNING quantity,reserve") == "2|3"
    run("stage")
    assert count() == 2 and state() == "f"
    assert sql("SELECT count(*) FROM inventory WHERE slot=7 AND reserve=3") == "3"
    assert sql("INSERT INTO inventory DEFAULT VALUES RETURNING quantity,label,reserve IS NULL,slot") == "4|later|t|7"
    rejected("INSERT INTO inventory(reserve) VALUES (-1)", "inventory_reserves")
    rejected("INSERT INTO inventory(quantity) VALUES (-1)", "inventory_limits")
    rejected("UPDATE inventory SET label='ignored' WHERE quantity=20", "inventory_limits")
    rejected("INSERT INTO inventory(tag) VALUES ('unregistered')", "inventory_tags")
    assert sql("UPDATE inventory SET tag=label WHERE id=1 RETURNING tag IS NOT NULL") == "t"
    run("blocked-validation")
    assert state() == "f" and count() == 2
    sql("UPDATE inventory SET quantity=10 WHERE quantity=20")
    run("validate")
    assert state() == "t" and count() == 3
    run("drift")
    run("rollback")
    assert state() == "f" and count() == 2
    run("rollback")
    assert state() == "" and count() == 1
    restored = json.loads(sql("INSERT INTO inventory DEFAULT VALUES RETURNING row_to_json(inventory)::text"))
    assert restored["quantity"] == 2 and restored["reserve"] == 3 and restored["label"] == marker
    assert sql("SELECT count(*) FROM inventory WHERE label='later' AND reserve IS NULL") == "1"
    sql("INSERT INTO inventory(quantity,tag) VALUES(-1,'unregistered')")
    run("rollback")
    assert count() == 0 and sql("SELECT to_regclass('public.inventory') IS NULL") == "t"

print("Verified deterministic typed defaults and named checks, staged enforcement, stored rows, "
      f"drift and rollback with standard_conforming_strings={','.join(settings)}.")
