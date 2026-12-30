"""Call engine (outbound-01 Tasks 7 and 8): positive GET and POST, phase
deadlines, cancellation, caps, refusals, redirects and retries, end to end
through the OCaml client, the reviewed helper and the owned loopback PQ TLS
fixture (or, where a case says so, a stand-in helper).

Arguments after the fixed four select cases by a part of their name.

Every helper the probe spawns must be reaped while the probe still runs: the
probe checks kill(pid, 0) == ESRCH when the engine reports the helper
finished, and again for every pid at the end. Every operator file lives under
a private directory resolved to its real path (startup refuses anything
else), so the built helper is copied there first.
"""
from datetime import datetime, timedelta, timezone
import os
import socket
import sys
import threading
import time

from build_c import resolve_prefix
import fixture
from fixture import (OK, PROFILE, SENT, STATUS, call, endpoint, errors, nothing, redirect, results, roomy, says,
                     serve_each, spawned)

probe, helper_build, server_bin, prefix = sys.argv[1:5]
case = fixture.Cases(sys.argv[5:])
runner = fixture.ProbeRunner(probe, helper_build, server_bin, resolve_prefix(prefix))
run, with_servers, place, trust, fake_helper = (runner.run, runner.with_servers, runner.place, runner.trust,
                                                runner.fake_helper)
pki, serve_dir, counter, ROOT = runner.pki, runner.serve_dir, runner.counter, runner.root


def utc(seconds):
    return (datetime.now(timezone.utc) + timedelta(seconds=seconds)).strftime("%Y%m%d%H%M%SZ")


OTHER_HOST = "other.fixture.test"
other_dir = pki.leaf("other-leaf", "root", dns=OTHER_HOST)
revoked_dir = pki.leaf("revoked", "root")
expired = pki.dated_root("expired", "20200101000000Z", "20210101000000Z")

REVOKING_CRL = place(pki.crl("root", revoked=("revoked",)))
STALE_CRL = place(pki.crl("root", stale=True))
EXPIRED_ROOT = place(expired)


def check_time(result, low, high):
    """The call ended within [low, high) ms, and its helper slot was free at once."""
    assert low <= result["elapsed_ms"] < high, (low, high, result)
    assert result["running"] == 0, ("a helper slot was still held when the call returned", result)
    print("   ", result.get("error", "ok"), "after", result["elapsed_ms"], "ms", flush=True)


def gone(lines):
    for pid in spawned(lines):
        try:
            os.kill(pid, 0)
            return False
        except ProcessLookupError:
            pass
    return True


@case("positive GET and POST")
def _():
    lines, seen = with_servers(
        [(serve_dir, "strict", 2)], serve_each(OK, OK),
        lambda ports: ([endpoint(port=ports[0])],
                       [call(show_wire=True),
                        call(method="POST", path="items", body="{}", headers=[["plain", "x-t", "1"]], show_wire=True)]))
    got = results(lines)
    assert [r["status"] for r in got] == [200, 200] and [r["body"] for r in got] == ["ok", "ok"], got
    assert all(r["profile"].startswith(PROFILE) for r in got), got
    assert [(r["attempts"], r["redirects"]) for r in got] == [(1, 0), (1, 0)], got
    assert [handshake for handshake, _ in seen] == ["HANDSHAKE psk=0 resumed=0"] * 2, seen
    # The fixture saw exactly the bytes Request.wire produced.
    assert [request.decode() for _, request in seen] == [r["wire"] for r in got], (seen, got)
    assert seen[0][1].startswith(b"GET /v1/health HTTP/1.1\r\nHost: api.fixture.test:"), seen
    assert b"\r\nContent-Length: 2\r\n" in seen[1][1] and seen[1][1].endswith(b"\r\n\r\n{}"), seen
    assert len(spawned(lines)) == 2 and gone(lines), lines


def first_server(response, **options):
    """Serve `response` from the first fixture and a plain OK from the second."""
    return lambda children: (fixture.serve(children[0], response, **options), fixture.serve(children[1], OK))


# The next calls hold one endpoint slot and the only helper slot, so the
# following call on another endpoint succeeds only if both were released.

@case("idle timeout: a peer that pauses past the total deadline (E9)")
def _():
    # The peer never resumes within total_ms, so nothing but the idle deadline
    # can end this call early.
    lines, _ = with_servers(
        [(serve_dir, "strict", 1), (serve_dir, "strict", 1)], first_server(OK, pieces=2, delay_ms=12000),
        lambda ports: ([endpoint(port=ports[0], total_ms=8000, max_concurrent=1), endpoint("other", port=ports[1])],
                       [call(), call(endpoint="other")]), max_helpers=1)
    assert errors(lines) == ["timeout:idle", "ok"], lines
    check_time(results(lines)[0], 500, 4000)


@case("a helper stopped mid-body: the idle deadline ends the call (E9)")
def _():
    lines, _ = with_servers(
        [(serve_dir, "strict", 1), (serve_dir, "strict", 1)], first_server(OK, pieces=2, delay_ms=12000),
        lambda ports: ([endpoint(port=ports[0], idle_ms=1000, total_ms=8000, max_concurrent=1),
                        endpoint("other", port=ports[1])],
                       [call(stop_after_profile_ms=200), call(endpoint="other")]), max_helpers=1)
    assert errors(lines) == ["timeout:idle", "ok"], lines
    assert {"stopped": spawned(lines)[0]} in lines, lines
    check_time(results(lines)[0], 1000, 4500)


@case("a helper stopped mid-handshake: the status-line deadline ends the call (E9)")
def _():
    # The status-line deadline is connect + handshake + 1 s = 3.5 s; the
    # stopped helper's own handshake deadline (2 s) cannot fire.
    lines, _ = with_servers(
        [(serve_dir, "stall", 1), (serve_dir, "strict", 1)], lambda children: fixture.serve(children[1], OK),
        lambda ports: ([endpoint(port=ports[0], connect_ms=500, handshake_ms=2000, total_ms=10000, max_concurrent=1),
                        endpoint("other", port=ports[1])],
                       [call(stop_after_spawn_ms=300), call(endpoint="other")]), max_helpers=1)
    assert errors(lines) == ["timeout:handshake", "ok"], lines
    assert {"stopped": spawned(lines)[0]} in lines, lines
    check_time(results(lines)[0], 3500, 7000)


@case("a stopped helper: the total deadline alone ends the call (E9)")
def _():
    # Mid-handshake the status-line deadline is 6 s, and mid-body the idle
    # deadline is 6 s: only the engine's own total deadline (2 s) is earlier,
    # and the stopped helper cannot enforce its copy of it.
    lines, _ = with_servers(
        [(serve_dir, "stall", 1)], nothing,
        lambda ports: ([endpoint(port=ports[0], connect_ms=2000, handshake_ms=2000, total_ms=2000)],
                       [call(stop_after_spawn_ms=300)]))
    assert errors(lines) == ["timeout:total"], lines
    assert {"stopped": spawned(lines)[0]} in lines, lines
    check_time(results(lines)[0], 2000, 4500)
    lines, _ = with_servers(
        [(serve_dir, "strict", 1)], serve_each(OK, pieces=2, delay_ms=12000),
        lambda ports: ([endpoint(port=ports[0], idle_ms=6000, total_ms=2000)], [call(stop_after_profile_ms=200)]))
    assert errors(lines) == ["timeout:total"], lines
    assert {"stopped": spawned(lines)[0]} in lines, lines
    check_time(results(lines)[0], 2000, 4500)


HANG = "exec /bin/sleep 60"
CLOSE_OUT = "exec >&-"
HEAD = "HTTP/1.1 200 OK\\r\\nContent-Length: 2\\r\\n\\r\\n"


