"""Qualify the optional PostgreSQL cache without application or remote credentials."""
from contextlib import contextmanager
from pathlib import Path
import select
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from test_account_catalog import psql, require_owned_environment

require_owned_environment()
fixture = str(Path(sys.argv[1]).resolve())


def fixture_run(action):
    subprocess.run([fixture, action], check=True, timeout=45)


def grant():
    psql("MIGRATION", """GRANT SELECT ON fw_cache_gate TO framework_app;
       GRANT UPDATE (entries,bytes,owner_serial,floor_ms) ON fw_cache_gate TO framework_app;
       GRANT SELECT,INSERT,UPDATE,DELETE ON fw_cache_entries TO framework_app""")


fixture_run("absent")
fixture_run("up")
grant()
assert psql("APP", """SELECT has_column_privilege(current_user,'fw_cache_gate','incarnation','UPDATE')""") == "f"
fixture_run("contract")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "1"
assert psql("MIGRATION", """SELECT g.entries = count(e.address)
 AND g.bytes = COALESCE(sum(octet_length(e.address) + octet_length(e.payload)),0)
 FROM fw_cache_gate g LEFT JOIN fw_cache_entries e ON true
 GROUP BY g.entries,g.bytes""") == "t"
psql("MIGRATION", "REVOKE UPDATE (entries,bytes,owner_serial,floor_ms) ON fw_cache_gate FROM framework_app")
fixture_run("denied")
grant()

