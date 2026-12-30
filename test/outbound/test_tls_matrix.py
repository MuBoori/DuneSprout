"""TLS negative matrix through the call engine (outbound-01 Task 10).

Every refusal is made by a peer that differs from a compliant one in a single
property, and every case also shows, from the peer's side, that the call ended
before any request byte was sent. Three kinds of peer are used:

- the owned PQ fixture, for certificate refusals (it reports TLS_FAILED);
- a real `openssl s_server`, for peers that do not offer the profile. Such a
  peer first serves a client that offers what it wants, so it is a working
  server; its own error then names why it aborted the call's handshake;
- crafted_peer.py, for ServerHello values no real peer sends to this client.

RSA and other classical or ML-DSA-44 material exists only in the directory of
its case. Arguments after the fixed four select cases by a part of their name.
"""
import re
import subprocess
import sys

from build_c import resolve_prefix
import fixture
from fixture import OK, PROFILE, call, crafted_peer, errors, rest, results, roomy, s_server, serve, spawned

probe, helper_build, server_bin, prefix = sys.argv[1:5]
cases = fixture.Cases(sys.argv[5:])
case = fixture.fresh(cases, probe, helper_build, server_bin, resolve_prefix(prefix), "matrix")


# Certificates: the owned fixture.

def certificate_refused(runner, directory, expected, crl=None):
    """The call to `directory`'s peer is refused, and the next call, with the
    same trust, to a compliant peer succeeds."""
    material = (runner.root, crl)
    lines, driven = runner.with_servers(
        [(directory, "strict", 1), (runner.serve_dir, "strict", 1)],
        lambda children: (children[0].stdout.readline().decode().strip(), serve(children[1], OK)),
        lambda ports: ([roomy(port=ports[0]), roomy("good", port=ports[1])],
                       [call(method="POST", body="{}"), call(endpoint="good")]),
        manifest=runner.trust({"api": material, "good": material}))
    assert errors(lines) == [expected, "ok"], lines
    # The peer's handshake failed, so it can have read no request.
    assert driven[0] == "TLS_FAILED psk=0" and driven[1][0] == "HANDSHAKE psk=0 resumed=0", driven
    assert len(spawned(lines)) == 2, lines


@case("wrong hostname")
def _(runner):
    certificate_refused(runner, runner.pki.leaf("elsewhere", "root", dns="other.fixture.test"),
                        "tls_refused:wrong_name")


@case("untrusted root, also one with the trusted root's name")
def _(runner):
    runner.pki.root("other")
    runner.pki.root("imposter", cn="root")
    for issuer in ("other", "imposter"):
        certificate_refused(runner, runner.pki.leaf(f"under-{issuer}", issuer), "tls_refused:untrusted_root")


@case("expired leaf")
def _(runner):
    certificate_refused(runner, runner.pki.leaf("expired", "root", expired=True), "tls_refused:untrusted_root")


@case("ML-DSA-65 leaf under an RSA issuer")
def _(runner):
    pki = runner.pki
    pki.intermediate("rsa-inter", "root", algorithm="RSA")
    pki.root("rsa-root", algorithm="RSA")
    for directory in (pki.leaf("under-rsa-inter", "rsa-inter", chain=("rsa-inter",)),
                      pki.leaf("under-rsa-root", "rsa-root")):
        certificate_refused(runner, directory, "tls_refused:rsa_or_classical")


@case("ML-DSA-65 leaf under an ML-DSA-44 issuer")
def _(runner):
    pki = runner.pki
    pki.intermediate("weak-inter", "root", algorithm="ML-DSA-44")
    pki.root("weak-root", algorithm="ML-DSA-44")
    for directory in (pki.leaf("under-weak-inter", "weak-inter", chain=("weak-inter",)),
                      pki.leaf("under-weak-root", "weak-root")):
        certificate_refused(runner, directory, "tls_refused:issuer_algorithm")