@case("every early exit kills a helper that stays alive, at once (E9)")
def _():
    ok = f"echo '{STATUS}'"
    at_once, idle, status, grace = (0, 2500), (1000, 4000), (3000, 5500), (1000, 4000)
    table = [
        # (script, expected, elapsed window)
        (f"{ok}; /bin/cat > /dev/null; printf '{HEAD}ok'", "ok", at_once),               # the control
        (f"echo HELLO; {HANG}", "helper_broken", at_once),                               # unparseable status line
        (f"{CLOSE_OUT}; {HANG}", "helper_broken", at_once),                              # missing status line
        (f"echo 'REFUSED wrong_name'; {HANG}", "tls_refused:wrong_name", at_once),       # refused
        (f"echo 'FAILED connect'; {HANG}", "connect_failed", at_once),                   # no connection
        (HANG, "timeout:handshake", status),                                             # silent
        (f"exec <&-; {ok}; {HANG}", "helper_broken", at_once),                           # request write fails (Eio.Io)
        (f"{ok}; printf '{HEAD}o'; {HANG}", "timeout:idle", idle),                       # partial body
        (f"{ok}; printf '{HEAD}ok'; {HANG}", "timeout:idle", idle),                      # complete, never ends
        (f"{ok}; printf 'nonsense\\r\\n\\r\\n'; {HANG}", "malformed_response", at_once),
        (f"{ok}; printf '{HEAD}okEXTRA'; {HANG}", "malformed_response", at_once),        # trailing bytes
        (f"{ok}; printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 99999999\\r\\n\\r\\n'; {HANG}",
         "response_too_large", at_once),
        # The output ended but the helper does not exit: only the exit wait's
        # own bound (1 s) ends these, and never as a response.
        (f"{ok}; printf '{HEAD}ok'; {CLOSE_OUT}; {HANG}", "helper_broken", grace),
        (f"{ok}; printf '{HEAD}o'; {CLOSE_OUT}; {HANG}", "helper_broken", grace)]
    fake = fake_helper("stays-alive", [script for script, _, _ in table])
    names = [f"e{port}" for port in range(1, len(table) + 1)]
    lines = run([endpoint(name, port=port, connect_ms=1000, handshake_ms=1000, idle_ms=1000, total_ms=7000,
                          max_concurrent=1) for port, name in enumerate(names, 1)],
                [call(endpoint=name) for name in names], max_helpers=1, helper=fake, timeout=170)
    assert errors(lines) == [expected for _, expected, _ in table], \
        [(r.get("error", "ok"), r["elapsed_ms"]) for r in results(lines)]
    for (script, _, (low, high)), result in zip(table, results(lines)):
        check_time(result, low, high)
    assert len(spawned(lines)) == len(table) and gone(lines), lines


@case("a broken helper is helper_broken; a request that may have been sent is outcome_unknown (E10)")
def _():
    # Every script runs twice: for a GET, whose code names the cause, and for
    # a POST without an idempotency key.
    sent = f"echo '{STATUS}'; /bin/cat > /dev/null"
    broken, unsent = ("helper_broken", "outcome_unknown"), ("helper_broken", "helper_broken")
    table = [
        ("exit 0", unsent),                                               # no status line
        ("exit 7", unsent),
        ("kill -KILL $$", unsent),
        (f"printf '%070000d\\n' 0; {HANG}", unsent),                      # a status line that does not fit
        (f"echo 'REFUSED unheard_of'; {HANG}", unsent),
        (f"echo '{STATUS.replace('MLKEM768', 'X25519')}'; {HANG}", unsent),
        (f"{sent}; printf '{HEAD}o'; kill -KILL $$", broken),             # a signal, after part of a response
        (f"{sent}; printf '{HEAD}ok'; kill -KILL $$", broken),            # and after a whole one
        (f"{sent}; printf '{HEAD}o'; exit 7", broken),                    # an unlisted exit status
        (f"{sent}; printf '{HEAD}ok'; exit 7", broken),
        (f"{sent}; {CLOSE_OUT}; {HANG}", broken),                         # its output ended but it did not exit
        (f"exec <&-; echo '{STATUS}'; {HANG}", broken),                   # the request cannot be written
        # Controls: what the helper itself reported keeps its own code.
        ("echo 'REFUSED helper_failed'; exit 1", ("tls_refused:helper_failed",) * 2),
        ("echo 'FAILED connect'; exit 1", ("connect_failed",) * 2),
        ("echo 'TIMEOUT connect'; exit 1", ("timeout:connect",) * 2),
        (f"{sent}; printf '{HEAD}o'; exit 1", ("malformed_response", "outcome_unknown")),
        (f"{sent}; printf '{HEAD}o'; exit 2", ("malformed_response", "outcome_unknown")),
        (f"{sent}; printf '{HEAD}o'; exit 3", ("timeout:total", "outcome_unknown"))]
    fake = fake_helper("breaks", [script for script, _ in table])
    names = [f"e{port}" for port in range(1, len(table) + 1)]
    lines = run([endpoint(name, port=port, idle_ms=2000, total_ms=7000, max_concurrent=1)
                 for port, name in enumerate(names, 1)],
                [call(endpoint=name, method=method, body=body) for name in names
                 for method, body in (("GET", ""), ("POST", "{}"))], max_helpers=1, helper=fake, timeout=170)
    got = errors(lines)
    pairs = list(zip(got[::2], got[1::2]))
    assert pairs == [expected for _, expected in table], \
        [(script, expected, pair) for (script, expected), pair in zip(table, pairs) if pair != expected]
    for result in results(lines):
        assert result["elapsed_ms"] < 2500 and result["running"] == 0, result
    assert len(spawned(lines)) == 2 * len(table) and gone(lines), lines
    # A silent helper that closed its input before the material frames were
    # written (the engine is held for 500 ms after the spawn) is broken at the
    # status-line deadline (2 s); one that took them is only late.
    fake = fake_helper("closes-input", [f"exec <&-; {HANG}", HANG])
    lines = run([endpoint(name, port=port, connect_ms=500, handshake_ms=500)
                 for port, name in enumerate(["closed", "open"], 1)],
                [call(endpoint=name, method="POST", body="{}", block_after_spawn_ms=500)
                 for name in ("closed", "open")], helper=fake)
    assert errors(lines) == ["helper_broken", "timeout:handshake"], lines
    for result in results(lines):
        check_time(result, 2000, 5000)
    assert len(spawned(lines)) == 2 and gone(lines), lines


@case("a request write that blocks part-way may have been sent (E10)")
def _():
    # The stand-in never reads, and the request is larger than any pipe: the
    # write is still blocked when the total deadline ends the call.
    fake = fake_helper("never-reads", [f"echo '{STATUS}'; {HANG}"])
    lines = run([endpoint(port=1, max_request_body=1000000, idle_ms=9000, total_ms=3000, max_concurrent=1)],
                [call(method="POST", body="x" * 900000),
                 call(method="POST", body="x" * 900000, idempotency_key="k-1")], max_helpers=1, helper=fake)
    assert errors(lines) == ["outcome_unknown", "timeout:total"], errors(lines)
    for result in results(lines):
        check_time(result, 3000, 6000)
    assert len([line for line in lines if "spawned" in line]) == 2 and gone(lines), "two helpers, both reaped"


@case("a refused connection is connect_failed (E10)")
def _():
    # A port that was just free and is closed again. (macOS drops, rather than
    # refuses, a connection to a port that is bound but does not listen.)
    with socket.socket() as closed:
        closed.bind(("127.0.0.1", 0))
        port = closed.getsockname()[1]
    lines = run([endpoint(port=port)], [call(), call(method="POST", body="{}")])
    assert errors(lines) == ["connect_failed", "connect_failed"], lines
    for result in results(lines):
        check_time(result, 0, 900)
    assert len(spawned(lines)) == 2 and gone(lines), lines


