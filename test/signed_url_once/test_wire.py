"""Single-use signed links over the real listener and owned PostgreSQL."""
import os
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "signed_url"))
import test_account_catalog as catalog  # noqa: E402
import statements  # noqa: E402
from wire_support import listener, request  # noqa: E402

catalog.require_owned_environment()
store_fixture, wire_fixture = (Path(p).resolve() for p in sys.argv[1:3])
grants = Path(sys.argv[3]).read_text()
assert subprocess.run([store_fixture, "migrate", "seeded"], capture_output=True, text=True, timeout=30,
                      check=True).stdout == "migrated\n"
catalog.psql("ADMIN", "CREATE ROLE framework_signed_url LOGIN; "
                      "GRANT CONNECT ON DATABASE framework_test TO framework_signed_url")
catalog.psql("MIGRATION", grants)
# Durations, connections and disconnections are logged for failure diagnostics;
# those lines never match the statement pattern, so counts stay exact.
statements.enable("framework_signed_url", diagnostics=True)
os.environ["FRAMEWORK_TEST_SIGNED_URI"] = "postgresql:///?" + urlencode(dict(
    host=os.environ["FRAMEWORK_TEST_SOCKET"], dbname="framework_test", user="framework_signed_url"))

# A verifier whose purpose has no slot in the store cannot become a route;
# the same store composes a route for its slotted purpose.
composed = subprocess.run([wire_fixture, "unregistered"], capture_output=True, text=True, timeout=60,
                          env=dict(os.environ, FRAMEWORK_ENV="test"))
assert composed.returncode == 0 and not composed.stderr, (composed.returncode, composed.stderr)
assert composed.stdout == "slotted=ok unslotted=unregistered_purpose\n", composed.stdout


def rows():
    return catalog.psql("ADMIN", "SELECT count(*) FROM fw_signed_url_consumed")


def occupied():
    return catalog.psql("ADMIN", "SELECT occupied FROM fw_signed_url_gate WHERE slot = 1")


def unechoed(link, response):
    _, headers, body = response
    query = dict(p.split("=", 1) for p in link.split("?", 1)[1].split("&"))
    for capability in (query["jti"], query["sig"][:32]):
        assert capability.encode() not in body, "capability echoed in body"
        assert all(capability not in value for value in headers.values()), "capability echoed in headers"


GATE = ("SELECT occupied, floor_ms, floor(extract(epoch from clock_timestamp())*1000)::bigint "
        "FROM fw_signed_url_gate WHERE slot = 1")
NOTABLE = ("ERROR", "FATAL", "PANIC", "WARNING", "duration:", "connection", "disconnection")


def step(name, action, check):
    """Run one request step under the statement observer. On any failure, print
    the step's statement texts, the raw server-log window, the client-measured
    elapsed time, host time around the request and the slot's gate row with
    database time, then re-raise."""
    host_before = time.time()
    started = time.monotonic()
    result, error, texts, window = statements.capture(action)
    elapsed = time.monotonic() - started
    host_after = time.time()
    try:
        if error is not None:
            raise error
        check(result, texts)
    except BaseException:
        try:
            gate = catalog.psql("ADMIN", GATE)
        except Exception as exc:  # diagnostics must not mask the failure
            gate = f"unavailable: {exc!r}"
        lines = window.splitlines()
        print(f"--- step {name} failed: status {result[0] if result else None}, "
              f"elapsed {elapsed:.3f} s, host time {host_before:.3f} -> {host_after:.3f}", file=sys.stderr)
        print(f"statements ({len(texts)}, (inserts, commits, rollbacks) = "
              f"{statements.attempts(texts)}):", file=sys.stderr)
        for text in texts:
            print(f"  {text}", file=sys.stderr)
        print("notable server-log lines:", file=sys.stderr)
        for line in lines:
            if any(word in line for word in NOTABLE):
                print(f"  {line}", file=sys.stderr)
        print(f"raw server-log window ({len(lines)} lines, last 200):", file=sys.stderr)
        for line in lines[-200:]:
            print(f"  {line}", file=sys.stderr)
        print(f"gate slot 1 (occupied|floor_ms|db_now_ms) after failure: {gate}", file=sys.stderr)
        raise
    return result, texts


def single(texts, inserts, commits):
    """Exactly [inserts] consumption INSERTs and [commits] COMMITs, no ROLLBACK."""
    assert statements.attempts(texts) == (inserts, commits, 0), (statements.attempts(texts), texts)


