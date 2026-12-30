"""The contract of the outbound double (outbound-03 Task 5, spec section 5).

    test_calls.py CALLS HELPER SERVER OPENSSL_PREFIX [PART OF A CASE'S NAME]...

CALLS is calls.exe, which holds the cases. Each runs in one process on the double and in another on the real client
with the built HELPER, against peers that this test starts on loopback: SERVER (pq_fixture_server.exe),
crafted_peer.py, openssl s_server, a closed port or a listener with a full queue. On Darwin the connect timeout
uses a test build with a pending socket. The table identifies this and cases that use helper scripts as stand-ins.
Both sides are given the same ports, so also those are equal.

For the real side it also compares what the server received with what the engine noted of the request.
"""
from contextlib import contextmanager
from datetime import datetime, timedelta, timezone
import os
from pathlib import Path
import shutil
import socket
import sys
import tempfile
import threading
import time

ROOT = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[3])
sys.path.insert(0, str(ROOT / "test/outbound"))
from build_c import resolve_prefix  # noqa: E402
import fixture  # noqa: E402
import contract  # noqa: E402
from contract import Failed, Side, Stop  # noqa: E402

calls, helper_build, server_bin, prefix = sys.argv[1:5]
UNCOMPARED = [
    "system DNS: every outbound case, also one marked real, uses the static resolver of the test seam on the real side",
    "handshake_ms, wire_out and wire_in of a response: a double makes no handshake",
    "how long anything takes, and the length of a backoff: the double's is the longest, the real one is random",
    "the address that is connected to: the double contacts none",
    "the number of descriptors that a call needs for a moment: a real helper is a process",
    "the order of the requests and what is held after each call, where calls run at once: the requests are compared sorted",
    "the caps and counts of the process, beyond that nothing is held after a call",
]
BRIEF = 7  # seconds for which the expiring material is valid; startup has to check it in that time


def utc(seconds):
    return (datetime.now(timezone.utc) + timedelta(seconds=seconds)).strftime("%Y%m%d%H%M%SZ")


class Peers:
    """The certificates that the servers show, and the material that the endpoints trust."""

    def __init__(self, runner):
        pki, self.runner = runner.pki, runner
        pki.root("other")
        pki.root("weak-root", algorithm="ML-DSA-44")
        pki.root("rsa-root", algorithm="RSA")
        self.leaves = {"leaf": runner.serve_dir, "elsewhere": pki.leaf("elsewhere", "root", dns="other.fixture.test"),
                       "under-other": pki.leaf("under-other", "other"), "under-weak": pki.leaf("under-weak", "weak-root"),
                       "under-rsa": pki.leaf("under-rsa", "rsa-root"), "revoked": pki.leaf("revoked", "root")}
        self.material = {"root": (runner.root, None),
                         "revoking": (runner.root, runner.place(pki.crl("root", revoked=("revoked",))))}

    def trusted(self, name):
        """(root, CRL or None). What expires is made anew, just before it is used."""
        place, pki = self.runner.place, self.runner.pki
        if name == "brief-root":
            return place(pki.dated_root("brief", utc(-60), utc(BRIEF))), None
        if name == "brief-crl":
            return self.runner.root, place(pki.crl("root", dates=(utc(-60), utc(BRIEF))))
        return self.material[name]


@contextmanager
def closed_port():
    # A port that was just free and is closed again, as in test_client.py.
    with socket.socket() as closed:
        closed.bind(("127.0.0.1", 0))
        port = closed.getsockname()[1]
    yield None, port


class Ended:
    """How many connections of each port have ended, as the real side tells."""

    def __init__(self):
        self.count, self.changed = {}, threading.Condition()

    def notice(self, line):
        if "closed" in line:
            with self.changed:
                self.count[line["closed"]] = self.count.get(line["closed"], 0) + 1
                self.changed.notify_all()

    def wait(self, port, number):
        with self.changed:
            assert self.changed.wait_for(lambda: self.count.get(port, 0) >= number, 60), "a connection did not end"