@case("a call in flight when the client's switch finishes (E9, E10)")
def _():
    # Sent: cancelled only if it may be retried, otherwise outcome_unknown.
    for request, expected in [(call(), "cancelled"),
                              (call(method="POST", body="{}", idempotency_key="k-1"), "cancelled"),
                              (call(method="POST", body="{}"), "outcome_unknown")]:
        lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(OK, pieces=2, delay_ms=12000),
                                lambda ports: ([endpoint(port=ports[0], idle_ms=6000, total_ms=8000)], [request]),
                                outlive="profile")
        assert errors(lines) == [expected] and {"client_finished": True} in lines, (expected, lines)
        check_time(results(lines)[0], 0, 4000)
        assert len(spawned(lines)) == 1 and gone(lines), lines
    # Not sent: the helper is still in its handshake.
    lines, _ = with_servers([(serve_dir, "stall", 1)], nothing,
                            lambda ports: ([endpoint(port=ports[0], handshake_ms=6000, total_ms=8000)],
                                           [call(method="POST", body="{}")]), outlive="spawn")
    assert errors(lines) == ["cancelled"] and {"client_finished": True} in lines, lines
    check_time(results(lines)[0], 0, 4000)
    assert len(spawned(lines)) == 1 and gone(lines), lines


@case("total timeout with a slow drip")
def _():
    body = b"HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\n" + b"x" * 40
    started = time.monotonic()
    lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(body, pieces=40, delay_ms=200),
                            lambda ports: ([endpoint(port=ports[0], idle_ms=500, total_ms=2000)], [call()]))
    assert errors(lines) == ["timeout:total"], lines
    assert time.monotonic() - started < 8, "the total deadline did not end the call"


@case("handshake stall")
def _():
    lines, _ = with_servers([(serve_dir, "stall", 1)], nothing,
                            lambda ports: ([endpoint(port=ports[0], handshake_ms=500)], [call()]))
    assert errors(lines) == ["timeout:handshake"], lines
    assert len(spawned(lines)) == 1, lines


@case("connect timeout")
def _():
    helper = fixture.pending_helper(runner.helper, server_bin, runner)
    with fixture.pending_listener() as (_, port):
        lines = run([endpoint(port=port, connect_ms=500)], [call()], helper=helper)
    assert errors(lines) == ["timeout:connect"], lines
    check_time(results(lines)[0], 490, 2500)


@case("cancellation mid-handshake and mid-body leaves no helper")
def _():
    lines, _ = with_servers([(serve_dir, "stall", 1)], nothing,
                            lambda ports: ([endpoint(port=ports[0], handshake_ms=3000)], [call(cancel_after_ms=300)]))
    assert {"call": 0, "cancelled": True} in lines and not results(lines), lines
    assert len(spawned(lines)) == 1 and gone(lines), lines
    lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(OK, pieces=2, delay_ms=3000, mode="hold"),
                            lambda ports: ([endpoint(port=ports[0], idle_ms=4000, total_ms=8000)],
                                           [call(cancel_after_ms=800)]))
    assert {"call": 0, "cancelled": True} in lines and not results(lines), lines
    assert len(spawned(lines)) == 1 and gone(lines), lines


@case("per-endpoint and helper caps")
def _():
    lines, _ = with_servers(
        [(serve_dir, "strict", 2)], serve_each(OK, OK, pieces=2, delay_ms=1000),
        lambda ports: ([endpoint(port=ports[0], max_concurrent=2, idle_ms=2000, handshake_ms=5000, total_ms=9000)],
                       [call(), call(), call(), call()]), parallel=True)
    assert sorted(errors(lines)) == ["ok", "ok", "overloaded", "overloaded"], lines
    assert len(spawned(lines)) == 2, ("exactly two calls reach a helper", lines)
    lines, _ = with_servers(
        [(serve_dir, "strict", 1)], serve_each(OK, pieces=2, delay_ms=1000),
        lambda ports: ([endpoint(port=ports[0], idle_ms=2000), endpoint("other", port=ports[0], idle_ms=2000)],
                       [call(), call(endpoint="other")]), max_helpers=1, parallel=True)
    assert sorted(errors(lines)) == ["ok", "overloaded"], lines
    assert len(spawned(lines)) == 1, lines


@case("unregistered endpoint value and closed client")
def _():
    lines = run([endpoint(port=1)], [call(unregistered=True), call(close_first=True), call()])
    assert errors(lines) == ["endpoint_unknown", "cancelled", "cancelled"], lines
    assert not spawned(lines), lines


@case("address refused before any helper")
def _():
    # The stand-in connects to nothing, so a wrong admission dials nothing.
    lines = run([endpoint(port=1)], [call()], resolver={fixture.HOST: ["10.0.0.1"]},
                helper=fake_helper("dials-nothing", ["echo 'FAILED connect'; exit 1"]))
    assert errors(lines) == ["address_refused:outside_declared_range"] and not spawned(lines), lines
    lines = run([endpoint(port=1)], [call()], resolver={"other.fixture.test": ["127.0.0.1"]})
    assert errors(lines) == ["resolve_failed"], lines
    assert not spawned(lines), lines


@case("oversized head and body")
def _():
    big_head = b"HTTP/1.1 200 OK\r\nX-Pad: " + b"a" * 400 + b"\r\nContent-Length: 2\r\n\r\nok"
    big_body = b"HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\n" + b"b" * 64
    lines, _ = with_servers([(serve_dir, "strict", 2)], serve_each(big_head, big_body),
                            lambda ports: ([endpoint(port=ports[0], max_head=256, max_body=32)], [call(), call()]))
    assert errors(lines) == ["response_too_large", "response_too_large"], lines


@case("chunked bodies and the chunk-metadata budget")
def _():
    good = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n20\r\n" + b"c" * 32 + b"\r\n0\r\n\r\n"
    tiny = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" + b"1;ext=abcdefghij\r\nc\r\n" * 32 + b"0\r\n\r\n"
    lines, _ = with_servers([(serve_dir, "strict", 2)], serve_each(good, tiny),
                            lambda ports: ([endpoint(port=ports[0], max_head=256, max_body=32)], [call(), call()]))
    assert errors(lines) == ["ok", "response_too_large"], lines
    assert results(lines)[0]["body"] == "c" * 32, lines


@case("content coding, trailing bytes, unclean end and redirects are refused")
def _():
    gzip = b"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 2\r\n\r\nok"
    identity = b"HTTP/1.1 200 OK\r\nContent-Encoding: identity\r\nContent-Length: 2\r\n\r\nok"
    trailing = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nokEXTRA"
    redirect = b"HTTP/1.1 302 Found\r\nLocation: https://api.fixture.test/v1/other\r\nContent-Length: 0\r\n\r\n"
    lines, _ = with_servers([(serve_dir, "strict", 4)], serve_each(gzip, identity, trailing, redirect),
                            lambda ports: ([endpoint(port=ports[0])], [call(), call(), call(), call()]))
    assert errors(lines) == ["malformed_response", "ok", "malformed_response", "redirect_refused:not_allowed"], lines
    # Bytes after a complete message in a later TLS record: the engine's
    # read after the end (Response_parser.finish) sees them.
    late = OK + b"X" * len(OK)
    lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(late, pieces=2, delay_ms=200),
                            lambda ports: ([endpoint(port=ports[0])], [call()]))
    assert errors(lines) == ["malformed_response"], lines
    # A peer that ends without close_notify (E6): never a response.
    lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(OK, mode="drop"),
                            lambda ports: ([endpoint(port=ports[0])], [call()]))
    assert errors(lines) == ["malformed_response"], lines


