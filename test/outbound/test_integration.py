"""Trust material, helper, proxy, address and HTTP limits through the call engine
(outbound-01 Task 10). Cases that test_client.py already has are not repeated.

Nothing here connects to an address outside this host, also when the address
check is broken: every case with such an address uses a stand-in helper, which
connects to nothing.

Arguments after the fixed four select cases by a part of their name.
"""
import socket
import sys
import threading
import time

from build_c import resolve_prefix
import fixture
from fixture import HOST, OK, call, errors, nothing, results, roomy, says, serve, serve_each, spawned

probe, helper_build, server_bin, prefix = sys.argv[1:5]
cases = fixture.Cases(sys.argv[5:])
case = fixture.fresh(cases, probe, helper_build, server_bin, resolve_prefix(prefix), "integration")
PUBLIC, PUBLIC6 = "93.184.215.14", "2606:4700::1111"


def lookups(lines):
    return next(line["lookups"] for line in lines if "lookups" in line)


# Trust material and the helper (S1, S2, S6).

@case("a root and a CRL replaced on disk after startup change nothing until a restart (S1)")
def _(runner):
    pki = runner.pki
    pki.root("other")
    root, crl = runner.place(pki.work / "root.der"), runner.place(pki.crl("root"))
    revoking = pki.crl("root", revoked=("leaf",)).read_bytes()
    manifest = runner.trust({"by-root": (root, None), "by-crl": (runner.root, crl)})
    called, replaced = runner.base / "called", runner.base / "replaced"

    def replace():
        until = time.monotonic() + 60
        while not called.exists() and time.monotonic() < until:
            time.sleep(0.01)
        # The same files get other content that is itself valid.
        root.write_bytes((pki.work / "other.der").read_bytes())
        crl.write_bytes(revoking)
        replaced.touch()

    def build(ports):
        return ([roomy("by-root", port=ports[0]), roomy("by-crl", port=ports[0])],
                [call(endpoint="by-root"), call(endpoint="by-crl", touch_after=str(called)),
                 call(endpoint="by-root", wait_for=str(replaced)), call(endpoint="by-crl")])
    swap = threading.Thread(target=replace, daemon=True)
    swap.start()
    lines, seen = runner.with_servers([(runner.serve_dir, "strict", 4)], serve_each(OK, OK, OK, OK), build,
                                      manifest=manifest)
    swap.join(10)
    assert errors(lines) == ["ok"] * 4 and len(seen) == 4 and replaced.exists(), lines
    # Control: a new process reads the new content, and both calls are refused.
    lines, _ = runner.with_servers([(runner.serve_dir, "strict", 2)], nothing, lambda ports: (
        build(ports)[0], [call(endpoint="by-root"), call(endpoint="by-crl")]), manifest=manifest)
    assert errors(lines) == ["tls_refused:untrusted_root", "tls_refused:revoked"], lines


@case("a stale and a mis-signed CRL disable only their endpoints (S2)")
def _(runner):
    pki = runner.pki
    pki.root("imposter", cn="root")
    stale, foreign = runner.place(pki.crl("root", stale=True)), runner.place(pki.crl("imposter"))
    lines, _ = runner.with_servers(
        [(runner.serve_dir, "strict", 1)], serve_each(OK),
        lambda ports: ([roomy(name, port=ports[0]) for name in ("stale", "foreign", "good")],
                       [call(endpoint=name) for name in ("stale", "foreign", "good")]),
        manifest=runner.trust({"stale": (runner.root, stale), "foreign": (runner.root, foreign),
                               "good": (runner.root, runner.place(pki.crl("root")))}))
    assert errors(lines) == ["endpoint_disabled:crl_stale", "endpoint_disabled:crl_signature", "ok"], lines
    assert len(spawned(lines)) == 1, lines


@case("a helper whose digest does not match is never run (S6)")
def _(runner):
    # Either the expected digest is another one, or the installed file is: a
    # stand-in that would answer every mode, and says so if it ever runs.
    ran = runner.base / "ran"
    other = runner.bin_dir / "other"
    other.write_text(f"#!/bin/sh\n: > {ran}\necho PROFILE_READY\n")
    other.chmod(0o500)
    built = fixture.sha256(runner.helper)
    for options in (dict(helper_sha256="0" * 64), dict(helper=other, helper_sha256=built)):
        lines = runner.run([roomy(port=1), roomy("second", port=1)], [call(), call(endpoint="second")], **options)
        assert errors(lines) == ["endpoint_disabled:helper_refused"] * 2, lines
        assert not spawned(lines) and lookups(lines) == 0 and not ran.exists(), lines
    # Control: the built helper with its own digest.
    lines, _ = runner.with_servers([(runner.serve_dir, "strict", 1)], serve_each(OK),
                                   lambda ports: ([roomy(port=ports[0])], [call()]), helper_sha256=built)
    assert errors(lines) == ["ok"], lines


