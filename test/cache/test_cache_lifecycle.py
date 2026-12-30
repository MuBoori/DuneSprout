"""Prove the cache invalidation visibility window and independent durable outcomes."""
import os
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


def run(action):
    subprocess.run([fixture, action], check=True, timeout=20)


def sql(text):
    return psql("MIGRATION", text)


def current():
    return sql("SELECT value FROM fw_cache_fixture_domain")


def cached():
    return sql("SELECT payload FROM fw_cache_entries WHERE address='lifecycle:i:origin'")


@contextmanager
def process(action):
    with subprocess.Popen([fixture, action], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                          stderr=subprocess.PIPE, text=True) as child:
        try:
            assert select.select([child.stdout], [], [], 10)[0]
            assert child.stdout.readline().strip() == "staged"
            yield child
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def send(process, text):
    process.stdin.write(text + "\n")
    process.stdin.flush()


def finish(process):
    stdout, stderr = process.communicate(timeout=12)
    assert process.returncode == 0, (stdout, stderr)


run("up")
sql("""GRANT SELECT ON fw_cache_gate TO framework_app;
       GRANT UPDATE (entries,bytes,owner_serial,floor_ms) ON fw_cache_gate TO framework_app;
       GRANT SELECT,INSERT,UPDATE,DELETE ON fw_cache_entries TO framework_app;
       GRANT SELECT,UPDATE ON fw_cache_fixture_domain TO framework_app""")
run("lifecycle-seed")
for action in ("lifecycle-rollback", "lifecycle-overflow", "lifecycle-foreign"):
    run(action)
    assert (current(), cached()) == ("0", "0")

# A separate owner temporarily blocks the cache transition after database commit.
args = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
        os.environ["FRAMEWORK_TEST_ADMIN_URI"]]
with process("lifecycle-commit") as writer, subprocess.Popen(
        args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True
        ) as gate:
    try:
        send(gate, "BEGIN; SELECT gate FROM fw_cache_gate FOR UPDATE;")
        assert select.select([gate.stdout], [], [], 5)[0] and gate.stdout.readline().strip() == "1"
        assert (current(), cached()) == ("0", "0")
        send(writer, "commit")
        deadline = time.monotonic() + 3
        while current() != "2" and time.monotonic() < deadline:
            time.sleep(0.03)
        assert (current(), cached()) == ("2", "0")
        assert writer.poll() is None
        send(gate, "COMMIT;")
        finish(gate)
        finish(writer)
    finally:
        if gate.poll() is None:
            gate.kill()
            gate.wait(timeout=5)
assert (current(), cached()) == ("2", "")

run("lifecycle-seed")
with process("lifecycle-failed") as writer:
    sql("REVOKE UPDATE (entries,bytes,owner_serial,floor_ms) ON fw_cache_gate FROM framework_app")
    send(writer, "commit")
    finish(writer)
assert (current(), cached()) == ("5", "0")
print("Confirmed cache invalidations ran after distinct database commits; rollback, plan overflow, foreign fiber, post-commit grant loss and visibility window all passed.")