@case("a request that may have reached the server is outcome_unknown")
def _():
    # POST without an idempotency key: an idle timeout after the request was
    # sent, and the total deadline, are both outcome_unknown; the same POST
    # with a key reports the phase.
    lines, _ = with_servers(
        # One peer per call: each pauses past the total deadline.
        [(serve_dir, "strict", 1)] * 3,
        lambda children: [fixture.serve(child, OK, pieces=2, delay_ms=12000) for child in children],
        lambda ports: ([endpoint(name, port=port, idle_ms=500, total_ms=6000) for name, port in zip("abc", ports)],
                       [call(endpoint="a", method="POST", body="{}"),
                        call(endpoint="b", method="POST", body="{}", idempotency_key="k-1"), call(endpoint="c")]))
    assert errors(lines) == ["outcome_unknown", "timeout:idle", "timeout:idle"], lines
    body = b"HTTP/1.1 200 OK\r\nContent-Length: 40\r\n\r\n" + b"x" * 40
    lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(body, pieces=40, delay_ms=200),
                            lambda ports: ([endpoint(port=ports[0], total_ms=2000)], [call(method="POST", body="{}")]))
    assert errors(lines) == ["outcome_unknown"], lines


@case("revoked leaf and ALPN mismatch")
def _():
    lines, _ = with_servers([(revoked_dir, "strict", 1)], nothing,
                            lambda ports: ([endpoint(port=ports[0])], [call()]),
                            manifest=trust({"api": (ROOT, REVOKING_CRL)}))
    assert errors(lines) == ["tls_refused:revoked"], lines
    lines, _ = with_servers([(serve_dir, "strict", 1)], serve_each(OK),
                            lambda ports: ([endpoint(port=ports[0])], [call()]),
                            manifest=trust({"api": (ROOT, REVOKING_CRL)}))
    assert errors(lines) == ["ok"], ("the CRL control (unrevoked leaf)", lines)
    lines, _ = with_servers([(serve_dir, "noalpn", 1)], nothing,
                            lambda ports: ([endpoint(port=ports[0])], [call()]))
    assert errors(lines) == ["tls_refused:alpn"], lines


@case("material refused at startup: no helper runs a call")
def _():
    lines = run([endpoint(port=1), endpoint("other", port=1)], [call(), call(endpoint="other")],
                manifest=trust({"api": (ROOT, STALE_CRL), "other": (EXPIRED_ROOT, None)}))
    assert errors(lines) == ["endpoint_disabled:crl_stale", "endpoint_disabled:root_validity"], lines
    assert not spawned(lines), lines
    lines = run([endpoint(port=1), endpoint("other", port=1)], [call(endpoint="other")],
                manifest=trust({"api": (ROOT, None)}))
    assert errors(lines) == ["endpoint_disabled:not_configured"], lines


@case("material that expires while running disables the endpoint (E8)")
def _():
    # A CRL and a root valid for a few seconds: startup and the first calls
    # accept them; once the clock passes their end, the helper refuses the
    # same in-memory bytes before connecting.
    short_crl = place(pki.crl("root", dates=(utc(-60), utc(7))))
    brief = place(pki.dated_root("brief", utc(-60), utc(7)))
    brief_dir = pki.leaf("brief-leaf", "brief")
    lines, seen = with_servers(
        [(serve_dir, "strict", 2), (brief_dir, "strict", 2)],
        lambda children: (fixture.serve(children[0], OK), fixture.serve(children[1], OK)),
        lambda ports: ([endpoint(port=ports[0]), endpoint("other", port=ports[1])],
                       [call(), call(endpoint="other"), call(sleep_before_ms=9000), call(endpoint="other")]),
        manifest=trust({"api": (ROOT, short_crl), "other": (brief, None)}))
    assert errors(lines) == ["ok", "ok", "endpoint_disabled:crl_stale", "endpoint_disabled:root_validity"], lines
    assert [handshake for handshake, _ in seen] == ["HANDSHAKE psk=0 resumed=0"] * 2, seen


@case("production scopes: ambient needs a grant; a grant is endpoint- and time-bound")
def _():
    lines, _ = with_servers(
        [(serve_dir, "strict", 1)], serve_each(OK),
        lambda ports: ([endpoint(port=ports[0]), endpoint("other", port=ports[0])],
                       [call(), call(grant=dict(endpoints=["other"], expires_in_ms=60000)),
                        call(grant=dict(endpoints=["api"], expires_in_ms=-1)),
                        call(grant=dict(endpoints=["api"], expires_in_ms=60000))]),
        environment="production")
    assert errors(lines) == ["grant_required", "grant_refused", "grant_refused", "ok"], lines
    assert len(spawned(lines)) == 1, lines


# outbound-01 Task 8: declared redirects, idempotent retries and delivery.

def recorder(*steps):
    """Answer (server index, response, options) in turn; returns (drive, seen):
    `seen` holds every request the servers read, also when a step fails. One
    more read per server shows a request nobody expected."""
    seen = []

    def drive(children):
        for index, response, *options in steps:
            handshake, request = fixture.serve(children[index], response, **(options[0] if options else {}))
            if request:
                seen.append(request)
        for child in children:
            if fixture.serve(child, OK)[1]:
                seen.append(b"UNEXPECTED")
    return drive, seen


def head(request):
    return request.split(b"\r\n\r\n", 1)[0].decode().split("\r\n")


def per_call(lines):
    """The number of helpers each (sequential) call spawned."""
    counts, count = [], 0
    for line in lines:
        if "spawned" in line:
            count += 1
        elif "ok" in line:
            counts.append(count)
            count = 0
    return counts


def lookups(lines):
    return [line["lookups"] for line in lines if "lookups" in line][0]


events = runner.private("events")


def event():
    return events / f"e{next(counter)}"


def first_then(first, then):
    """A stand-in that runs `first` on its first run and `then` afterwards."""
    flag = event()
    return f"if [ -e {flag} ]; then {then}; else : > {flag}; {first}; fi"


@case("redirects are refused unless declared, and by status and target")
def _():
    statuses = [301, 302, 303, 307, 308, 300, 305, 306]
    drive, seen = recorder(*[(0, redirect("/v1/next", status)) for status in statuses],
                           (0, b"HTTP/1.1 304 Not Modified\r\n\r\n"))
    lines, _ = with_servers([(serve_dir, "strict", 10)], drive,
                            lambda ports: ([roomy(port=ports[0])], [call() for _ in range(9)]))
    assert errors(lines) == ["redirect_refused:not_allowed"] * 8 + ["ok"], lines
    assert results(lines)[-1]["status"] == 304 and len(seen) == 9 and b"UNEXPECTED" not in seen, (lines, seen)
    refused = [redirect("https://elsewhere.test/v1/x"), redirect("http://api.fixture.test/v1/x"),
               redirect("https://api.fixture.test/v1/x"),               # another port (443)
               redirect("/v2/x"), redirect("//api.fixture.test/v1/x"), redirect("next"), redirect("/v1/x#part"),
               redirect("https://user@api.fixture.test/v1/x"), redirect("https://127.0.0.1/v1/x"),
               redirect(None), redirect("/v1/a", headers="Location: /v1/a\r\n"),
               redirect("/v1/a", headers="location: /v1/b\r\n")]
    bad = [redirect("/v1/next", status) for status in (300, 305, 306)]
    drive, seen = recorder(*[(0, response) for response in refused + bad])
    lines, _ = with_servers([(serve_dir, "strict", len(refused + bad) + 1)], drive,
                            lambda ports: ([roomy(port=ports[0], max_hops=2)], [call() for _ in refused + bad]))
    assert errors(lines) == ["redirect_refused:undeclared_target"] * len(refused) \
        + ["redirect_refused:bad_status"] * 3, lines
    assert len(seen) == len(refused + bad) and b"UNEXPECTED" not in seen, seen