with subprocess.Popen([fixture,"reset-live"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as active:
    try:
        assert select.select([active.stdout],[],[],10)[0]
        assert active.stdout.readline().strip() == "ready"
        old = psql("MIGRATION", "SELECT incarnation FROM fw_cache_gate")
        fixture_run("down")
        assert psql("MIGRATION", "SELECT to_regclass('public.fw_cache_entries') IS NULL") == "t"
        fixture_run("up")
        grant()
        assert psql("MIGRATION", "SELECT incarnation FROM fw_cache_gate") != old
        output, errors = active.communicate("reset\n", timeout=10)
        assert active.returncode == 0, (output,errors)
    finally:
        if active.poll() is None:
            active.kill()
print("Verified cache migration, typed encoding, scope isolation, two independent bindings, atomic add/counters, lease expiry and stale release, accounting, authorization loss and installation reset.")


@contextmanager
def process(action, ready):
    with subprocess.Popen([fixture,action], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as child:
        try:
            assert select.select([child.stdout],[],[],10)[0], action
            assert child.stdout.readline().strip() == ready, action
            yield child
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def await_condition(query):
    deadline = time.monotonic() + 6
    while time.monotonic() < deadline:
        if psql("MIGRATION", query) == "t":
            return
        time.sleep(0.025)
    raise AssertionError(f"did not observe fixture condition: {query}")


def finish(child, expected, signal=None):
    out, err = child.communicate(signal, timeout=12)
    assert (child.returncode,out.strip(),err) == (0,expected,""), (out,err)


with process("fill-held", "computing") as leader:
    assert psql("ADMIN", """SELECT count(*) FROM pg_stat_activity
        WHERE usename='framework_app' AND xact_start IS NOT NULL""") == "0"
    with process("fill-timeout", "waiting") as bounded:
        finish(bounded, "wait-timeout")
    floor, serial = psql("MIGRATION", "SELECT floor_ms,owner_serial FROM fw_cache_gate").split("|")
    with process("fill-wait", "waiting") as first, process("fill-wait", "waiting") as second:
        await_condition(f"SELECT floor_ms > {int(floor)} AND owner_serial = {int(serial)} FROM fw_cache_gate")
        assert first.poll() is None and second.poll() is None
        finish(leader, "original", "publish\n")
        finish(first, "original")
        finish(second, "original")

fixture_run("fill-invalidate")
with process("fill-expiring", "computing") as expired:
    await_condition("""SELECT expires_ms <= FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)
         FROM fw_cache_entries WHERE address='flight:T:value'""")
    assert subprocess.check_output([fixture,"fill-successor"], text=True, timeout=10).strip() == "successor"
    finish(expired, "successor", "publish\n")
assert psql("MIGRATION", "SELECT payload FROM fw_cache_entries WHERE address='flight:t:value'") == "successor"

fixture_run("fill-invalidate")
with process("fill-held", "computing") as invalidated:
    fixture_run("fill-invalidate")
    finish(invalidated, "lease-lost", "publish\n")
assert psql("MIGRATION", """SELECT count(*) FROM fw_cache_entries
    WHERE address IN ('flight:t:value','flight:T:value')""") == "0"
print("Independent PostgreSQL processes waited without computing, and expired or invalidated owners could not publish.")

def lease_storage():
    return psql("MIGRATION", """
        SELECT payload,expires_ms,entries,bytes,owner_serial
        FROM fw_cache_entries CROSS JOIN fw_cache_gate WHERE address='lease-renew:l:fill'
    """).split("|")


def command(child, action, expected):
    child.stdin.write(action + "\n")
    child.stdin.flush()
    assert select.select([child.stdout], [], [], 10)[0], expected
    assert child.stdout.readline().strip() == expected


with process("lease-renew-live", "claimed") as owner:
    original = lease_storage()
    with process("lease-renew-contender", "ready") as contender:
        contender.stdin.write("probe\n")
        contender.stdin.flush()
        command(owner, "renew", "renewed")
        finish(contender, "")
    changed = lease_storage()
    assert changed[0] == original[0] and changed[2:] == original[2:]
    assert int(changed[1]) - int(original[1]) >= 30_000, (original, changed)
    finish(owner, "", "release\n")

with process("lease-renew-expired", "claimed") as expired:
    original = lease_storage()
    await_condition("""SELECT expires_ms <= FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)
        FROM fw_cache_entries WHERE address='lease-renew:l:fill'""")
    command(expired, "expired", "expired")
    assert lease_storage() == original
    with process("lease-renew-successor", "claimed") as successor:
        replacement = lease_storage()
        assert int(replacement[0]) > int(original[0])
        finish(expired, "", "replaced\n")
        assert lease_storage() == replacement
        finish(successor, "", "release\n")

with process("lease-renew-revoked", "claimed") as owner:
    original = lease_storage()
    psql("MIGRATION", "REVOKE UPDATE ON fw_cache_entries FROM framework_app")
    command(owner, "renew", "denied")
    assert lease_storage() == original
    grant()
    finish(owner, "", "restore\n")
with process("lease-renew-overflow", "claimed") as owner:
    psql("MIGRATION", """
        UPDATE fw_cache_gate SET floor_ms=253402300799899;
        UPDATE fw_cache_entries SET expires_ms=253402300799949 WHERE address='lease-renew:l:fill';
    """)
    original = lease_storage()
    command(owner, "renew", "overflow")
    assert lease_storage() == original
    finish(owner, "", "release\n")
psql("MIGRATION", "UPDATE fw_cache_gate SET floor_ms=FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)")
fixture_run("lease-renew-race")
assert lease_storage() == [""]
print("Verified lease renewal, owner races, expiration, successor fencing, clock bounds and grant loss.")

with process("tags-before", "legacy-ready") as legacy:
    fixture_run("up-tags")
    finish(legacy, "", "upgraded\n")
fixture_run("tags-seed")
fixture_run("tags-invalidate-value")
with process("tags-fill", "computing") as retired:
    fixture_run("tags-invalidate-fill")
    finish(retired, "", "publish\n")
fixture_run("tags-successor")
fixture_run("tags-invalidate-value")
with process("tags-fill-aba", "computing") as retired:
    fixture_run("tags-invalidate-fill")
    fixture_run("tags-successor")
    finish(retired, "", "publish\n")
fixture_run("tags-invalidate-value")
with process("tags-untagged-fill", "computing") as retired:
    fixture_run("tags-explicit")
    fixture_run("tags-invalidate-value")
    finish(retired, "", "publish\n")
assert psql("MIGRATION", """SELECT g.entries = count(e.address)
 AND g.bytes = COALESCE(sum(octet_length(e.address) + octet_length(e.tagged_payload)
       + octet_length(e.tags)),0)
 FROM fw_cache_gate g LEFT JOIN fw_cache_entries e ON true
 GROUP BY g.entries,g.bytes""") == "t"
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "2"
psql("MIGRATION", "UPDATE fw_cache_gate SET max_entries=256, max_bytes=65536")
fixture_run("tags-bulk-seed")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "256"
fixture_run("tags-bulk-clear")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "2"
fixture_run("tags-isolation-clear")
psql("MIGRATION", "UPDATE fw_cache_gate SET max_entries=1, max_bytes=32")
with process("tags-one-fill", "computing") as retired:
    fixture_run("tags-one-replace")
    finish(retired, "", "publish\n")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "0"
with process("tags-one-fill-expired", "computing") as retired:
    await_condition("""SELECT expires_ms <= FLOOR(EXTRACT(EPOCH FROM clock_timestamp()) * 1000)
        FROM fw_cache_entries WHERE address='one:T:value'""")
    fixture_run("tags-one-replace-expired")
    finish(retired, "", "publish\n")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "0"
with process("tags-counter-fill", "computing") as retired:
    fixture_run("tags-counter-increment")
    finish(retired, "", "publish\n")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "0"
fixture_run("lease-renew-tagged")
assert psql("MIGRATION", "SELECT entries FROM fw_cache_gate") == "0"
print("Verified PostgreSQL tag migration, storage budget, cross-process scope isolation, lease fencing and refill.")