@case("proxy variables are ignored (S6)")
def _(runner):
    with socket.socket() as decoy:
        decoy.bind(("127.0.0.1", 0))
        decoy.listen(8)
        decoy.setblocking(False)
        address = "127.0.0.1:%d" % decoy.getsockname()[1]
        planted = {"HTTPS_PROXY": f"http://{address}", "HTTP_PROXY": f"http://{address}",
                   "ALL_PROXY": f"socks5://{address}", "NO_PROXY": "nothing.test"}
        planted.update({name.lower(): value for name, value in planted.items()})
        lines, seen = runner.with_servers([(runner.serve_dir, "strict", 1)], serve_each(OK),
                                          lambda ports: ([roomy(port=ports[0])], [call()]), variables=planted)
        assert errors(lines) == ["ok"] and seen[0][0] == "HANDSHAKE psk=0 resumed=0", (lines, seen)
        # No CONNECT and no absolute target: the request a direct call sends.
        assert seen[0][1].startswith(b"GET /v1/health HTTP/1.1\r\nHost: " + HOST.encode()), seen
        try:
            decoy.accept()[0].close()
            assert False, "the decoy proxy was contacted"
        except BlockingIOError:
            pass
        # Control: the decoy does see a connection.
        with socket.create_connection(decoy.getsockname(), timeout=10):
            decoy.settimeout(10)
            decoy.accept()[0].close()


# Addresses: one external endpoint per row, each with its own host.

def refused(runner, rows, **declaration):
    """Each row (addresses, category) is refused with its category after one
    lookup, and no helper is started for any of them. A stand-in helper takes
    the place of the real one, so a wrong admission never dials the address."""
    names = [f"e{index}" for index in range(len(rows))]
    lines = runner.run([roomy(name, port=1, host=f"{name}.fixture.test", **dict(dict(ranges=None), **declaration))
                        for name in names], [call(endpoint=name) for name in names],
                       resolver={f"{name}.fixture.test": addresses for name, (addresses, _) in zip(names, rows)},
                       helper=runner.fake_helper(f"dials-nothing-{next(runner.counter)}",
                                                 ["echo 'FAILED connect'; exit 1"]))
    got = [(addresses, error) for (addresses, _), error in zip(rows, errors(lines))]
    assert got == [(addresses, f"address_refused:{category}") for addresses, category in rows], got
    assert not spawned(lines) and lookups(lines) == len(rows), lines


@case("every external refused category")
def _(runner):
    table = {"loopback": ["127.0.0.1", "127.255.255.254", "::1"],
             "private": ["10.0.0.1", "172.16.0.1", "172.31.255.255", "192.168.1.1"],
             "link_local": ["169.254.1.1", "fe80::1"],
             "cgnat": ["100.64.0.1", "100.127.255.255"],
             "metadata": ["169.254.169.254", "100.100.100.200", "fd00:ec2::254"],
             "multicast": ["224.0.0.1", "239.255.255.255", "ff02::1"],
             "reserved": ["240.0.0.1", "255.255.255.255", "192.0.0.1", "100::1", "fec0::1"],
             "unspecified": ["0.0.0.0", "0.1.2.3", "::"],
             "documentation": ["192.0.2.1", "198.51.100.1", "203.0.113.1", "2001:db8::1"],
             "benchmarking": ["198.18.0.1", "198.19.255.255", "2001:2::1"],
             "unique_local": ["fc00::1", "fd12:3456::1"]}
    refused(runner, [([address], category) for category, addresses in table.items() for address in addresses])


@case("IPv4 embedded in IPv6: mapped, NAT64, 6to4 and compatible")
def _(runner):
    refused(runner, [([address], category) for address, category in (
        ("::ffff:7f00:1", "loopback"), ("::ffff:a00:1", "private"), ("::ffff:a9fe:a9fe", "metadata"),
        ("64:ff9b::7f00:1", "loopback"), ("64:ff9b::a00:1", "private"), ("64:ff9b::a9fe:a9fe", "metadata"),
        ("2002:7f00:1::", "loopback"), ("2002:c0a8:101::1", "private"), ("2002:a9fe:a9fe::1", "metadata"),
        ("2002:5db8:d70e::1", "reserved"), ("::7f00:1", "reserved"), ("::a9fe:a9fe", "metadata"),
        ("64:ff9b:1::1", "reserved"))])