@case("redirect method, body, hop limit and same-origin credentials")
def _():
    secret = [["secret", "x-api-key", "k-1"], ["plain", "x-trace", "t"]]

    def endpoints(port, **changes):
        return [roomy(port=port, max_hops=1, credentials=["x-api-key"], **changes),
                roomy("second", port=port, prefix="/v2/", max_hops=1, methods=["GET", "POST", "PUT", "HEAD"])]
    # 303 becomes a GET without a body; every other status keeps both.
    drive, seen = recorder((0, redirect("/v2/next?a=1&b=x%2Fy+z", 303)), (0, OK))
    lines, _ = with_servers([(serve_dir, "strict", 3)], drive,
                            lambda ports: (endpoints(ports[0]), [call(method="POST", body="{}", headers=secret)]))
    assert errors(lines) == ["ok"] and results(lines)[0]["redirects"] == 1 and len(seen) == 2, (lines, seen)
    first, second = head(seen[0]), head(seen[1])
    assert first[0] == "POST /v1/health HTTP/1.1" and seen[0].endswith(b"\r\n\r\n{}"), seen
    assert second[0] == "GET /v2/next?a=1&b=x%2Fy+z HTTP/1.1" and seen[1].endswith(b"\r\n\r\n"), seen
    assert not any(line.lower().startswith("content-length") for line in second), seen
    assert "x-api-key: k-1" in first and "x-api-key: k-1" in second and "x-trace: t" in second, seen
    for status in (301, 302, 307, 308):
        drive, seen = recorder((0, redirect("/v2/next", status)), (0, OK))
        lines, _ = with_servers([(serve_dir, "strict", 3)], drive,
                                lambda ports: (endpoints(ports[0]), [call(method="POST", body="{}")]))
        assert errors(lines) == ["ok"] and len(seen) == 2, (status, lines, seen)
        assert seen[1].startswith(b"POST /v2/next HTTP/1.1\r\n") and seen[1].endswith(b"\r\n\r\n{}"), (status, seen)
    # The limit counts hops of the whole call, and lookups happen once per host.
    drive, seen = recorder(*[(0, redirect("/v1/again"))] * 3)
    lines, _ = with_servers([(serve_dir, "strict", 4)], drive,
                            lambda ports: ([roomy(port=ports[0], max_hops=2)], [call()]))
    assert errors(lines) == ["redirect_refused:hop_limit"] and len(seen) == 3 and lookups(lines) == 1, (lines, seen)


@case("credentials are absent on every hop after an origin change")
def _():
    # Another port is another origin. Then come a hop within that origin, one
    # to a third origin and one back to the first.
    location = lambda host, port, path: redirect(f"https://{host}:{port}/v1/{path}")  # noqa: E731
    box = {}

    def drive(children):
        ports = box["ready"].wait(30) and box["ports"]
        steps = [(0, location(fixture.HOST, ports[1], "b")), (1, redirect("/v1/b2")),
                 (1, location(OTHER_HOST, ports[2], "c")), (2, location(fixture.HOST, ports[0], "d")), (0, OK)]
        inner, box["seen"] = recorder(*steps)
        inner(children)

    def build(ports):
        box["ports"] = ports
        box["ready"].set()
        return ([roomy(port=ports[0], max_hops=4, credentials=["x-api-key"]),
                 roomy("second", port=ports[1], max_hops=1), roomy("third", host=OTHER_HOST, port=ports[2], max_hops=1)],
                [call(headers=[["secret", "x-api-key", "k-1"], ["secret", "authorization", "s-1"],
                               ["plain", "x-trace", "t"]])])
    box["ready"] = threading.Event()
    lines, _ = with_servers([(serve_dir, "strict", 3), (serve_dir, "strict", 3), (other_dir, "strict", 2)], drive, build,
                            resolver={fixture.HOST: ["127.0.0.1"], OTHER_HOST: ["127.0.0.1"]})
    seen = [head(request) for request in box["seen"]]
    assert errors(lines) == ["ok"] and results(lines)[0]["redirects"] == 4 and lookups(lines) == 2, lines
    assert [request[0].split()[1] for request in seen] == ["/v1/health", "/v1/b", "/v1/b2", "/v1/c", "/v1/d"], seen
    assert "x-api-key: k-1" in seen[0] and "authorization: s-1" in seen[0], seen
    for request in seen[1:]:
        assert "x-trace: t" in request, request
        assert not any(line.startswith(("x-api-key", "authorization")) for line in request), request
    # Another host on the same port is another origin too (a stand-in that
    # keeps what it read: the material, then the request).
    first, second = event(), event()

    def keeps(file, response):
        return says(response, sent=f"echo '{STATUS}'; /bin/cat > {file}")
    fake = fake_helper("other-host", [first_then(keeps(first, redirect(f"https://{OTHER_HOST}:1/v1/x")),
                                                 keeps(second, OK))])
    lines = run([roomy(port=1, max_hops=1), roomy("second", host=OTHER_HOST, port=1)],
                [call(headers=[["secret", "authorization", "s-1"]])], helper=fake,
                resolver={fixture.HOST: ["127.0.0.1"], OTHER_HOST: ["127.0.0.1"]})
    assert errors(lines) == ["ok"] and lookups(lines) == 2, lines
    assert b"authorization: s-1" in first.read_bytes() and b"GET /v1/x " in second.read_bytes(), lines
    assert b"s-1" not in second.read_bytes(), "a credential reached another host"


@case("a redirect target passes the caller's own path and query checks")
def _():
    targets = ["/v1/../admin", "/v1/%2e%2e/admin", "/v1/a%2Fb", "/v1/a%5cb", "/v1/%252e%252e/x", "/v1/..;x/y",
               "/v1/a//b", "/v1/%E2%80%A4%E2%80%A4/x", "/v1/%EF%BC%8E/x", "/v1/%c0%ae", "/v1/%00", "/v1/a%zz",
               "/v1/a\\b", "/v1/a?b=%zz", "/v1/a?=1", "/v1/a?" + "&".join(f"k{i}=1" for i in range(65)),
               "/v1/a?k=" + "v" * 1025]
    accepted = ["/v1/%C3%A9/x?q=%2e%2e%2F&flag", "/v1/"]
    drive, seen = recorder(*[(0, redirect(target)) for target in targets],
                           *[step for target in accepted for step in ((0, redirect(target)), (0, OK))])
    connections = len(targets) + 2 * len(accepted) + 1
    lines, _ = with_servers([(serve_dir, "strict", connections)], drive,
                            lambda ports: ([roomy(port=ports[0], max_hops=1)], [call() for _ in targets + accepted]))
    assert errors(lines) == ["path_refused"] * len(targets) + ["ok"] * len(accepted), \
        list(zip(targets + accepted, errors(lines)))
    assert per_call(lines) == [1] * len(targets) + [2] * len(accepted), per_call(lines)
    assert [head(seen[-3])[0], head(seen[-1])[0]] == [f"GET {target} HTTP/1.1" for target in accepted], seen