def drive(listener, child, port, answers, ended, seen):
    """Answers the connections of one fixture server in turn, and keeps each request."""
    for number, answer in enumerate(answers, 1):
        if listener["mode"] == "stall":
            ended.wait(port, number)
            child.stdin.write(b"\n")
        elif answer is None:
            seen.append((child.stdout.readline().decode().strip(), b""))
        else:
            seen.append(fixture.serve(child, Path(answer["file"]).read_bytes(), pieces=answer["pieces"],
                                      delay_ms=answer["pause"], mode=answer["ending"]))
            if answer["ending"] == "hold":
                ended.wait(port, number)
                child.stdin.write(b"CLOSE\n")
        child.stdin.flush()


def received(request):
    """A request that a server read, in the form of a record. A secret value cannot be told from another here."""
    head, body = request.split(b"\r\n\r\n", 1)
    first, *headers = head.decode().split("\r\n")
    method, target, version = first.split(" ")
    assert version == "HTTP/1.1", first
    return method, target, [tuple(header.split(": ", 1)) for header in headers], body.decode()


def same_request(record, request):
    """What the engine noted is what the server got, and nothing more was sent but the framework's own headers."""
    method, target, headers, body = received(request)
    own = [(name, value) for name, value in headers
           if name not in ("Host", "Connection", "Accept-Encoding", "Content-Length", "Idempotency-Key")]
    noted = [(name, value) for name, value in record["headers"]]
    shown = [(name, None if (name, None) in noted else value) for name, value in own]
    size = record["body"]["bytes"] if isinstance(record["body"], dict) else None
    problems = [what for what, same in (
        ("method", record["method"] == method), ("target", record["target"] == target), ("headers", shown == noted),
        ("key", record["keyed"] == any(name == "Idempotency-Key" for name, _ in headers)),
        ("body", len(body) == size if size else record["body"] == body)) if not same]
    if problems:
        raise Failed(f"the server got another {' and '.join(problems)} than the engine noted: {request[:300]} {record}")


def reached_the_body(listeners, ports, answers, lines):
    """A body that drips has begun when its limit passes. Each read of the engine takes a piece or more of what the
    server sent, because its buffer is larger."""
    for listener in listeners:
        for answer in answers[listener["name"]]:
            if answer and answer["pieces"] > 1:
                text = Path(answer["file"]).read_bytes()
                least = len(text) // answer["pieces"]
                reads = [line["reads"] for line in lines if line.get("closed") == ports[listener["name"]]]
                if not reads or min(reads) * least <= text.index(b"\r\n\r\n") + 4:
                    raise Failed(f"a body that drips did not begin: {reads} reads of {least} bytes or more")


exchanged = []  # one entry for each request that was read by a server and compared