log_path = Path(os.environ["FRAMEWORK_TEST_TREE_ROOT"]) / "wire.log"
with listener(wire_fixture, log_path) as (port, links):
    assert set(links) == {"first", "second", "late"}, sorted(links)
    assert rows() == "0" and occupied() == "0"
    counted = {}

    # First valid use: the handler runs once, after a confirmed consumption commit
    # with exactly one consumption INSERT.
    def admitted(response, texts):
        code, headers, body = response
        assert code == 200 and body == b"consumed", code
        single(texts, inserts=1, commits=1)
        assert headers.get("cache-control") == "no-store" and headers.get("referrer-policy") == "no-referrer"
    response, texts = step("first-use", lambda: request(port, links["first"]), admitted)
    counted["admit"] = len(texts)
    unechoed(links["first"], response)
    assert rows() == "1" and occupied() == "1"

    # Replay: refused by the store, no consumption INSERT, the sweep/floor commit only.
    def replayed(response, texts):
        assert response[0] == 403, response[0]
        single(texts, inserts=0, commits=1)
    response, texts = step("replay", lambda: request(port, links["first"]), replayed)
    replay_body = response[2]
    counted["replay"] = len(texts)
    unechoed(links["first"], response)
    assert rows() == "1" and occupied() == "1"

    def no_sql(code, body=None):
        def check(response, texts):
            assert response[0] == code and texts == [], (response[0], texts)
            assert body is None or response[2] == body
        return check

    # A tampered jti on a fresh link: refused before any connection checkout.
    jti = links["second"].split("jti=", 1)[1][:43]
    swapped = links["second"].replace(jti, ("A" if jti[0] != "A" else "B") + jti[1:], 1)
    assert swapped != links["second"]
    response, texts = step("forged-jti", lambda: request(port, swapped), no_sql(403, replay_body))
    counted["forged-jti"] = len(texts)
    unechoed(links["second"], response)
    unechoed(swapped, response)

    # A tampered signature: same.
    sig = links["second"].split("sig=", 1)[1]
    resigned = links["second"].replace(sig, ("B" if sig[0] == "A" else "A") + sig[1:], 1)
    response, texts = step("forged-sig", lambda: request(port, resigned), no_sql(403, replay_body))
    counted["forged-sig"] = len(texts)
    unechoed(resigned, response)

    # HEAD on a single-use route: 405 before preparation, no statements.
    response, texts = step("head", lambda: request(port, links["second"], method="HEAD"), no_sql(405))
    assert response[1].get("allow") == "GET", response[1].get("allow")
    counted["head"] = len(texts)
    unechoed(links["second"], response)
    assert rows() == "1" and occupied() == "1"

    # Expired by database time: the listener's lagging clock accepts the link,
    # the store compares its expiry with database time and refuses it.
    def expired(response, texts):
        assert response[0] == 403 and response[2] == replay_body, response[0]
        assert texts, "no statement: refused before the store"
        assert statements.attempts(texts)[0:3:2] == (0, 0), statements.attempts(texts)
    response, texts = step("db-time-expiry", lambda: request(port, links["late"]), expired)
    counted["expired"] = len(texts)
    unechoed(links["late"], response)
    assert rows() == "1" and occupied() == "1"

    # Storage failure: the consumption insert is denied, the link is not consumed, 503.
    catalog.psql("ADMIN", "REVOKE INSERT ON fw_signed_url_consumed FROM framework_signed_url")
    try:
        def unavailable(response, texts):
            assert response[0] == 503 and response[2] == b"Service unavailable", response[0]
        response, _ = step("storage-failure", lambda: request(port, links["second"]), unavailable)
        unechoed(links["second"], response)
        assert rows() == "1" and occupied() == "1"
    finally:
        catalog.psql("ADMIN", "GRANT INSERT ON fw_signed_url_consumed TO framework_signed_url")
    # Restored storage: the unconsumed link is admitted exactly once.
    def restored(response, texts):
        assert response[0:3:2] == (200, b"consumed"), response[0]
        single(texts, inserts=1, commits=1)
    step("restored", lambda: request(port, links["second"]), restored)
    step("restored-replay", lambda: request(port, links["second"]), replayed)
    assert rows() == "2" and occupied() == "2"

records = log_path.read_bytes()
assert b"sig=" not in records and b"jti=" not in records
for link in links.values():
    assert link.split("sig=", 1)[1][:32].encode() not in records
print("Single-use wire: unregistered purpose, admit, replay, forgery, HEAD, DB-time expiry, statement counts and "
      "storage failure verified",
      " ".join(f"{k}={v}" for k, v in counted.items()))