@case("an outside endpoint never redirects to an internal one")
def _():
    # Stand-in helpers: nothing connects to the public address.
    outside, public = "outside.fixture.test", "93.184.215.14"
    reached = event()
    at = lambda host, port: redirect(f"https://{host}:{port}/v1/x")  # noqa: E731
    fake = fake_helper("classes", [
        says(at(outside, 2)), says(OK), says(at(fixture.HOST, 4)), f": > {reached}; {says(OK)}", says(at(outside, 2)),
        says(at(outside, 3)), says(at(fixture.HOST, 8)), f": > {reached}; {says(OK)}"])
    external = dict(ranges=None, max_hops=3)
    lines = run([roomy("in-to-out", port=1, max_hops=3), roomy("out", host=outside, port=2, **external),
                 roomy("out-to-in", host=outside, port=3, **external), roomy("inside", port=4),
                 roomy("out-to-out", host=outside, port=5, **external), roomy("in-out-in", port=6, max_hops=3),
                 roomy("same-host", port=7, max_hops=3), roomy("out-same-host", port=8, **external)],
                [call(endpoint=name) for name in ("in-to-out", "out-to-out", "out-to-in", "in-out-in", "same-host")],
                helper=fake, resolver={fixture.HOST: ["127.0.0.1"], outside: [public]})
    # The last one: the host was resolved for an internal endpoint, but every
    # hop admits the answers again under its own endpoint's address rule.
    assert errors(lines) == ["ok", "ok", "redirect_refused:undeclared_target", "redirect_refused:undeclared_target",
                             "address_refused:loopback"], lines
    assert per_call(lines) == [2, 2, 1, 2, 1] and not reached.exists(), lines


@case("no request body goes from an internal endpoint to an external one (E12)")
def _():
    # Stand-in helpers; port 20 is the outside server, whose host resolves to
    # a public address. Nothing connects to it.
    outside = "outside.fixture.test"
    away = f"https://{outside}:20/v1/x"
    post, put, get = dict(method="POST", body="{}"), dict(method="PUT", body="{}"), {}
    keyed = dict(post, idempotency_key="k-1")
    refused = "redirect_refused:not_allowed"
    # (status, request, expected, helpers); the endpoint at port i answers.
    table = [(status, post, refused, 1) for status in (301, 302, 307, 308)] + [
        (307, keyed, refused, 1), (308, put, refused, 1),
        (303, post, "ok", 2), (303, put, "ok", 2), (302, get, "ok", 2),
        (307, dict(method="POST"), "ok", 2)]                     # a POST without a body
    chain, outer, listed = len(table) + 1, len(table) + 3, len(table) + 5
    methods = ["GET", "POST", "PUT"]
    scripts = [says(redirect(away, status)) for status, *_ in table] + [
        says(redirect(f"https://{fixture.HOST}:{chain + 1}/v1/x", 307)), says(redirect(away, 307)),
        says(redirect(f"https://{outside}:{outer + 1}/v1/x", 307)), says(OK), says(redirect(away, 307))]
    scripts += ["exit 0"] * (19 - len(scripts)) + [says(OK)]
    inside = [roomy(f"e{port}", port=port, max_hops=3, methods=methods) for port in (*range(1, chain + 2), listed)]
    external = dict(host=outside, ranges=None, max_hops=3, methods=methods)
    lines = run(inside + [roomy("outer", port=outer, **external), roomy("outer-next", port=outer + 1, **external),
                          roomy("away", port=20, **external)],
                [call(endpoint=f"e{port}", **fields) for port, (_, fields, *_) in enumerate(table, 1)]
                # Each hop is judged by the endpoint that answered: inside,
                # inside, outside is refused at the second answer; a body may
                # stay outside; and no later check can hide the refusal.
                + [call(endpoint=f"e{chain}", **post), call(endpoint="outer", **post),
                   call(endpoint=f"e{listed}", grant=dict(endpoints=[f"e{listed}"], expires_in_ms=600000), **post)],
                helper=fake_helper("bodies", scripts),
                resolver={fixture.HOST: ["127.0.0.1"], outside: ["93.184.215.14"]})
    got = list(zip(errors(lines), per_call(lines)))
    assert got == [row[2:] for row in table] + [(refused, 2), ("ok", 2), (refused, 1)], got
    # The outside host is looked up only for calls that may go there.
    assert lookups(lines) == len(got) + 4, lines


@case("a 303 to a GET drops the content headers (E12)")
def _():
    headers = [["plain", "Content-Type", "application/json"], ["plain", "content-language", "en"], ["plain", "x-trace", "t"]]
    for status, kept in ((303, False), (307, True)):
        drive, seen = recorder((0, redirect("/v1/next", status)), (0, OK))
        lines, _ = with_servers([(serve_dir, "strict", 3)], drive, lambda ports: (
            [roomy(port=ports[0], max_hops=1)], [call(method="POST", body="{}", headers=headers)]))
        assert errors(lines) == ["ok"] and len(seen) == 2, (status, lines, seen)
        first, second = ([line.lower() for line in head(request)] for request in seen)
        assert "content-type: application/json" in first and "x-trace: t" in second, seen
        assert any(line.startswith("content-") for line in second) == kept, (status, seen)


@case("of equal matches the endpoint that answered is the target (E12)")
def _():
    drive, seen = recorder(*[(0, redirect("/v1/next", 303)), (0, OK)] * 2)
    grant = lambda name: dict(endpoints=[name], expires_in_ms=600000)  # noqa: E731
    lines, _ = with_servers([(serve_dir, "strict", 5)], drive, lambda ports: (
        [roomy("a-twin", port=ports[0], max_hops=1, methods=["GET"]), roomy("b-twin", port=ports[0], max_hops=1)],
        [call(endpoint="b-twin", method="POST", body="{}", grant=grant("b-twin")),
         call(endpoint="a-twin", grant=grant("a-twin"))]))
    assert errors(lines) == ["ok", "ok"] and len(seen) == 4 and b"UNEXPECTED" not in seen, (lines, seen)
    # Only the endpoint that answered is preferred, not the one that was called.
    drive, seen = recorder((0, redirect("/v2/x")), (0, redirect("/v1/x")))
    lines, _ = with_servers([(serve_dir, "strict", 3)], drive, lambda ports: (
        [roomy("a-twin", port=ports[0]), roomy("b-twin", port=ports[0], max_hops=2),
         roomy("c-other", port=ports[0], prefix="/v2/", max_hops=1)],
        [call(endpoint="b-twin", grant=dict(endpoints=["b-twin", "c-other"], expires_in_ms=600000))]))
    assert errors(lines) == ["grant_refused"] and len(seen) == 2 and b"UNEXPECTED" not in seen, (lines, seen)


@case("each hop follows its own endpoint's retry policy (E12)")
def _():
    to = lambda port: says(redirect(f"https://api.fixture.test:{port}/v1/x"))  # noqa: E731
    failed = "echo 'FAILED connect'; exit 1"
    retried = dict(attempts=3, retry_statuses=[])
    lines = run([roomy(port=1, max_hops=1), roomy("eager", port=2, **retried),
                 roomy("caller", port=3, max_hops=1, **retried), roomy("once", port=4)],
                [call(), call(endpoint="caller")], helper=fake_helper("hop-policy", [to(2), failed, to(4), failed]))
    assert list(zip(errors(lines), per_call(lines))) == [("retry_exhausted:connect_failed", 4), ("connect_failed", 2)], lines


@case("each endpoint on the way must itself allow redirects")
def _():
    fake = fake_helper("strict-hop", [says(redirect("https://api.fixture.test:2/v1/x")),
                                      says(redirect("https://api.fixture.test:1/v1/x"))])
    lines = run([roomy(port=1, max_hops=5), roomy("second", port=2)], [call(), call(endpoint="second")], helper=fake)
    assert errors(lines) == ["redirect_refused:not_allowed"] * 2 and per_call(lines) == [2, 1], lines


@case("a refused redirect to a POST says the server answered")
def _():
    drive, seen = recorder((0, redirect("/v1/x", 307)), (0, redirect("https://elsewhere.test/", 303)))
    lines, _ = with_servers([(serve_dir, "strict", 3)], drive,
                            lambda ports: ([roomy(port=ports[0]), roomy("follows", port=ports[0], max_hops=1)],
                                           [call(method="POST", body="{}"),
                                            call(endpoint="follows", method="POST", body="{}")]))
    assert errors(lines) == ["redirect_refused:not_allowed", "redirect_refused:undeclared_target"], lines
    assert len(seen) == 2 and per_call(lines) == [1, 1] and b"UNEXPECTED" not in seen, seen