@case("revoked leaf with a CRL")
def _(runner):
    directory = runner.pki.leaf("revoked", "root")
    certificate_refused(runner, directory, "tls_refused:revoked",
                        crl=runner.place(runner.pki.crl("root", revoked=("revoked",))))


# Real peers that do not offer the profile.

COMPLIANT = ("-tls1_3", "-groups", "MLKEM768", "-ciphersuites", "TLS_AES_256_GCM_SHA384", "-alpn", "http/1.1")


def finished(child):
    """After all its connections: how many handshakes finished, and the peer's own errors."""
    out, err = rest(child)
    count = re.search(rb"(\d+) server accepts that finished", out)
    assert count, "s_server gave no statistics"
    return int(count[1]), err.decode(errors="replace")


def real_peer(runner, directory, options, offers, own_reason, expected):
    pki = runner.pki
    with s_server(pki, directory, 2 if offers else 1, *options) as (child, port):
        if offers:
            client = subprocess.run([pki.openssl, "s_client", "-connect", f"127.0.0.1:{port}", "-CAfile", "root.pem",
                                     "-verify_return_error", "-brief", *offers], cwd=pki.work, env=pki.env,
                                    input=b"GET / HTTP/1.0\r\n\r\n", capture_output=True, timeout=30)
            assert client.returncode == 0 and b"CONNECTION ESTABLISHED" in client.stderr, client.stderr[-500:]
        lines = runner.run([roomy(port=port)], [call(method="POST", body="{}")])
        served, reported = finished(child)
    assert errors(lines) == [expected], lines
    # Only the client that offered it finished a handshake; the call's never
    # did, so its request was never sent.
    assert served == (1 if offers else 0) and own_reason in reported, (served, reported)


@case("a real peer with the profile completes the handshake (control)")
def _(runner):
    # s_server answers with an HTTP/1.0 page, which the parser refuses: the
    # call got past TLS.
    with s_server(runner.pki, runner.serve_dir, 1, *COMPLIANT) as (child, port):
        lines = runner.run([roomy(port=port)], [call()])
        served, reported = finished(child)
    assert errors(lines) == ["malformed_response"] and (served, reported) == (1, ""), (lines, served, reported)


@case("TLS 1.2-only peer")
def _(runner):
    # An ML-DSA leaf cannot serve TLS 1.2 at all, so the working TLS 1.2
    # server has an RSA leaf.
    rsa = runner.pki.leaf("rsa", "root", algorithm="RSA")
    for directory, offers in ((runner.serve_dir, ()), (rsa, ("-tls1_2",))):
        real_peer(runner, directory, ("-tls1_2",), offers, "unsupported protocol", "tls_refused:version")


@case("RSA leaf")
def _(runner):
    real_peer(runner, runner.pki.leaf("rsa", "root", algorithm="RSA"), COMPLIANT, ("-groups", "MLKEM768"),
              "no suitable signature algorithm", "tls_refused:peer_aborted")


@case("ML-DSA-44 leaf")
def _(runner):
    real_peer(runner, runner.pki.leaf("weak", "root", algorithm="ML-DSA-44"), COMPLIANT, ("-groups", "MLKEM768"),
              "no suitable signature algorithm", "tls_refused:peer_aborted")


@case("X25519-only peer")
def _(runner):
    real_peer(runner, runner.serve_dir, ("-tls1_3", "-groups", "X25519"), ("-groups", "X25519"),
              "no suitable key share", "tls_refused:peer_aborted")


@case("hybrid-only peer")
def _(runner):
    real_peer(runner, runner.serve_dir, ("-tls1_3", "-groups", "X25519MLKEM768"), ("-groups", "X25519MLKEM768"),
              "no suitable key share", "tls_refused:peer_aborted")


@case("wrong-suite peer")
def _(runner):
    suite = ("-ciphersuites", "TLS_AES_128_GCM_SHA256", "-groups", "MLKEM768")
    real_peer(runner, runner.serve_dir, ("-tls1_3", *suite), suite, "no shared cipher", "tls_refused:peer_aborted")