@case("an answer that mixes public and refused addresses is refused whole")
def _(runner):
    refused(runner, [([PUBLIC, "10.0.0.1"], "private"), (["10.0.0.1", PUBLIC], "private"),
                     ([PUBLIC, PUBLIC6, "::1"], "loopback"), ([PUBLIC6, "::ffff:c0a8:1"], "private"),
                     ([PUBLIC, "169.254.169.254", PUBLIC6], "metadata")])
    # Control: public addresses alone are admitted, and the helper is given
    # the first of them. The stand-in connects to nothing.
    fake = runner.fake_helper("public", [f'[ "$1" = {address} ] || exit 1; {says(OK)}'
                                         for address in (PUBLIC, PUBLIC6)])
    lines = runner.run([roomy("four", port=1, ranges=None), roomy("six", port=2, ranges=None, host="six.fixture.test")],
                       [call(endpoint="four"), call(endpoint="six")], helper=fake,
                       resolver={HOST: [PUBLIC, PUBLIC6], "six.fixture.test": [PUBLIC6, PUBLIC]})
    assert errors(lines) == ["ok", "ok"] and len(spawned(lines)) == 2, lines


@case("an internal endpoint reaches its declared ranges only")
def _(runner):
    refused(runner, [(["10.0.0.1"], "outside_declared_range"), ([PUBLIC], "outside_declared_range"),
                     (["::1"], "outside_declared_range"), (["127.0.0.1", "10.0.0.1"], "outside_declared_range"),
                     (["::ffff:a00:1"], "outside_declared_range"), (["0.0.0.0"], "unspecified")],
            ranges=["127.0.0.0/8"])
    refused(runner, [(["127.0.0.1"], "outside_declared_range"), (["169.254.169.254"], "metadata"),
                     (["::ffff:a9fe:a9fe"], "metadata")], ranges=["169.254.0.0/16"])
    # In range, also in the mapped form, which is dialled as IPv4.
    lines, _ = runner.with_servers(
        [(runner.serve_dir, "strict", 2)], serve_each(OK, OK),
        lambda ports: ([roomy(port=ports[0]), roomy("mapped", port=ports[0], host="mapped.fixture.test")],
                       [call(), call(endpoint="mapped")]),
        resolver={HOST: ["127.0.0.1"], "mapped.fixture.test": ["::ffff:7f00:1"]})
    # The fixture's certificate names HOST only, so the second call shows
    # that the connection was made.
    assert errors(lines) == ["ok", "tls_refused:wrong_name"] and len(spawned(lines)) == 2, lines


@case("the system resolver and the production client reach localhost")
def _(runner):
    directory = runner.pki.leaf("localhost", "root", dns="localhost")

    def drive(children):
        return children[0].stdout.readline().decode().strip(), *serve(children[0], OK)

    def declared(port, ranges):
        return [roomy(host="localhost", port=port, ranges=ranges)]
    lines, (peer, handshake, request) = runner.with_servers(
        [(directory, "dual", 1)], drive,
        lambda ports: (declared(ports[0], ["127.0.0.0/8", "::1/128"]), [call()]), resolver_mode="system")
    assert errors(lines) == ["ok"] and results(lines)[0]["body"] == "ok", lines
    assert peer in ("PEER 127.0.0.1", "PEER ::1") and handshake == "HANDSHAKE psk=0 resumed=0", (peer, handshake)
    assert request.startswith(b"GET /v1/health HTTP/1.1\r\nHost: localhost:"), request
    # The production client has no observer: the static resolver was not used.
    assert not any("lookups" in line for line in lines), lines
    print("   ", peer, flush=True)
    # The same lookup is judged by the endpoint's ranges.
    lines = runner.run(declared(1, ["10.0.0.0/8"]), [call()], resolver_mode="system")
    assert errors(lines) == ["address_refused:outside_declared_range"], lines


# HTTP limits.

@case("too many response headers")
def _(runner):
    def response(count):
        return (b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n"
                + b"".join(b"X-H%d: v\r\n" % index for index in range(count - 1)) + b"\r\nok")
    lines, _ = runner.with_servers([(runner.serve_dir, "strict", 2)], serve_each(response(8), response(9)),
                                   lambda ports: ([roomy(port=ports[0], max_headers=8)], [call(), call()]))
    assert errors(lines) == ["ok", "response_too_large"], lines


