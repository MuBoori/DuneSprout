"""Demo database commands and the registry gate on the owned PostgreSQL harness.

agent-dev-03 Task 2: every demo command that opens a database connection is
registered as a thunk behind the group gate, so a later grant check can run
before any connection. The fixture registers the demo's own command lists
behind a hook gate that prints `gate_hook <name>` and refuses (exit 97)
unless FIXTURE_GATE=pass. Connection logging of the disposable cluster shows
whether a command opened a session before or without the hook.

Each case is reported, so a red run names every failing case.
"""
import os
import re
import secrets
import subprocess
import sys
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "signed_url_once"))
import test_account_catalog as catalog  # noqa: E402
import statements  # noqa: E402

catalog.require_owned_environment()
fixture, demo = (str(Path(arg).resolve()) for arg in sys.argv[1:3])
root = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]).resolve()
socket_dir = Path(os.environ["FRAMEWORK_TEST_SOCKET"])

ROLES = ("framework_app", "framework_migrator", "framework_monitor", "framework_audit_reader",
         "framework_producer", "framework_worker", "framework_queue_retry", "framework_maintenance")
catalog.psql("ADMIN", "; ".join(f"CREATE ROLE {role} LOGIN" for role in ROLES[2:]))
# Connection logging cannot be set per role; enable it for the whole
# disposable cluster. New backends pick it up after the reload.
statements.enable("framework_app", diagnostics=True)
statements.enable("framework_migrator")


def uri(user):
    return "postgresql:///?" + urlencode(dict(host=str(socket_dir), dbname="framework_test", user=user))


BASE = {key: value for key, value in os.environ.items() if key != "FRAMEWORK_ENV"}
BASE.update(FRAMEWORK_MONITOR_DATABASE_URL=uri("framework_monitor"),
            FRAMEWORK_AUDIT_READER_DATABASE_URL=uri("framework_audit_reader"),
            FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL=uri("framework_producer"),
            FRAMEWORK_QUEUE_WORKER_DATABASE_URL=uri("framework_worker"),
            FRAMEWORK_QUEUE_RETRY_DATABASE_URL=uri("framework_queue_retry"),
            FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL=uri("framework_maintenance"))
SESSION = re.compile(r"user=(" + "|".join(ROLES) + r")\b|\"(" + "|".join(ROLES) + r")\"")


def run(*args, environment=None, gate="refuse", executable=None):
    settings = dict(BASE, FIXTURE_GATE=gate)
    if environment is not None:
        settings["FRAMEWORK_ENV"] = environment
    return subprocess.run([executable or fixture, *args], env=settings, cwd=str(root), capture_output=True,
                          timeout=60)


def observed(*args, environment=None, gate="refuse", executable=None):
    """Run the fixture (or [executable]) between log markers: its result and
    the sessions any application role opened in that window."""
    result, error, _, window = statements.capture(
        lambda: run(*args, environment=environment, gate=gate, executable=executable))
    if error is not None:
        raise error
    return result, [line for line in statements.without_earlier_sessions(window) if SESSION.search(line)]


def refused_before_any_session(args, environment=None):
    result, sessions = observed(*args, environment=environment)
    name = args[0]
    assert sessions == [], (name, sessions[:3])
    assert result.returncode == 97 and result.stdout == b"", (name, result.returncode, result.stdout[-200:])
    assert result.stderr == f"gate_hook {name}\n".encode(), (name, result.stderr[-300:])


failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as failure:  # every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(failure).__name__}: {str(failure)[:600]}", flush=True)
        return function
    return register


OPERATION = secrets.token_hex(16)
EVENT = secrets.token_hex(12)
PRODUCTION_READS = [
    ["notes:list"], ["notes:find", "1"], ["db:show"], ["db:table", "notes"], ["db:columns", "notes"],
    ["db:indexes", "notes"], ["db:has-index", "notes", "notes_pkey"], ["migrate:status"],
    ["migrate:index-status", "notes_online_body"], ["ops:status"], ["audit:verify"],
]
LOCAL_READS = [
    ["queue:status", "--operation-id", OPERATION, "--mode", "summary"], ["queue:failed"],
    ["queue:retry-status", "--job-id", "1", "--operation-id", OPERATION],
    ["event:status", "--event-id", EVENT, "--mode", "summary"],
]


@case("control: a read the gate admits opens its session after the hook")
def _():
    result, sessions = observed("db:show", "--json", environment="test", gate="pass")
    assert result.stderr.startswith(b"gate_hook db:show\n"), result.stderr[-300:]
    assert any("user=framework_app" in line for line in sessions), sessions[:3]


@case("a production database read reaches the gate before any session")
def _():
    for args in PRODUCTION_READS:
        refused_before_any_session(args)


@case("a development local-only read reaches the gate before any session")
def _():
    for args in LOCAL_READS:
        refused_before_any_session(args, environment="development")


@case("--pretend previews and writes reach the gate before any session")
def _():
    for args in (["migrate", "--pretend"], ["migrate:rollback", "--pretend"],
                 ["migrate:index", "notes_online_body", "--pretend"], ["notes:create", "--force", "body"]):
        refused_before_any_session(args)


LOCAL_WRITES = [
    ["queue:submit", "--operation-id", OPERATION, "--mode", "summary"], ["queue:prune"], ["queue:work"],
    ["queue:retry", "--job-id", "1", "--operation-id", OPERATION],
    ["queue:forget-retry", "--job-id", "1", "--operation-id", OPERATION],
    ["event:publish", "--event-id", EVENT, "--mode", "summary"],
]


def envelope(name, code, message):
    return ('{"schema_version":1,"operation":"%s","ok":false,"error":{"code":"%s","message":"%s"}}\n'
            % (name, code, message)).encode()


@case("the demo's local-only commands refuse production and an invalid environment before any session")
def _():
    for args in LOCAL_READS + LOCAL_WRITES:
        name = args[0]
        refusal = ("Event operations require development or test" if name.startswith("event:")
                   else "Queue operations require development or test")
        for environment, code, message, status in (
                (None, "production_guard", refusal, 3), ("production", "production_guard", refusal, 3),
                ("staging", "invalid_environment", "Invalid framework environment", 2),
                ("", "invalid_environment", "Invalid framework environment", 2)):
            result, sessions = observed(*args, "--json", environment=environment, executable=demo)
            assert sessions == [], (name, environment, sessions[:3])
            assert (result.returncode, result.stdout, result.stderr) == (status, envelope(name, code, message), b""), (
                name, environment, result.returncode, result.stdout[-300:], result.stderr[-300:])
            text = run(*args, environment=environment, executable=demo)
            assert (text.returncode, text.stdout, text.stderr) == (status, b"", f"{name}: {message}\n".encode()), (
                name, environment, text.returncode, text.stderr[-300:])


if failures:
    print(f"{len(failures)} grant CLI case(s) failed: {', '.join(failures)}", file=sys.stderr)
    sys.exit(1)
print("grant CLI cases passed")
