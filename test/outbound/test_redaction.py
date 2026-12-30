"""Redaction sentinel (outbound-01 Task 10).

One random sentinel is the secret in every call: an `authorization` value, the
value of a header the endpoint declares as a credential, a cookie, and part of
each request body. The calls produce every error code the engine can return on
this host; CODES, read from the sources, is the full list, so a new code fails
this test until a call produces it or UNREACHABLE says why none can. Hostile
peers also echo the sentinel in what they answer.

The sentinel must not appear in the probe's stdout or stderr (results, error
codes, the captured scoped log), in a peer's stderr, in a helper's arguments or
environment, or in what the demo's discovery and outbound commands print. It
must appear, once per kind, in what the peer received: that control shows that
it was really sent.

Arguments after the fixed five select cases by a part of their name. The
sentinel is masked in every failure.
"""
import contextlib
import base64
import io
import json
from pathlib import Path
import re
import secrets
import shutil
import socket
import subprocess
import sys

from build_c import resolve_prefix
import fixture
from fixture import HOST, OK, STATUS, call, crafted_peer, errors, redirect, rest, roomy, s_server, serve, spawned

probe, helper_build, server_bin, prefix = sys.argv[1:5]
demo = Path(sys.argv[5]).resolve()
SENTINEL = "outboundsentinel" + secrets.token_hex(12)
cases = fixture.Cases(sys.argv[6:], secret=SENTINEL)
fresh = fixture.fresh(cases, probe, helper_build, server_bin, resolve_prefix(prefix), "redaction")
KINDS = {kind: f"{SENTINEL}-{kind}" for kind in ("authorization", "credential", "cookie", "body")}
HEADERS = [["secret", "authorization", "Bearer " + KINDS["authorization"]],
           ["secret", "x-api-key", KINDS["credential"]], ["secret", "cookie", "session=" + KINDS["cookie"]]]
SOURCES = Path(fixture.ROOT) / "lib/outbound/internal"
observed = set()


# The current Error.code list.

def labels(file, start, pattern=r'-> "(\w+)"'):
    text = (SOURCES / file).read_text()
    begin = text.index(start)
    found = re.findall(pattern, text[begin:text.index("\n\n", begin)])
    assert found, (file, start)
    return found


def codes():
    prefixed = {"endpoint_disabled": labels("error.ml", "let disabled_label"),
                "timeout": labels("error.ml", "let phase_label"),
                "redirect_refused": labels("error.ml", "let redirect_label"),
                "address_refused": labels("address.ml", "let category_label"),
                "tls_refused": labels("status_record.ml", "let labels", r', "(\w+)"'),
                "retry_exhausted": []}
    text = (SOURCES / "error.ml").read_text()
    text = text[text.index("let rec code"):] + "\n\n"
    assert sorted(re.findall(r'"(\w+):"', text)) == sorted(prefixed), "a code family is not covered here"
    return set(re.findall(r'-> "(\w+)"', text)) | {f"{family}:{label}" for family, members in prefixed.items()
                                                   for label in members}


CODES = codes()
UNREACHABLE = {
    # Client.status_result reports these two helper refusals as
    # endpoint_disabled:root_validity and endpoint_disabled:crl_stale.
    "tls_refused:root_validity": "reported as endpoint_disabled:root_validity",
    "tls_refused:crl_stale": "reported as endpoint_disabled:crl_stale"}


# Calls that carry the sentinel, and the scan of everything they print.