# Crafted ServerHello values.

FATAL_ALERT = re.compile("1503030002" "02" "([0-9a-f]{2})")


def crafted(runner, mode, **changes):
    """The call's error, every byte the peer got after the ClientHello, and the elapsed ms."""
    with crafted_peer(mode) as (child, port):
        lines = runner.run([roomy(port=port, **changes)], [call(method="POST", body="{}")])
        received = rest(child)[0].decode().split()
    assert received[0] == "RECEIVED" and len(spawned(lines)) == 1, (received, lines)
    return errors(lines)[0], received[1], results(lines)[0]["elapsed_ms"]


def crafted_refused(runner, mode, expected):
    error, received, _ = crafted(runner, mode)
    assert error == expected, error
    # One fatal alert and the end of the connection: nothing else was sent.
    assert FATAL_ALERT.fullmatch(received), received


@case("crafted ServerHello: TLS 1.2")
def _(runner):
    crafted_refused(runner, "tls12", "tls_refused:version")


@case("crafted ServerHello: X25519")
def _(runner):
    crafted_refused(runner, "x25519", "tls_refused:group")


@case("crafted ServerHello: TLS_AES_128_GCM_SHA256")
def _(runner):
    crafted_refused(runner, "aes128", "tls_refused:cipher")


@case("crafted ServerHello that selects a PSK is refused before the request")
def _(runner):
    # The client offers no PSK, so OpenSSL itself refuses the extension as
    # unsolicited (alert 110), and the helper has no closer reason for that
    # (amendment E14). One fatal alert and the end: no request byte was sent.
    error, received, _ = crafted(runner, "psk")
    alert = FATAL_ALERT.fullmatch(received)
    assert error == "tls_refused:helper_failed" and alert and int(alert[1], 16) == 110, (error, received)


@case("handshake stall")
def _(runner):
    # The helper's own deadline ends this: the engine's, for a helper that says
    # nothing, is connect_ms + handshake_ms + 1 s, here 21.7 s.
    error, received, elapsed = crafted(runner, "stall", handshake_ms=700)
    assert error == "timeout:handshake" and received == "-", (error, received)
    assert 700 <= elapsed < 15000, elapsed


# Session tickets.

@case("tickets are issued, yet a second call is a fresh handshake")
def _(runner):
    lines, seen = runner.with_servers(
        [(runner.serve_dir, "tickets", 2)], fixture.serve_each(OK, OK),
        lambda ports: ([roomy(port=ports[0])], [call(), call()]))
    assert errors(lines) == ["ok", "ok"], lines
    assert all(result["profile"].startswith(PROFILE) for result in results(lines)), lines
    assert [handshake for handshake, _ in seen] == ["HANDSHAKE psk=0 resumed=0 tickets=2"] * 2, seen
    # Control: the same peer resumes a client that keeps its tickets.
    pki, seen = runner.pki, []
    with fixture.server(server_bin, runner.serve_dir, mode="tickets", connections=2) as (child, port):
        for session in ("-sess_out", "-sess_in"):
            client = subprocess.Popen([pki.openssl, "s_client", "-connect", f"127.0.0.1:{port}", "-CAfile", "root.pem",
                                       "-quiet", "-ign_eof", "-groups", "MLKEM768", "-alpn", "http/1.1", session,
                                       "session.pem"], cwd=pki.work, env=pki.env, stdin=subprocess.PIPE,
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                client.stdin.write(b"GET / HTTP/1.1\r\n\r\n")
                client.stdin.flush()
                seen.append(serve(child, OK)[0])
                client.wait(timeout=30)
            finally:
                client.kill()
                client.stdin.close()
                client.wait(timeout=10)
    assert seen[0] == "HANDSHAKE psk=0 resumed=0 tickets=2" and seen[1].startswith("HANDSHAKE psk=1 resumed=1 "), seen


cases.finish()
print("TLS matrix verified")