@case("a sent POST whose next hop fails is outcome_unknown")
def _():
    # Against the real peer: the next hop's connection is refused.
    with socket.socket() as closed:
        closed.bind(("127.0.0.1", 0))
        dead = closed.getsockname()[1]
    drive, seen = recorder(*[(0, redirect(f"https://api.fixture.test:{dead}/v1/x", 303))] * 3)
    lines, _ = with_servers([(serve_dir, "strict", 4)], drive,
                            lambda ports: ([roomy(port=ports[0], max_hops=1), roomy("dead", port=dead)],
                                           [call(method="POST", body="{}"), call(),
                                            call(method="POST", body="{}", idempotency_key="k-1")]))
    assert errors(lines) == ["outcome_unknown", "connect_failed", "connect_failed"], lines
    assert len(seen) == 3 and b"UNEXPECTED" not in seen, seen
    # Every other way the next hop can fail, with a stand-in: (the target's
    # script, the target's declaration, the location's path, the real code).
    table = [("echo 'FAILED connect'; exit 1", {}, "/v1/x", "connect_failed"),
             ("echo 'TIMEOUT connect'; exit 1", {}, "/v1/x", "timeout:connect"),
             ("echo 'REFUSED wrong_name'; exit 1", {}, "/v1/x", "tls_refused:wrong_name"),
             ("exit 0", {}, "/v1/x", "helper_broken"),
             (f"{SENT}; exit 2", {}, "/v1/x", "malformed_response"),
             ("exit 0", {}, "/v1/../x", "path_refused"),
             ("exit 0", dict(methods=["POST"]), "/v1/x", "method_not_allowed"),
             ("exit 0", dict(host=OTHER_HOST), "/v1/x", "resolve_failed"),
             ("exit 0", dict(ranges=["10.0.0.0/8"]), "/v1/x", "address_refused:outside_declared_range"),
             ("exit 0", dict(name="unlisted"), "/v1/x", "grant_refused"),
             ("exit 0", dict(name="disabled"), "/v1/x", "endpoint_disabled:not_configured")]
    scripts, endpoints, names = [], [], []
    for index, (script, declaration, path, _) in enumerate(table):
        port, name = 2 * index + 1, f"start{index}"
        target = dict(dict(name=f"target{index}", host=fixture.HOST), **declaration)
        scripts += [says(redirect(f"https://{target['host']}:{port + 1}{path}", 303)), script]
        endpoints += [roomy(name, port=port, max_hops=1), roomy(port=port + 1, **target)]
        names.append(name)
    grant = dict(endpoints=[e["name"] for e in endpoints if e["name"] != "unlisted"], expires_in_ms=600000)
    manifest = trust({e["name"]: (ROOT, None) for e in endpoints if e["name"] != "disabled"})
    lines = run(endpoints, [call(endpoint=name, method=method, body=body, idempotency_key=key, grant=grant)
                            for name in names
                            for method, body, key in (("POST", "{}", None), ("POST", "{}", "k-1"), ("GET", "", None))],
                helper=fake_helper("next-hop-fails", scripts), manifest=manifest)
    got = errors(lines)
    assert got[0::3] == ["outcome_unknown"] * len(table), got[0::3]
    assert got[1::3] == got[2::3] == [code for _, _, _, code in table], (got[1::3], got[2::3])


@case("a client that finishes during the next hop")
def _():
    # The second helper has been spawned, or has reported PROFILE_OK.
    for point, script in (("spawn", HANG), ("profile", f"echo '{STATUS}'; {HANG}")):
        fake = fake_helper(f"finishes-{point}", [says(redirect("https://api.fixture.test:2/v1/x", 303)), script])
        for key, method, expected in ((None, "POST", "outcome_unknown"), ("k-1", "POST", "cancelled"),
                                      (None, "GET", "cancelled")):
            lines = run([roomy(port=1, max_hops=1), roomy("second", port=2)],
                        [call(method=method, body="{}" if method == "POST" else "", idempotency_key=key)],
                        helper=fake, outlive=point, outlive_count=2)
            assert errors(lines) == [expected] and len(spawned(lines)) == 2 and gone(lines), (point, expected, lines)


@case("which failures are retried")
def _():
    idle = dict(idle_ms=1000)
    failed = "echo 'FAILED connect'; exit 1"
    ended = f"{SENT}; exit 2"
    get, post, keyed = ("GET", None), ("POST", None), ("POST", "k-1")
    table = [
        # (script, declaration, request, expected, helpers)
        (failed, {}, get, "retry_exhausted:connect_failed", 3),
        ("echo 'TIMEOUT connect'; exit 1", {}, get, "retry_exhausted:timeout:connect", 3),
        ("echo 'TIMEOUT handshake'; exit 1", {}, get, "retry_exhausted:timeout:handshake", 3),
        ("echo 'REFUSED helper_failed'; exit 1", {}, get, "retry_exhausted:tls_refused:helper_failed", 3),
        ("echo 'REFUSED wrong_name'; exit 1", {}, get, "tls_refused:wrong_name", 1),
        ("exit 0", {}, get, "helper_broken", 1),
        (ended, {}, get, "retry_exhausted:malformed_response", 3),       # sent, no response byte
        (f"{SENT}; printf H; exit 2", {}, get, "malformed_response", 1),  # one response byte
        (f"{SENT}; {HANG}", idle, get, "timeout:idle", 1),               # sent, silent
        (f"{SENT}; exit 3", {}, get, "timeout:total", 1),
        (f"{SENT}; kill -KILL $$", {}, get, "helper_broken", 1),
        (failed, {}, keyed, "retry_exhausted:connect_failed", 3),
        (failed, {}, post, "connect_failed", 1),
        (ended, {}, post, "outcome_unknown", 1),
        (first_then(failed, says(OK)), {}, get, "ok", 2),
        (first_then(ended, says(OK)), {}, keyed, "ok", 2),
        (first_then(failed, "exit 0"), {}, get, "retry_exhausted:helper_broken", 2),
        (first_then(failed, f"{SENT}; exit 3"), {}, get, "timeout:total", 2),
        (failed, dict(attempts=None), get, "connect_failed", 1),
        # A followed redirect: each hop has its own budget, and only a call
        # that began idempotent or keyed is retried on any hop.
        (says(redirect("https://api.fixture.test:22/v1/x", 303)), {}, get, "retry_exhausted:connect_failed", 4),
        (says(redirect("https://api.fixture.test:22/v1/x", 303)), {}, post, "outcome_unknown", 2),
        (failed, {}, get, "retry_exhausted:connect_failed", 3),
        # The helper's own local failure after the write (exit 1) is not a
        # connection that ended; a clean end without one byte is (E12).
        (f"{SENT}; exit 1", {}, get, "malformed_response", 1),
        (f"{SENT}; exit 1", {}, keyed, "malformed_response", 1),
        (SENT, {}, get, "retry_exhausted:malformed_response", 3)]
    fake = fake_helper("retries", [script for script, *_ in table])
    endpoints = [roomy(f"e{port}", port=port, **dict(dict(attempts=3, retry_statuses=[503], max_hops=1), **declared))
                 for port, (_, declared, *_) in enumerate(table, 1)]
    lines = run(endpoints, [call(endpoint=f"e{port}", method=method, body="{}" if method == "POST" else "",
                                 idempotency_key=key)
                            for port, (_, _, (method, key), *_) in enumerate(table, 1)], helper=fake)
    got = list(zip(errors(lines), per_call(lines)))
    assert got == [tuple(row[3:]) for row in table], \
        [(index, row, pair) for index, (row, pair) in enumerate(zip(table, got), 1) if tuple(row[3:]) != pair]
    assert [r["attempts"] for r in results(lines) if r["ok"]] == [2, 2], lines