def aligned(offset):
    """The base64 characters the sentinel alone fixes when it starts `offset`
    bytes into a group of three."""
    data = b"\0" * offset + SENTINEL.encode()
    return base64.b64encode(data).decode()[-(-offset * 8 // 6):len(data) * 8 // 6]


BASE64 = [aligned(offset) for offset in range(3)]
HEX = SENTINEL.encode().hex()
PERCENT = "".join(f"%{byte:02x}" for byte in SENTINEL.encode())


def leaked(text):
    """The form in which the sentinel is in `text`, if it is."""
    text = text if isinstance(text, str) else text.decode(errors="replace")
    return ("plain" if SENTINEL in text else "hex" if HEX in text.lower()
            else "percent" if PERCENT in text.lower()
            else "base64" if any(form in text for form in BASE64) else None)


# Control: the scan sees every form it names, at each base64 alignment. The
# sentinel's own base64 holds no + or /, so both alphabets write it alike.
for planted, form in [(SENTINEL, "plain"), (HEX.upper(), "hex"), (PERCENT.upper(), "percent")] + [
        (base64.b64encode(b"x" * offset + SENTINEL.encode() + b"yz"), "base64") for offset in range(3)]:
    assert leaked(planted) == form, form
assert leaked(HEX[:-2]) is None


def clean(*texts):
    for text in texts:
        form = leaked(text)
        assert form is None, f"the sentinel is in an output ({form})"


def case(name):
    """A fresh runner whose every output is scanned, and whose peers' stderr
    is kept and scanned when the case ends."""
    def register(function):
        def body(runner):
            runner.observe = clean
            path = runner.base / "peer-stderr"
            with path.open("wb") as runner.server_stderr:
                function(runner)
            clean(path.read_bytes())
        fresh(name)(body)
    return register


def secret_call(method="POST", **fields):
    body = f'{{"token": "{KINDS["body"]}"}}' if method == "POST" else ""
    return call(**dict(dict(method=method, headers=HEADERS, body=body), **fields))


def target(name="api", **changes):
    return roomy(name, **dict(dict(credentials=["x-api-key"]), **changes))


def noted(lines, expected):
    """The calls ended with `expected`, and the captured log has the three
    records of each call and no other text."""
    assert errors(lines) == expected, errors(lines)
    observed.update(error for error in expected if error != "ok")
    log = next(line for line in lines if "log" in line)
    events = [record["event"] for record in log["log"]]
    assert log["dropped"] == 0 and len(events) == 3 * len(expected) and set(events) <= {
        "started", "application", "returned", "failed"}, log
    return lines


def run(runner, endpoints, calls, expected, **options):
    return noted(runner.run(endpoints, calls, log=True, **options), expected)


def serving(runner, directory, steps, endpoints, calls, expected, mode="strict", received=None, **options):
    """`steps` are (response, options) for the connections in turn; the
    requests are kept in `received`."""
    received = [] if received is None else received

    def drive(children):
        for response, *how in steps:
            handshake, request = serve(children[0], response, **(how[0] if how else {}))
            if request:
                received.append(request)
    lines, _ = runner.with_servers([(directory, mode, max(len(steps), 1))], drive,
                                   lambda ports: (endpoints(ports[0]), calls), log=True, **options)
    noted(lines, expected)
    return received


def carries_all(request):
    return all(secret.encode() in request for secret in KINDS.values())


@case("control: every kind of secret reaches the peer of a same-origin call")
def _(runner):
    received = serving(runner, runner.serve_dir, [(OK,), (redirect("/v1/next", 307),), (OK,)],
                       lambda port: [target(port=port, max_hops=1)], [secret_call(), secret_call()], ["ok", "ok"])
    assert len(received) == 3, len(received)
    for request in received:
        head, _, body = request.partition(b"\r\n\r\n")
        lines = head.decode().split("\r\n")
        assert "authorization: Bearer " + KINDS["authorization"] in lines, "authorization"
        assert "x-api-key: " + KINDS["credential"] in lines and "cookie: session=" + KINDS["cookie"] in lines, "headers"
        assert KINDS["body"].encode() in body, "body"


@case("control: the scan finds a sentinel, and a failure masks it")
def _(runner):
    try:
        runner.observe(f"x{SENTINEL}y", "")
    except AssertionError as error:
        assert SENTINEL not in str(error), "the scan itself prints the sentinel"
    else:
        assert False, "the scan missed the sentinel"
    inner = fixture.Cases(secret=SENTINEL)
    printed = io.StringIO()
    with contextlib.redirect_stdout(printed):
        @inner("fails")
        def _():
            raise AssertionError({"error": SENTINEL})
    assert inner.failures == ["fails"] and "<masked>" in printed.getvalue(), "not masked"
    clean(printed.getvalue())


@case("refused requests, scopes and slots")
def _(runner):
    refused = [("endpoint_unknown", dict(unregistered=True)), ("method_not_allowed", dict(method="DELETE")),
               ("path_refused", dict(path=f"../{SENTINEL}")),
               ("header_refused", dict(headers=[["plain", "x-api-key", KINDS["credential"]]])),
               ("header_refused", dict(headers=[["plain", "x-note", f"{SENTINEL}\r\nx: y"]])),
               ("header_refused", dict(idempotency_key=f"{SENTINEL} ")),
               ("body_too_large", dict(body=SENTINEL * 100)), ("cancelled", dict(close_first=True))]
    lines = run(runner, [target(port=1)], [secret_call(**fields) for _, fields in refused],
                [expected for expected, _ in refused])
    assert not spawned(lines), "a refused request started a helper"
    run(runner, [target(port=1), target("other", port=1)],
        [secret_call(), secret_call(grant=dict(endpoints=["other"], expires_in_ms=600000))],
        ["grant_required", "grant_refused"], environment="production")
    # Two calls at once for one slot; the peer holds its answer back.
    lines, _ = runner.with_servers(
        [(runner.serve_dir, "strict", 1)], fixture.serve_each(OK, pieces=2, delay_ms=1500),
        lambda ports: ([target(port=ports[0], max_concurrent=1)], [secret_call(), secret_call()]),
        log=True, parallel=True)
    assert sorted(errors(lines)) == ["ok", "overloaded"], errors(lines)
    observed.add("overloaded")


@case("disabled endpoints")
def _(runner):
    pki, place = runner.pki, runner.place
    pki.root("rsa", algorithm="RSA")
    pki.root("imposter", cn="root")
    # A root whose own name holds the sentinel, and files that do.
    pki.root("named", cn=SENTINEL)
    pki.dated_root("expired", "20200101000000Z", "20210101000000Z")
    der = lambda name: place(pki.work / f"{name}.der")  # noqa: E731
    missing = runner.material / f"{SENTINEL}.der"
    material = {"root_unreadable": (missing, None), "root_algorithm": (der("rsa"), None),
                "root_invalid": (der("leaf"), None), "root_validity": (der("expired"), None),
                "crl_unreadable": (runner.root, missing), "crl_algorithm": (runner.root, der("leaf")),
                "crl_signature": (der("named"), place(pki.crl("imposter"))),
                "crl_stale": (runner.root, place(pki.crl("root", stale=True)))}
    names = {reason: reason.replace("_", "-") for reason in (*material, "not_configured")}
    lines = run(runner, [target(name, port=1) for name in names.values()],
                [secret_call(endpoint=name) for name in names.values()],
                [f"endpoint_disabled:{reason}" for reason in names],
                manifest=runner.trust({names[reason]: files for reason, files in material.items()}))
    assert not spawned(lines), "a disabled endpoint started a helper"
    garbled = runner.material / "garbled.txt"
    garbled.write_text(f"framework.outbound.trust.v1\nendpoint=api root={SENTINEL} crl=-\n")
    garbled.chmod(0o600)
    unavailable = runner.bin_dir / "unavailable"
    unavailable.write_text(f"#!/bin/sh\necho PROFILE_UNAVAILABLE {SENTINEL}; echo {SENTINEL} >&2; exit 1\n")
    unavailable.chmod(0o500)
    for reason, options in (("trust_manifest_invalid", dict(manifest=garbled)),
                            ("profile_unavailable", dict(helper=unavailable)),
                            ("helper_refused", dict(helper_sha256="0" * 64))):
        run(runner, [target(port=1)], [secret_call()], [f"endpoint_disabled:{reason}"], **options)


@case("lookups and addresses")
def _(runner):
    addresses = dict(loopback="127.0.0.1", private="10.0.0.1", link_local="169.254.1.1", cgnat="100.64.0.1",
                     metadata="169.254.169.254", multicast="224.0.0.1", reserved="240.0.0.1", unspecified="0.0.0.0",
                     documentation="192.0.2.1", benchmarking="198.18.0.1", unique_local="fd12::1")
    names = {category: category.replace("_", "-") for category in addresses}
    hosts = {f"{name}.fixture.test": [addresses[category]] for category, name in names.items()}
    endpoints = [target(name, port=1, host=f"{name}.fixture.test", ranges=None) for name in names.values()]
    lines = run(runner, endpoints + [target("inside", port=1), target("slow", port=1, host="slow.fixture.test",
                                                                      resolve_ms=300),
                                     target("unknown", port=1, host="unknown.fixture.test")],
                [secret_call(endpoint=name) for name in (*names.values(), "inside", "slow", "unknown")],
                [f"address_refused:{category}" for category in names]
                + ["address_refused:outside_declared_range", "timeout:resolve", "resolve_failed"],
                resolver={**hosts, HOST: ["10.0.0.1"], "slow.fixture.test": ["127.0.0.1"]},
                slow_lookup_ms={"slow.fixture.test": 1500},
                # A wrong admission must not dial these addresses.
                helper=runner.fake_helper("dials-nothing", ["echo 'FAILED connect'; exit 1"]))
    assert not spawned(lines), "a refused address started a helper"


@case("TLS refusals by certificate and ALPN")
def _(runner):
    pki = runner.pki
    pki.root("other")
    pki.intermediate("rsa-inter", "root", algorithm="RSA")
    pki.intermediate("weak-inter", "root", algorithm="ML-DSA-44")
    pki.leaf("revoked", "root")
    crl = runner.place(pki.crl("root", revoked=("revoked",)))
    for directory, expected, mode, material in (
            (pki.leaf("elsewhere", "root", dns="other.fixture.test"), "wrong_name", "strict", None),
            (pki.leaf("foreign", "other"), "untrusted_root", "strict", None),
            (pki.leaf("under-rsa", "rsa-inter", chain=("rsa-inter",)), "rsa_or_classical", "strict", None),
            (pki.leaf("under-weak", "weak-inter", chain=("weak-inter",)), "issuer_algorithm", "strict", None),
            (pki.work / "serve-revoked", "revoked", "strict", crl), (runner.serve_dir, "alpn", "noalpn", None)):
        received = serving(runner, directory, [(OK,)], lambda port: [target(port=port)], [secret_call()],
                           [f"tls_refused:{expected}"], mode=mode,
                           manifest=runner.trust({"api": (runner.root, material)}))
        assert not received, (expected, "a request reached a refused peer")


@case("TLS refusals by handshake values, and a stalled handshake")
def _(runner):
    for mode, expected in (("tls12", "tls_refused:version"), ("x25519", "tls_refused:group"),
                           ("aes128", "tls_refused:cipher"), ("psk", "tls_refused:helper_failed"),
                           ("stall", "timeout:handshake")):
        with crafted_peer(mode) as (child, port):
            run(runner, [target(port=port, handshake_ms=700 if mode == "stall" else 20000)], [secret_call()], [expected])
            received, complaints = rest(child)
        clean(received, complaints)
    with s_server(runner.pki, runner.serve_dir, 1, "-tls1_3", "-groups", "X25519") as (child, port):
        run(runner, [target(port=port)], [secret_call()], ["tls_refused:peer_aborted"])
        clean(*rest(child))


@case("what a stand-in helper reports or does")
def _(runner):
    # Codes the real helper gives only for a peer or a failure that cannot be
    # made here; the engine's side of each is the same. A helper that breaks
    # after it took the request also echoes that request.
    hang = "exec /bin/sleep 60"
    echoes = f"echo '{STATUS}'; /bin/cat; echo '{SENTINEL}' >&2"
    table = [("echo 'REFUSED resumption'; exit 1", "tls_refused:resumption"),
             ("echo 'REFUSED early_data'; exit 1", "tls_refused:early_data"),
             ("echo 'TIMEOUT connect'; exit 1", "timeout:connect"),
             (f"echo 'REFUSED {SENTINEL}'; {hang}", "helper_broken"),
             (f"echo '{SENTINEL}'; {hang}", "helper_broken"),
             (f"{echoes}; exit 7", "malformed_response")]
    lines = run(runner, [target(f"e{port}", port=port) for port in range(1, len(table) + 1)],
                [secret_call("GET", endpoint=f"e{port}") for port in range(1, len(table) + 1)],
                [expected for _, expected in table],
                helper=runner.fake_helper("reports", [script for script, _ in table]))
    assert len(spawned(lines)) == len(table), lines


@case("a helper's arguments and environment")
def _(runner):
    seen, given = runner.base / "seen", runner.base / "given"
    fake = runner.fake_helper("records", [
        f"echo \"$0 $*\" > {seen}; /usr/bin/env >> {seen}; echo '{STATUS}'; /bin/cat > {given}; "
        "printf 'HTTP/1.1 200 OK\\r\\nContent-Length: 2\\r\\n\\r\\nok'"])
    run(runner, [target(port=1)], [secret_call()], ["ok"], helper=fake)
    assert HOST in seen.read_text() and "LC_ALL=C" in seen.read_text(), "nothing was recorded"
    clean(seen.read_bytes())
    # Control: the request, with every secret, came through the pipe.
    assert carries_all(given.read_bytes()), "the helper did not get the request"


@case("connections, deadlines and responses that echo the secrets")
def _(runner):
    with socket.socket() as closed:
        closed.bind(("127.0.0.1", 0))
        dead = closed.getsockname()[1]
    run(runner, [target(port=dead), target("again", port=dead, attempts=2, retry_statuses=[])],
        [secret_call(), secret_call("GET", endpoint="again")], ["connect_failed", "retry_exhausted:connect_failed"])
    keyed = dict(idempotency_key="k-1")
    all_kinds = " ".join(KINDS.values()).encode()
    big = b"HTTP/1.1 200 OK\r\nX-Echo: " + all_kinds + b"\r\nContent-Length: 99999999\r\n\r\n" + all_kinds
    bad = b"HTTP/1.1 200 " + all_kinds + b"\r\nContent-Length: " + all_kinds + b"\r\n\r\n" + all_kinds
    late = b"HTTP/1.1 200 OK\r\nContent-Length: 4000\r\nX-Echo: " + all_kinds + b"\r\n\r\n" + all_kinds * 4
    paused, dripped = dict(pieces=2, delay_ms=4000), dict(pieces=40, delay_ms=400)
    # (response, options, declaration, request, expected)
    table = [(big, {}, {}, keyed, "response_too_large"), (bad, {}, {}, keyed, "malformed_response"),
             (late, paused, dict(idle_ms=700), keyed, "timeout:idle"),
             (late, dripped, dict(resolve_ms=6000, connect_ms=6000, handshake_ms=6000, total_ms=6000), keyed,
              "timeout:total"),
             (bad, {}, {}, {}, "outcome_unknown"),
             (redirect(f"/v1/{SENTINEL}"), {}, {}, {}, "redirect_refused:not_allowed"),
             (redirect(f"https://{SENTINEL}.test/?t={SENTINEL}"), {}, dict(max_hops=1), {},
              "redirect_refused:undeclared_target"),
             (redirect(f"/v1/{SENTINEL}", 300), {}, dict(max_hops=1), {}, "redirect_refused:bad_status")]
    for response, how, declaration, fields, expected in table:
        received = serving(runner, runner.serve_dir, [(response, how)],
                           lambda port: [target(port=port, **declaration)], [secret_call(**fields)], [expected])
        assert len(received) == 1 and carries_all(received[0]), (expected, "the secrets were not sent")
    received = serving(runner, runner.serve_dir, [(redirect(f"/v1/{SENTINEL}", 307),)] * 2,
                       lambda port: [target(port=port, max_hops=1)], [secret_call()], ["redirect_refused:hop_limit"])
    assert len(received) == 2 and all(map(carries_all, received)), "the secrets were not sent on the hop"


@case("the demo's discovery and outbound commands")
def _(runner):
    # These commands make no call with a secret, so the sentinel is planted in
    # what they read: the setting values, every path, the root's own name and
    # a database password.
    named = runner.private(SENTINEL)
    for part in ("helper", "work"):
        (named / part).mkdir(mode=0o700)
    helper = named / "helper/helper"
    shutil.copyfile(helper_build, helper)
    helper.chmod(0o500)
    runner.pki.root("named", cn=SENTINEL)
    root, manifest = named / "root.der", named / "trust.txt"
    root.write_bytes((runner.pki.work / "named.der").read_bytes())
    manifest.write_text(f"framework.outbound.trust.v1\nendpoint=status-local root={root} crl=-\n"
                        f"endpoint=status-other root={named}/missing.der crl=-\n")
    for path in (root, manifest):
        path.chmod(0o600)
    environment = {**fixture.BACKEND, "PATH": "/usr/bin:/bin", "LC_ALL": "C", "FRAMEWORK_ENV": "development",
                   "FRAMEWORK_DATABASE_URL": f"postgresql://app:{SENTINEL}@localhost/none",
                   "FRAMEWORK_OUTBOUND_HELPER": str(helper), "FRAMEWORK_OUTBOUND_WORK_DIRECTORY": str(named / "work"),
                   "FRAMEWORK_OUTBOUND_TRUST_FILE": str(manifest)}

    def ran(*arguments, status=0, **settings):
        result = subprocess.run([demo, *arguments], capture_output=True, timeout=60, stdin=subprocess.DEVNULL,
                                env=dict(environment, **settings), cwd=runner.base)
        clean(result.stdout, result.stderr)
        assert result.returncode == status, (arguments[0], result.returncode)
        return result.stdout
    for command in ("inspect", "capabilities"):
        assert b"status-local" in ran(command, "--json"), command
        assert ran(command), command
    # Control: status read the planted files.
    states = json.loads(ran("outbound:status", "--json"))["data"]
    assert json.dumps(states).count(fixture.sha256(root)) == 1 and "root_unreadable" in json.dumps(states), states
    assert ran("outbound:status"), "no text status"
    rows = json.loads(ran("outbound:check", "--outbound", "status-local", "--json", status=1))["data"]["calls"]
    assert rows == [{"endpoint": "status-local", "result": "address_refused:loopback"}], rows
    ran("outbound:check", "--outbound", SENTINEL, "--json", status=2)
    ran("outbound:status", "--json", status=2, FRAMEWORK_OUTBOUND_TRUST_FILE=SENTINEL)


cases.finish()
if not cases.selected:
    # retry_exhausted carries another code; one is enough for the family.
    produced = {code for code in observed if not code.startswith("retry_exhausted:")}
    assert produced == CODES - set(UNREACHABLE) and len(produced) < len(observed), \
        ("missing", sorted(CODES - set(UNREACHABLE) - produced), "unlisted", sorted(produced - CODES))
    print(f"{len(produced)} error codes and retry_exhausted produced;",
          "; ".join(f"{code} is {why}" for code, why in UNREACHABLE.items()))
print("redaction verified")