@case("a chunked body over the limit")
def _(runner):
    def response(last):
        return (b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n10\r\n" + b"c" * 16
                + b"\r\n%x\r\n" % last + b"d" * last + b"\r\n0\r\n\r\n")
    lines, _ = runner.with_servers([(runner.serve_dir, "strict", 2)], serve_each(response(16), response(17)),
                                   lambda ports: ([roomy(port=ports[0], max_body=32)], [call(), call()]))
    assert errors(lines) == ["ok", "response_too_large"], lines


@case("malformed chunked bodies")
def _(runner):
    chunked = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n"
    bad = [b"zz\r\nok\r\n0\r\n\r\n", b"-2\r\nok\r\n0\r\n\r\n", b"0x2\r\nok\r\n0\r\n\r\n", b"\r\nok\r\n0\r\n\r\n",
           b"\r\n\r\n",                       # an empty size is not a last chunk
           b"2\r\nok0\r\n\r\n",               # no CRLF after the data
           b"2\nok\r\n0\r\n\r\n", b"2\r\nokX\r\n0\r\n\r\n", b"3\r\nok\r\n0\r\n\r\n",
           b"ffffffffffffffffff\r\nok\r\n0\r\n\r\n",
           b"2\r\nok\r\n",                    # the last chunk is missing
           b"2\r\nok\r\n0\r\n\r\nX"]          # a byte after the end
    responses = [chunked + body for body in bad] + [
        chunked.replace(b"\r\n\r\n", b"\r\nContent-Length: 2\r\n\r\n") + b"2\r\nok\r\n0\r\n\r\n",
        chunked + b"2\r\nok\r\n0\r\n\r\n"]    # the control
    lines, seen = runner.with_servers(
        [(runner.serve_dir, "strict", len(responses))], serve_each(*responses),
        lambda ports: ([roomy(port=ports[0])], [call() for _ in responses]))
    assert errors(lines) == ["malformed_response"] * (len(responses) - 1) + ["ok"], \
        list(zip(responses, errors(lines)))
    assert len(seen) == len(responses), seen


def before_any_spawn(runner, expected, requests):
    """Each request is refused before a lookup or a helper; the control, an
    ordinary request to the same endpoint, is sent."""
    lines, seen = runner.with_servers(
        [(runner.serve_dir, "strict", 1)], serve_each(OK),
        lambda ports: ([roomy(port=ports[0])],
                       [call(**request) for request in requests] + [call(headers=[["plain", "x-trace", "t"]])]))
    got = errors(lines)
    assert got == [expected] * len(requests) + ["ok"], list(zip(requests, got))
    assert len(spawned(lines)) == 1 and lookups(lines) == 1 and len(seen) == 1, lines


@case("CR and LF in a request")
def _(runner):
    before_any_spawn(runner, "header_refused", [
        *(dict(headers=[["plain", "x-t", value]]) for value in ("a\r\nx-evil: 1", "a\nb", "a\rb", "\r\n\r\nGET / ")),
        *(dict(headers=[["plain", name, "v"]]) for name in ("x\r\ny", "x-a: 1\r\nx-b", "x\n")),
        dict(idempotency_key="k\r\nx-evil: 1")])
    before_any_spawn(runner, "path_refused",
                     [dict(path=path) for path in ("a\r\nb", "a HTTP/1.1\r\nx: y", "a\n", "a%0d%0ab", "a%0A")])


@case("Host and hop-by-hop overrides")
def _(runner):
    names = ["Host", "host", "HOST", "Connection", "Keep-Alive", "Transfer-Encoding", "TE", "Trailer", "Upgrade",
             "Proxy-Authorization", "Proxy-Connection", "Proxy-Anything", "Content-Length", "Content_Length"]
    before_any_spawn(runner, "header_refused", [dict(headers=[[kind, name, "x"]]) for name in names
                                                for kind in ("plain", "secret")])


@case("path traversal and encoded separators")
def _(runner):
    before_any_spawn(runner, "path_refused", [dict(path=path) for path in (
        "..", "../admin", "a/../../admin", "./a", "%2e%2e/admin", "%2E./admin", "a%2fb", "a%2Fb", "a%5cb", "a%5Cb",
        "a\\b", "%252e%252e/admin", "a%252fb", "a%00", "/admin", "a//b", "..;/admin", "a?b=1", "a#b")])


cases.finish()
print("address, HTTP and trust integration verified")