@case("retries against the real peer")
def _():
    busy = b"HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n"
    broken = b"HTTP/1.1 500 Broken\r\nContent-Length: 0\r\n\r\n"
    drop = dict(mode="drop")
    post = dict(method="POST", body="{}")
    # (responses, request, expected, attempts)
    table = [([(busy,), (OK,)], {}, "ok", 200, 2), ([(busy,)] * 3, {}, "ok", 503, 3),
             ([(broken,)], {}, "ok", 500, 1), ([(busy,)], post, "ok", 503, 1),
             ([(b"", drop), (OK,)], {}, "ok", 200, 2),
             ([(b"", drop), (OK,)], dict(post, idempotency_key="k-1"), "ok", 200, 2),
             ([(b"", drop)], post, "outcome_unknown", None, None),
             ([(b"HTTP/1.1 200", drop)], {}, "malformed_response", None, None)]
    drive, seen = recorder(*[(0, *response) for responses, *_ in table for response in responses])
    total = sum(len(responses) for responses, *_ in table)
    lines, _ = with_servers([(serve_dir, "strict", total + 1)], drive,
                            lambda ports: ([roomy(port=ports[0], attempts=3, retry_statuses=[503])],
                                           [call(**fields) for _, fields, *_ in table]))
    assert [(r.get("error", "ok"), r.get("status"), r.get("attempts")) for r in results(lines)] \
        == [row[2:] for row in table], lines
    assert per_call(lines) == [len(responses) for responses, *_ in table], lines
    assert len(seen) == total and b"UNEXPECTED" not in seen, seen
    assert lookups(lines) == len(table), "one lookup per call"
    keyed = [request for request in seen if b"Idempotency-Key: k-1" in request]
    assert len(keyed) == 2 and keyed[0] == keyed[1] and keyed[0].endswith(b"\r\n\r\n{}"), keyed
    # A refused connection.
    with socket.socket() as closed:
        closed.bind(("127.0.0.1", 0))
        dead = closed.getsockname()[1]
    lines = run([roomy(port=dead, attempts=2, retry_statuses=[])], [call(), call(**post)])
    assert errors(lines) == ["retry_exhausted:connect_failed", "connect_failed"] and per_call(lines) == [2, 1], lines
    assert lookups(lines) == 2, lines


@case("the grant is checked again for every attempt and hop")
def _():
    # Both answers arrive after the grant has expired.
    busy = b"HTTP/1.1 503 Busy\r\nContent-Length: 0\r\n\r\n"
    short = dict(endpoints=["api", "hops"], expires_in_ms=2000)
    drive, seen = recorder((0, busy, dict(delay_ms=3000)), (0, redirect("/v1/x"), dict(delay_ms=3000)),
                           (0, redirect("/v2/x")))
    lines, _ = with_servers(
        [(serve_dir, "strict", 4)], drive,
        lambda ports: ([roomy(port=ports[0], attempts=3, retry_statuses=[503]),
                        roomy("hops", port=ports[0], max_hops=2),
                        roomy("unlisted", port=ports[0], prefix="/v2/")],
                       [call(grant=short), call(endpoint="hops", grant=short),
                        call(endpoint="hops", grant=dict(short, expires_in_ms=600000))]), environment="production")
    assert errors(lines) == ["grant_refused"] * 3 and per_call(lines) == [1, 1, 1], lines
    assert len(seen) == 3 and b"UNEXPECTED" not in seen, seen


@case("the total deadline covers backoff and hops")
def _():
    limit = event()
    fake = fake_helper("deadline", [
        "echo 'FAILED connect'; exit 1", f"/bin/sleep 1; {says(redirect('https://api.fixture.test:3/v1/x'))}",
        f"echo \"$7\" > {limit}; {SENT}; {HANG}", "echo 'FAILED connect'; exit 1"])
    lines = run([roomy(port=1, attempts=2, retry_statuses=[], base_backoff_ms=20000, max_backoff_ms=20000,
                       connect_ms=1000, handshake_ms=1000, resolve_ms=1000, total_ms=3000),
                 roomy("slow", port=2, max_hops=1, connect_ms=1000, handshake_ms=1000, resolve_ms=1000, total_ms=6000),
                 roomy("target", port=3),
                 roomy("waits", port=4, attempts=2, retry_statuses=[], base_backoff_ms=1000, max_backoff_ms=1000)],
                [call(), call(endpoint="slow"), call(endpoint="waits")], helper=fake)
    assert errors(lines) == ["timeout:total", "timeout:total", "retry_exhausted:connect_failed"], lines
    assert per_call(lines) == [1, 2, 2], lines
    check_time(results(lines)[0], 3000, 9000)      # the backoff alone is at least 10 s
    check_time(results(lines)[1], 6000, 15000)     # the target's own limits are 20 s and 60 s
    check_time(results(lines)[2], 500, 15000)      # the backoff was waited for
    # The helper of the next hop is given only what is left of the call.
    assert 1 <= int(limit.read_text()) <= 5000, limit.read_text()


@case("a hop takes the target endpoint's slot and releases it")
def _():
    to = lambda port: redirect(f"https://api.fixture.test:{port}/v1/x", 303)  # noqa: E731
    wait = lambda *files: "until " + " && ".join(f"[ -e {f} ]" for f in files) + "; do /bin/sleep 0.05; done"  # noqa: E731
    # A direct call holds the target's only slot while two calls are
    # redirected there; it ends only after both have.
    held, one, two = event(), event(), event()
    fake = fake_helper("slot-taken", [says(to(2)), f"{SENT}; : > {held}; {wait(one, two)}; printf '{HEAD}ok'"])
    lines = run([roomy(port=1, max_hops=1), roomy("target", port=2, max_concurrent=1)],
                [call(endpoint="target"), call(wait_for=str(held), touch_after=str(one)),
                 call(method="POST", body="{}", wait_for=str(held), touch_after=str(two))], helper=fake, parallel=True)
    assert {r["call"]: r.get("error", "ok") for r in results(lines)} == {0: "ok", 1: "overloaded", 2: "outcome_unknown"}, lines
    # A redirected call holds both slots while it is at the target.
    held, one, two = event(), event(), event()
    fake = fake_helper("slots-held", [says(to(2)), f"{SENT}; : > {held}; {wait(one, two)}; printf '{HEAD}ok'"])
    lines = run([roomy(port=1, max_hops=1, max_concurrent=1), roomy("target", port=2, max_concurrent=1)],
                [call(), call(wait_for=str(held), touch_after=str(one)),
                 call(endpoint="target", wait_for=str(held), touch_after=str(two))], helper=fake, parallel=True)
    assert {r["call"]: r.get("error", "ok") for r in results(lines)} == {0: "ok", 1: "overloaded", 2: "overloaded"}, lines
    # Back at an endpoint whose slot the call holds, it needs no second one;
    # and both slots are free after success and after failure.
    fake = fake_helper("slots-freed", [first_then(says(to(2)), says(OK)), says(to(1)),
                                       says(to(4)), "echo 'FAILED connect'; exit 1"])
    one_each = dict(max_hops=2, max_concurrent=1)
    lines = run([roomy(port=1, **one_each), roomy("second", port=2, **one_each), roomy("fails", port=3, **one_each),
                 roomy("dead", port=4, **one_each)],
                [call(), call(endpoint="second"), call(endpoint="fails"), call(endpoint="fails"), call(endpoint="dead")],
                helper=fake)
    assert errors(lines) == ["ok", "ok"] + ["connect_failed"] * 3, lines
    assert [r["redirects"] for r in results(lines) if r["ok"]] == [2, 1], lines
    assert [r["slots"] for r in results(lines)] == [0] * 5, lines


runner.close()
case.finish()
print("call engine verified")