def on_real(case, runner, peers):
    """The real side: its lines and the port of each listener."""
    listeners, open_, ended = case["listeners"], [], Ended()
    scripts = [listener["script"] for listener in listeners if listener["kind"] == "script"]
    assert not scripts or len(scripts) == len(listeners), "a script stands in for the helper of every endpoint"
    helper = runner.fake_helper(f"stand-in-{next(runner.counter)}", scripts) if scripts else runner.helper
    if any(listener["kind"] == "full" for listener in listeners):
        assert all(listener["kind"] == "full" for listener in listeners)
        helper = fixture.pending_helper(runner.helper, server_bin, runner)
    directory = Path(tempfile.mkdtemp(dir=runner.base))
    threads, faults, seen = [], [], {}
    try:
        for index, listener in enumerate(listeners, 1):
            kind, connections = listener["kind"], listener["connections"]
            context = {
                "server": lambda: fixture.server(server_bin, peers.leaves[listener["leaf"]], listener["mode"], connections),
                "crafted": lambda: fixture.crafted_peer(listener["mode"]),
                "openssl": lambda: fixture.s_server(runner.pki, runner.serve_dir, connections, *listener["options"]),
                "closed": closed_port, "full": fixture.pending_listener,
                "script": lambda: contextmanager(lambda: (yield None, index))()}[kind]()
            assert kind != "crafted" or connections == 1, "crafted_peer.py takes one connection"
            open_.append((context, context.__enter__()))
        ports = {listener["name"]: port for listener, (_, (_, port)) in zip(listeners, open_)}
        with contract.specification(directory, case=case["name"], ports=ports, answers=str(directory)) as spec, \
                Side([calls, "answers", spec], 30, directory) as side:
            answers = side.read()[0]["answers"]
        trust = {listener["name"]: peers.trusted(listener.get("trust", "root")) for listener in listeners}
        expires = time.monotonic() + BRIEF + 1.5 if any("brief" in l.get("trust", "") for l in listeners) else 0

        def driver(listener, child, port):
            try:
                drive(listener, child, port, answers[listener["name"]], ended, seen.setdefault(listener["name"], []))
            except Exception as error:  # shown below, not in this thread
                faults.append((listener["name"], repr(error)))

        for listener, (_, (child, port)) in zip(listeners, open_):
            if listener["kind"] == "server":
                threads.append(threading.Thread(target=driver, args=(listener, child, port), daemon=True))
                threads[-1].start()
        with contract.specification(
                directory, case=case["name"], ports=ports, helper=str(helper), sha256=fixture.sha256(helper),
                work=str(runner.work), trust=str(runner.trust({name: trust[at] for name, at in case["names"].items()}))) as spec, \
                Side([calls, "real", spec], 60, directory) as side:

            def notice(line):
                ended.notice(line)
                if "states" in line and any("disabled" in state for state in line["states"]):
                    raise Failed(f"an endpoint was disabled at the start: {line}")
                if "ready" in line:
                    Stop.sleep(max(0, expires - time.monotonic()))
                    side.go()
            lines = side.read(notice)
        for thread in threads:
            with Stop.waiting():
                thread.join(10)
        if faults or any(thread.is_alive() for thread in threads):
            raise Failed(f"a server was not used as the case says: {faults} {seen} {lines}")
        reached_the_body(listeners, ports, answers, lines)
    except BaseException:
        contract.emptied(runner.work)
        raise
    finally:
        for context, _ in reversed(open_):
            context.__exit__(None, None, None)
        shutil.rmtree(directory)
    for listener in listeners:
        name = listener["name"]
        # Only a server that was told what to send reads a request, and then it must have read every one.
        requests = [exchange for exchange, answer in zip(seen.get(name, []), answers[name]) if answer is not None]
        if not requests:
            continue
        noted = [record for record in lines[-1]["records"] if case["names"][record["endpoint"]] == name]
        if len(requests) != len(noted):
            raise Failed(f"{name}: {len(requests)} requests at the server, {len(noted)} noted")
        for record, (handshake, request) in zip(noted, requests):
            if not handshake.startswith("HANDSHAKE psk=0 resumed=0"):
                raise Failed(f"{name}: no full handshake with the real server: {handshake}")
            same_request(record, request)
            exchanged.append(name)
    return lines, ports


def act(case, double_only):
    real, ports = (None, {listener["name"]: 443 for listener in case["listeners"]}) if double_only \
        else on_real(case, runner, peers)
    with contract.specification(runner.base, case=case["name"], ports=ports) as spec, \
            Side([calls, "double", spec], 30, runner.base) as side:
        return side.read(), real


interface = ROOT / "lib/outbound/fake/framework_outbound_fake.mli"
faults = contract.constructors(interface, "fault")
labels = [name.lower() for name in contract.constructors(ROOT / "lib/outbound/internal/status_record.mli", "reason")]
suite = contract.Suite(
    "Outbound double", calls,
    contract.step_functions(interface) + [fault for fault in faults if fault != "Tls_refuses"]
    + [f"Tls_refuses {label}" for label in labels] + contract.constructors(interface, "lookup")
    + ["a step of an External endpoint"], sys.argv[5:])
if fixture.PENDING_STAND_IN:
    row = next(row for row in suite.table if row["step"] == "Connect_times_out")
    row.update(state="stand-in", counterpart="native helper with a pending socket in place of connect")
runner = fixture.ProbeRunner(calls, helper_build, server_bin, resolve_prefix(prefix), "contract")
with Stop.kept():
    try:
        peers = Peers(runner)
        suite.run(act)
    finally:
        runner.close()
print(len(exchanged), "requests were read by a TLS server and are what the engine noted")
suite.finish(UNCOMPARED)
