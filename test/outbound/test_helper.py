"""The native helper's fixed modes, material checks and core TLS refusals."""
import fcntl
import os
from pathlib import Path
import re
import resource
import select
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

from build_c import resolve_prefix
import fixture

helper_bin, server_bin, prefix, variant_bin, vectors_file = sys.argv[1:6]
# Same prefix logic as the compile step in build_c.py.
openssl = resolve_prefix(prefix)
PROFILE = ("PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 ")
RESPONSE = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
REQUEST = b"GET /v1/health HTTP/1.1\r\nHost: api.fixture.test\r\nConnection: close\r\n\r\n"
failures = []


def case(name):
    def register(function):
        try:
            function()
            print("PASS", name, flush=True)
        except AssertionError as error:
            failures.append(name)
            print("FAIL", name, error, flush=True)
    return register


def run(*args, **kwargs):
    """Run the helper; it never writes to stderr (no peer data, no diagnostics)."""
    result = fixture.helper(*args, **kwargs)
    assert result.stderr == b"", ("stderr", args[:2], len(result.stderr))
    return result


def fixture_line(child, seconds=10):
    """The fixture's next report line, or "" if it has none (a helper that never connected)."""
    got = []
    reader = threading.Thread(target=lambda: got.append(child.stdout.readline().decode().strip()), daemon=True)
    reader.start()
    reader.join(seconds)
    return got[0] if got else ""


def connect_args(port, host=fixture.HOST, handshake_ms=3000, total_ms=10000, address="127.0.0.1", connect_ms=2000):
    return [address, str(port), host, "http/1.1", str(connect_ms), str(handshake_ms), str(total_ms), "65536", "1048576"]


pki = fixture.Pki(openssl)
root = pki.root("root")
other = pki.root("other")
pki.root("imposter", cn="root")
pki.root("rsa-root", algorithm="RSA")
pki.root("weak-root", algorithm="ML-DSA-44")
leaf_dir = pki.leaf("leaf", "root")
revoked_dir = pki.leaf("revoked", "root")
# E6: a differently named intermediate and a same-subject intermediate (CN=root,
# its own key, signed by root: a legitimate self-issued rollover CA).
pki.intermediate("inter", "root")
inter_dir = pki.leaf("leaf-inter", "inter", chain=("inter",))
pki.intermediate("samename", "root", cn="root")
samename_dir = pki.leaf("leaf-samename", "samename", chain=("samename",))
expired_root = pki.dated_root("expired-root", "20200101000000Z", "20210101000000Z")
future_root = pki.dated_root("future-root", "20990101000000Z", "21000101000000Z")


@case("self-check")
def _():
    result = run(helper_bin, "--self-check")
    assert result.returncode == 0 and result.stdout == b"PROFILE_READY\n", result.stdout


@case("self-check fails closed without ML-KEM-768 (test variant)")
def _():
    result = run(variant_bin, "--self-check")
    assert result.returncode == 1 and result.stdout == b"PROFILE_UNAVAILABLE\n", result.stdout


@case("fixed command line")
def _():
    for args in ((), ("--self-check", "x"), ("--check-material", "x"), ("--help",),
                 tuple(connect_args(443)[:-1]), tuple(connect_args(443, host="API.fixture.test")),
                 tuple(connect_args(443, host="10.0.0.1")),
                 tuple(a if a != "http/1.1" else "h2" for a in connect_args(443)),
                 tuple(a if a != "65536" else "0" for a in connect_args(443)),
                 tuple(a if a != "1048576" else "070" for a in connect_args(443)),
                 # E6 (M-3): the address must be numeric IPv4 or IPv6 text, checked with the arguments.
                 *(tuple(connect_args(443, address=address))
                   for address in ("localhost", "127.1", "0x7f.0.0.1", " 127.0.0.1", "127.0.0.1 ", "",
                                   "fe80::1%lo0", "api.fixture.test", "1.2.3.4.5"))):
        result = run(helper_bin, *args)
        assert result.returncode == 1 and result.stdout == b"REFUSED arguments\n", (args, result.stdout)


@case("inherited descriptors are closed before any input is read (E9)")
def _():
    # The helper gets the write end of a pipe at two extra descriptors, one of
    # them above its own soft descriptor limit, and no input at all. End of
    # file on the read end while the helper still waits for its frames proves
    # that both were closed first.
    for args in (["--check-material"], connect_args(443)):
        read_end, write_end = os.pipe()
        high = fcntl.fcntl(write_end, fcntl.F_DUPFD, 200)
        child = subprocess.Popen([helper_bin, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, env=fixture.CLEAN_ENV, pass_fds=(write_end, high),
                                 preexec_fn=lambda: resource.setrlimit(
                                     resource.RLIMIT_NOFILE, (64, resource.getrlimit(resource.RLIMIT_NOFILE)[1])))
        try:
            os.close(write_end)
            os.close(high)
            ready, _, _ = select.select([read_end], [], [], 5)
            assert ready and os.read(read_end, 1) == b"", (args[0], "an inherited descriptor stayed open")
            assert child.poll() is None, (args[0], "the helper ended before it read its input")
        finally:
            os.close(read_end)
            child.kill()
            child.communicate(timeout=5)


@case("material accepted")
def _():
    assert run(helper_bin, "--check-material", stdin=fixture.frames(root, pki.crl("root"))).stdout \
        == b"MATERIAL_OK\n"


def trailing(path):
    """A root frame whose DER is followed by one extra byte inside the frame."""
    der = Path(path).read_bytes() + b"\0"
    return struct.pack(">I", len(der)) + der + struct.pack(">I", 0)


@case("material refused")
def _():
    for material, expected in (
            (fixture.frames(pki.work / "rsa-root.der"), b"MATERIAL_REFUSED root_algorithm\n"),
            (fixture.frames(pki.work / "weak-root.der"), b"MATERIAL_REFUSED root_algorithm\n"),
            (fixture.frames(pki.work / "leaf.der"), b"MATERIAL_REFUSED root_not_ca\n"),
            (fixture.frames(root, pki.crl("imposter")), b"MATERIAL_REFUSED crl_signature\n"),
            (fixture.frames(root, pki.crl("other")), b"MATERIAL_REFUSED crl_signature\n"),
            (fixture.frames(root, pki.work / "leaf.der"), b"MATERIAL_REFUSED crl_malformed\n"),
            (b"\0\0\0\4abcd\0\0\0\0", b"MATERIAL_REFUSED malformed\n"),
            (trailing(root), b"MATERIAL_REFUSED malformed\n"),
            (fixture.frames(root, pki.crl("root", stale=True)), b"MATERIAL_REFUSED crl_stale\n")):
        result = run(helper_bin, "--check-material", stdin=material)
        assert result.stdout == expected and result.returncode == 1, (expected, result.stdout)
    # A truncated frame never reaches the material checks.
    result = run(helper_bin, "--check-material", stdin=fixture.frames(root)[:100])
    assert result.stdout == b"REFUSED helper_failed\n" and result.returncode == 1, result.stdout


@case("environment allow-list (S6)")
def _():
    for extra in ({"HTTPS_PROXY": "http://127.0.0.1:9"}, {"https_proxy": "http://127.0.0.1:9"},
                  {"HTTP_PROXY": "http://127.0.0.1:9"}, {"ALL_PROXY": "socks5://127.0.0.1:9"},
                  {"NO_PROXY": "*"}, {"OPENSSL_CONF": "/etc/ssl/openssl.cnf"}, {"LC_ALL": "en_US.UTF-8"},
                  {"SSL_CERT_FILE": "/dev/null"}, {"OPENSSL_MODULES": "/tmp"}, {"PATH": "/usr/bin"}):
        for mode in (["--self-check"], connect_args(443)):
            result = run(helper_bin, *mode, env=dict(fixture.CLEAN_ENV, **extra), stdin=fixture.frames(root))
            assert result.stdout == b"REFUSED environment\n" and result.returncode == 1, (extra, result.stdout)
    # The allow-list is optional: an empty environment is accepted.
    for env in ({}, {"LC_ALL": "C"}, {"OPENSSL_CONF": "/dev/null"}):
        assert run(helper_bin, "--self-check", env=env).stdout == b"PROFILE_READY\n", env


def exchange(directory, material, response_cap=None, mode="close", total_ms=10000):
    """One helper run against a scripted fixture. Both sides run in threads, so a
    helper that never connects ends the exchange instead of blocking the fixture."""
    with fixture.server(server_bin, directory) as (child, port):
        args = connect_args(port, total_ms=total_ms)
        if response_cap is not None:
            args[-1] = str(response_cap)
        result, served = {}, {}
        client = threading.Thread(target=lambda: result.update(
            out=run(helper_bin, *args, stdin=material + REQUEST)), daemon=True)
        server = threading.Thread(target=lambda: served.update(
            zip(("handshake", "request"), fixture.serve(child, RESPONSE, mode=mode))), daemon=True)
        client.start()
        server.start()
        client.join(30)
        server.join(5)
    server.join(5)  # the fixture is gone, so serve has returned
    assert "out" in result, "helper did not finish"
    return result["out"], served.get("handshake", ""), served.get("request", b"")


def profile_ok(out, handshake, request):
    status, _, body = out.stdout.partition(b"\n")
    words = status.decode().split(" ")
    assert status.decode().startswith(PROFILE) and len(words) == 11 and all(w.isdigit() for w in words[8:]), out.stdout
    assert int(words[9]) > 0 and int(words[10]) > 0, words
    assert body == RESPONSE and out.returncode == 0, out
    assert handshake == "HANDSHAKE psk=0 resumed=0" and request == REQUEST, (handshake, request)


@case("positive profile record")
def _():
    profile_ok(*exchange(leaf_dir, fixture.frames(root)))


@case("positive profile record with a fresh CRL")
def _():
    profile_ok(*exchange(leaf_dir, fixture.frames(root, pki.crl("root", revoked=("revoked",)))))


@case("revoked leaf")
def _():
    material = fixture.frames(root, pki.crl("root", revoked=("revoked",)))
    with fixture.server(server_bin, revoked_dir) as (child, port):
        out = run(helper_bin, *connect_args(port), stdin=material)
        line = fixture_line(child)
    assert out.stdout == b"REFUSED revoked\n" and out.returncode == 1, out.stdout
    assert line == "TLS_FAILED psk=0", line


@case("request and response caps")
def _():
    # A response larger than its cap is never relayed past the cap.
    out, _, _ = exchange(leaf_dir, fixture.frames(root), response_cap=10)
    status, _, body = out.stdout.partition(b"\n")
    assert status.decode().startswith(PROFILE) and body == b"" and out.returncode == 1, out.stdout
    # A request larger than its cap never reaches the peer.
    with fixture.server(server_bin, leaf_dir) as (child, port):
        args = connect_args(port)
        args[-2] = str(len(REQUEST) - 1)
        out = run(helper_bin, *args, stdin=fixture.frames(root) + REQUEST)
        child.stdin.close()  # a fixture that did get a request stops waiting for its script
        handshake = child.stdout.readline().decode().strip()
        rest = child.stdout.read()
    status, _, body = out.stdout.partition(b"\n")
    assert status.decode().startswith(PROFILE) and body == b"" and out.returncode == 1, out.stdout
    assert handshake == "HANDSHAKE psk=0 resumed=0" and b"REQUEST" not in rest, (handshake, rest)


@case("wrong name and untrusted root")
def _():
    for args, material, expected in ((connect_args(0, host="other.fixture.test"), root, b"REFUSED wrong_name\n"),
                                     (connect_args(0), other, b"REFUSED untrusted_root\n")):
        with fixture.server(server_bin, leaf_dir) as (child, port):
            args[1] = str(port)
            out = run(helper_bin, *args, stdin=fixture.frames(material)).stdout
            line = fixture_line(child)
        assert out == expected, out
        assert line == "TLS_FAILED psk=0", line


@case("handshake stall")
def _():
    with fixture.server(server_bin, leaf_dir, mode="stall") as (child, port):
        out = run(helper_bin, *connect_args(port, handshake_ms=300), stdin=fixture.frames(root)).stdout
        child.stdin.write(b"CLOSE\n"); child.stdin.flush()
    assert out == b"TIMEOUT handshake\n", out


@case("intermediate chains and the CRL (E6)")
def _():
    # Without a CRL, a leaf under an ML-DSA-65 intermediate is accepted.
    profile_ok(*exchange(inter_dir, fixture.frames(root)))
    profile_ok(*exchange(samename_dir, fixture.frames(root)))
    # With a CRL, the verified chain must be exactly leaf + root. Each refusal
    # happens before any request byte reaches the peer. pki.crl rewrites one
    # file per issuer, so each case reads its frames when it is built.
    for directory, material, expected in (
            (inter_dir, fixture.frames(root, pki.crl("root")), b"REFUSED untrusted_root\n"),
            (inter_dir, fixture.frames(root, pki.crl("root", akid=True)), b"REFUSED untrusted_root\n"),
            # The same-subject intermediate under a CRL with an authorityKeyIdentifier:
            # OpenSSL accepts the root's CRL for the leaf, so only the chain rule refuses it.
            (samename_dir, fixture.frames(root, pki.crl("root", akid=True)), b"REFUSED untrusted_root\n"),
            # ... and when that intermediate is revoked, CRL_CHECK_ALL reports it.
            (samename_dir, fixture.frames(root, pki.crl("root", revoked=("samename",), akid=True)),
             b"REFUSED revoked\n")):
        with fixture.server(server_bin, directory) as (child, port):
            out = run(helper_bin, *connect_args(port), stdin=material)
            line = fixture_line(child)
        assert out.stdout == expected and out.returncode == 1, (directory.name, expected, out.stdout)
        assert line == "TLS_FAILED psk=0", (directory.name, line)
    # A leaf directly under the root with the same AKID CRL is still accepted.
    profile_ok(*exchange(leaf_dir, fixture.frames(root, pki.crl("root", revoked=("samename",), akid=True))))


@case("root validity period (E6)")
def _():
    for dated in (expired_root, future_root):
        result = run(helper_bin, "--check-material", stdin=fixture.frames(dated))
        assert result.stdout == b"MATERIAL_REFUSED root_validity\n" and result.returncode == 1, result.stdout
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            out = run(helper_bin, *connect_args(listener.getsockname()[1]), stdin=fixture.frames(dated) + REQUEST)
            listener.setblocking(False)
            try:
                listener.accept()[0].close()
                connected = True
            except BlockingIOError:
                connected = False
        assert out.stdout == b"REFUSED root_validity\n" and out.returncode == 1, out.stdout
        assert not connected, "the helper connected with an out-of-period root"


@case("a CRL stale at connection time is reported as crl_stale (E8)")
def _():
    # Startup validated these bytes; only the clock can make the CRL stale
    # later. The helper says so (and never connects); any other material
    # refusal in connection mode stays untrusted_root.
    for material, expected in ((fixture.frames(root, pki.crl("root", stale=True)), b"REFUSED crl_stale\n"),
                               (fixture.frames(root, pki.crl("imposter")), b"REFUSED untrusted_root\n")):
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            out = run(helper_bin, *connect_args(listener.getsockname()[1]), stdin=material + REQUEST)
            listener.setblocking(False)
            try:
                listener.accept()[0].close()
                connected = True
            except BlockingIOError:
                connected = False
        assert out.stdout == expected and out.returncode == 1, (expected, out.stdout)
        assert not connected, "the helper connected with refused material"


@case("unclean ends after PROFILE_OK (E6)")
def _():
    # A peer that ends without close_notify: the bytes are relayed, but the exit
    # status says the end was unclean (2), never success.
    out, handshake, request = exchange(leaf_dir, fixture.frames(root), mode="drop")
    status, _, body = out.stdout.partition(b"\n")
    assert status.decode().startswith(PROFILE) and body == RESPONSE and out.returncode == 2, out
    assert handshake == "HANDSHAKE psk=0 resumed=0" and request == REQUEST, (handshake, request)
    # A peer that never closes: the total deadline ends the relay with status 3.
    started = time.monotonic()
    out, handshake, request = exchange(leaf_dir, fixture.frames(root), mode="hold", total_ms=1500)
    elapsed = time.monotonic() - started
    status, _, body = out.stdout.partition(b"\n")
    assert status.decode().startswith(PROFILE) and body == RESPONSE and out.returncode == 3, out
    assert 1.0 < elapsed < 8, elapsed


@case("handshake deadline bounded by the total deadline (E6)")
def _():
    started = time.monotonic()
    with fixture.server(server_bin, leaf_dir, mode="stall") as (child, port):
        out = run(helper_bin, *connect_args(port, handshake_ms=15000, total_ms=400), stdin=fixture.frames(root)).stdout
        child.stdin.write(b"CLOSE\n"); child.stdin.flush()
    elapsed = time.monotonic() - started
    assert out == b"TIMEOUT handshake\n", out
    assert elapsed < 5, elapsed


def launch(args, stdin, *, binary=helper_bin):
    """Start the helper with piped stdio; the caller decides when stdout is read."""
    helper = subprocess.Popen([binary, *args], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, env=fixture.CLEAN_ENV)
    if stdin is not None:
        helper.stdin.write(stdin)
        helper.stdin.close()
    return helper


def finish(helper, seconds):
    """The helper's exit status if it ends within `seconds` (None otherwise; it is then killed)."""
    try:
        code = helper.wait(timeout=seconds)
    except subprocess.TimeoutExpired:
        code = None
        helper.kill()
        helper.wait()
    return code


def quietly(function):
    """Run fixture I/O in a thread; a fixture killed at the end of a case may close its pipes."""
    def body():
        try:
            function()
        except (BrokenPipeError, ValueError, OSError):
            pass
    thread = threading.Thread(target=body, daemon=True)
    thread.start()
    return thread


@case("total deadline bounds a stalled stdout consumer (E7)")
def _():
    # The consumer never reads stdout: the helper must end with status 3 at the
    # total deadline instead of blocking on its stdout pipe (or exiting 0 later).
    body = b"x" * (2 * 1024 * 1024)
    response = b"HTTP/1.1 200 OK\r\nContent-Length: %d\r\nConnection: close\r\n\r\n" % len(body) + body
    with fixture.server(server_bin, leaf_dir) as (child, port):
        args = connect_args(port, total_ms=1500)
        args[-1] = str(8 * 1024 * 1024)
        started = time.monotonic()
        helper = launch(args, fixture.frames(root) + REQUEST)
        quietly(lambda: fixture.serve(child, response))
        code = finish(helper, 1.5 + 3.0)
        elapsed = time.monotonic() - started
        out, err = helper.stdout.read(), helper.stderr.read()
    status, _, relayed = out.partition(b"\n")
    assert code == 3, (code, round(elapsed, 2), len(relayed))
    assert elapsed < 1.5 + 2.0, elapsed
    assert status.decode().startswith(PROFILE) and len(relayed) < len(response) and err == b"", (status, len(relayed))


@case("total deadline checked on every relay step (E7)")
def _():
    # The helper is stopped while it waits for the response; the response and
    # close_notify arrive while it is stopped, and it resumes after the total
    # deadline. It must not relay the late bytes or report a complete end. The
    # empty response (close_notify alone) needs no stdout write, so only the
    # per-step check in the TLS loop can catch it.
    for response in (RESPONSE, b""):
        with fixture.server(server_bin, leaf_dir) as (child, port):
            helper = launch(connect_args(port, total_ms=1500), fixture.frames(root) + REQUEST)
            handshake = child.stdout.readline().decode().strip()
            header = child.stdout.readline().decode().split()
            request = child.stdout.read(int(header[1]))  # the helper now waits for the response
            os.kill(helper.pid, signal.SIGSTOP)
            try:
                child.stdin.write(f"SEND {len(response)} 1 0 close\n".encode() + response)
                child.stdin.flush()
                time.sleep(2.5)
            finally:
                os.kill(helper.pid, signal.SIGCONT)
            code = finish(helper, 10)
            out, err = helper.stdout.read(), helper.stderr.read()
        status, _, relayed = out.partition(b"\n")
        assert handshake == "HANDSHAKE psk=0 resumed=0" and request == REQUEST, (handshake, request)
        assert code == 3 and status.decode().startswith(PROFILE) and relayed == b"" and err == b"", \
            (len(response), code, out)


@case("connect deadline bounded by the total deadline (E7)")
def _():
    binary = fixture.pending_helper(helper_bin, server_bin)
    with fixture.pending_listener() as (_, port):
        started = time.monotonic()
        helper = launch(connect_args(port, connect_ms=600000, total_ms=400),
                        fixture.frames(root), binary=binary)
        code = finish(helper, 10)
        elapsed = time.monotonic() - started
        out = helper.stdout.read()
    assert out == b"TIMEOUT connect\n" and code == 1, (code, out)
    assert 0.39 <= elapsed < 0.4 + 1.5, elapsed


@case("material read bounded by the total deadline (E7)")
def _():
    # The material never arrives and stdin stays open: the helper gives up at
    # the total deadline instead of waiting forever.
    started = time.monotonic()
    helper = launch(connect_args(9, total_ms=500), None)
    try:
        code = finish(helper, 10)
        elapsed = time.monotonic() - started
        out = helper.stdout.read()
    finally:
        helper.stdin.close()
    assert out == b"REFUSED helper_failed\n" and code == 1, (code, out)
    assert elapsed < 0.5 + 1.5, elapsed


@case("address text is canonical (E7)")
def _():
    # The helper accepts exactly the inet_ntop text of an address, the form
    # Address.to_text produces (test/outbound/address_text_vectors.txt); any
    # other spelling of an address is refused with the arguments. With no
    # material on stdin an accepted address ends as helper_failed.
    vectors = [line.split() for line in Path(vectors_file).read_text().splitlines() if line and line[0] != "#"]
    for hexed, text in vectors:
        raw = bytes.fromhex(hexed)
        family = socket.AF_INET if len(raw) == 4 else socket.AF_INET6
        assert socket.inet_ntop(family, raw) == text, ("platform inet_ntop", hexed, text)
        result = run(helper_bin, *connect_args(9, address=text))
        assert result.stdout == b"REFUSED helper_failed\n", (text, result.stdout)
    for text in ("0127.0.0.1", "127.0.0.01", "010.0.0.1", "127.000.0.1", "0:0:0:0:0:0:0:1", "::0001", "0::1",
                 "::FFFF:127.0.0.1", "::ffff:7f00:1", "::FfFf:127.0.0.1", "2001:DB8::1", "2001:db8:0:0:0:0:0:1",
                 "2001:0db8::1", "2001:db8::0:1", "2001:db8:0:0:1::1", "fe80:0::1", "::1.2.3.4.",
                 "::0.0.0.1", "::127.0.0.1x", "::ffff:0127.0.0.1"):
        result = run(helper_bin, *connect_args(9, address=text))
        assert result.stdout == b"REFUSED arguments\n" and result.returncode == 1, (text, result.stdout)


@case("stdout flags restored after the relay (Task 5 re-review m-a)")
def _():
    # The helper makes its stdout non-blocking after PROFILE_OK. O_NONBLOCK is a
    # flag of the open file description, which a parent shares with the
    # helper's stdout, so the helper must restore the original flags on every
    # exit after setting them: a complete end (0), an unclean end (2) and the
    # total deadline (3). The parent keeps its own copy of the pipe's write end.
    for mode, total_ms, expected in (("close", 10000, 0), ("drop", 10000, 2), ("hold", 1500, 3)):
        read_end, write_end = os.pipe()
        try:
            assert not fcntl.fcntl(write_end, fcntl.F_GETFL) & os.O_NONBLOCK
            relayed = []
            with fixture.server(server_bin, leaf_dir) as (child, port):
                helper = subprocess.Popen([helper_bin, *connect_args(port, total_ms=total_ms)], stdin=subprocess.PIPE,
                                          stdout=write_end, stderr=subprocess.DEVNULL, env=fixture.CLEAN_ENV)
                reader = threading.Thread(target=lambda: relayed.append(os.read(read_end, 1 << 20)), daemon=True)
                reader.start()
                helper.stdin.write(fixture.frames(root) + REQUEST)
                helper.stdin.close()
                served = quietly(lambda: fixture.serve(child, RESPONSE, mode=mode))
                code = finish(helper, 10)
                served.join(5)
            flags = fcntl.fcntl(write_end, fcntl.F_GETFL)
        finally:
            os.close(write_end)
            reader.join(5)
            os.close(read_end)
        assert code == expected, (mode, code)
        assert relayed and relayed[0].startswith(PROFILE.encode()), (mode, relayed)
        assert not flags & os.O_NONBLOCK, (mode, "stdout left non-blocking")


@case("closed port")
def _():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    out = run(helper_bin, *connect_args(port), stdin=fixture.frames(root)).stdout
    assert out == b"FAILED connect\n", out


@case("the request is not held back (TCP_NODELAY)")
def _():
    # Read in the source: a time limit would depend on the machine's load.
    # Without the option each call on Linux waits about 50 ms.
    source = (fixture.ROOT / "lib/outbound_pq/native/client.c").read_text()
    body = source[source.index("static const char *open_socket("):]
    body = re.sub(r"/\*.*?\*/|//[^\n]*", "", body[:body.index("\n}\n")], flags=re.S)
    option = re.search(r"int on = 1;\s*if \(setsockopt\(c->fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof\(on\)\) != 0\)"
                       r" return \"connect_failed\";", body)
    assert option and option.end() < body.index("connect(c->fd,"), "TCP_NODELAY is not set before the connect"
    assert "#" not in body, "open_socket is compiled conditionally"
    assert source.count("TCP_NODELAY") == 1, "TCP_NODELAY is used elsewhere too"


pki.close()
assert not failures, failures
print("helper modes and core refusals verified")
