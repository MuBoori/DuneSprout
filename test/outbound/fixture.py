"""Owned loopback PQ TLS fixture, synthetic PKI, helper runner and call-probe runner for outbound-01."""
from contextlib import contextmanager
import atexit
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(os.environ.get("DUNE_SOURCEROOT") or Path(__file__).resolve().parents[2])
sys.path[:0] = [str(ROOT / "test/pq_postgres"), str(ROOT / "test")]
from child_output import rest  # noqa: E402
from pki_fixture import issue  # noqa: E402

HOST = "api.fixture.test"
CLEAN_ENV = {"LC_ALL": "C", "OPENSSL_CONF": "/dev/null"}
# The caller's environment stays out of a probe, but the probe has to be on the Eio backend that was asked for.
BACKEND = {name: value for name, value in os.environ.items() if name == "EIO_BACKEND"}
backends = set()  # of every probe run


# Darwin can reset a new connect immediately even with a saturated backlog.
# Only the connect-deadline cases use this separate, test-only binary.
PENDING_STAND_IN = sys.platform == "darwin"


def pending_helper(helper, server_bin, runner=None):
    if not PENDING_STAND_IN:
        return helper
    source = Path(server_bin).with_name("pending_connect.exe")
    if runner is None:
        return source.resolve(strict=True)
    # Preserve the client's private directory and executable digest checks.
    target = runner.bin_dir / "pending-connect"
    if not target.exists():
        shutil.copyfile(source, target)
        target.chmod(0o500)
    return target


@contextmanager
def pending_listener():
    """Reserve a loopback port. Linux uses the real TCP accept queue."""
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        address = listener.getsockname()
        if PENDING_STAND_IN:
            # Keep the port closed. Accidentally using the normal binary must fail.
            yield None, address[1]
            return
        listener.listen(1)
        fillers = []
        try:
            for _ in range(16):
                fillers.append(socket.socket())
                fillers[-1].setblocking(False)
                fillers[-1].connect_ex(address)
            time.sleep(0.3)
            yield None, address[1]
        finally:
            for filler in fillers:
                filler.close()


class Pki:
    """Per-test material in a private temporary directory; removed on exit."""

    def __init__(self, openssl):
        self.directory = tempfile.TemporaryDirectory(prefix="fw-outbound-")
        self.work = Path(self.directory.name)
        self.work.chmod(0o700)
        self.openssl = Path(openssl) / "bin/openssl"
        self.env = {"PATH": os.defpath, "LC_ALL": "C", "OPENSSL_CONF": "/dev/null"}

    def ssl(self, *args):
        subprocess.run([self.openssl, *args], cwd=self.work, env=self.env, check=True, timeout=20,
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def root(self, name, algorithm="ML-DSA-65", cn=None):
        """A self-signed root; `cn` defaults to `name` (an imposter reuses another root's name)."""
        issue(self.work, self.ssl, name, cn or name, algorithm=algorithm)
        return self.work / f"{name}.der"

    def dated_root(self, name, not_before, not_after):
        """A self-signed ML-DSA-65 CA root valid only between two fixed UTC times."""
        self.ssl("genpkey", "-algorithm", "ML-DSA-65", "-out", f"{name}.key")
        (self.work / f"{name}.key").chmod(0o600)
        self.ssl("req", "-new", "-x509", "-key", f"{name}.key", "-subj", f"/CN={name}",
                 "-not_before", not_before, "-not_after", not_after,
                 "-addext", "basicConstraints=critical,CA:TRUE", "-addext", "keyUsage=critical,keyCertSign,cRLSign",
                 "-addext", "subjectKeyIdentifier=hash", "-out", f"{name}.pem")
        self.ssl("x509", "-in", f"{name}.pem", "-outform", "DER", "-out", f"{name}.der")
        return self.work / f"{name}.der"

    def intermediate(self, name, issuer, algorithm="ML-DSA-65", cn=None):
        """An intermediate CA; `cn` defaults to `name` (a same-subject intermediate reuses its issuer's name)."""
        issue(self.work, self.ssl, name, cn or name, issuer, algorithm=algorithm)

    def leaf(self, name, issuer, dns=HOST, algorithm="ML-DSA-65", chain=(), expired=False):
        issue(self.work, self.ssl, name, dns, issuer, "serverAuth", algorithm=algorithm, expired=expired, dns=dns)
        directory = self.work / f"serve-{name}"
        directory.mkdir(mode=0o700)
        pem = b"".join((self.work / f"{part}.pem").read_bytes() for part in (name, *chain))
        (directory / "server-chain.pem").write_bytes(pem)
        shutil.copyfile(self.work / f"{name}.key", directory / "server.key")
        (directory / "server.key").chmod(0o600)
        return directory

    def crl(self, issuer, revoked=(), stale=False, akid=False, dates=None):
        """A CRL issued and signed by `issuer`. `openssl ca` refuses a key that does not
        match the CA certificate, so a CRL "signed by another ML-DSA-65 key" comes from an
        imposter root that reuses the real root's subject name (see `root(cn=...)`). `akid` adds the
        authorityKeyIdentifier extension RFC 5280 requires of a CRL. `dates` is an explicit
        (lastUpdate, nextUpdate) pair of UTC times (YYYYMMDDHHMMSSZ)."""
        ca = self.work / f"ca-{issuer}"
        shutil.rmtree(ca, ignore_errors=True)
        ca.mkdir(mode=0o700)
        (ca / "index.txt").write_text("")
        (ca / "crlnumber").write_text("01\n")
        (ca / "ca.cnf").write_text(
            "[ca]\ndefault_ca=d\n[d]\n"
            f"database={ca}/index.txt\ncrlnumber={ca}/crlnumber\n"
            f"certificate={self.work}/{issuer}.pem\nprivate_key={self.work}/{issuer}.key\n"
            "default_md=default\ndefault_crl_days=2\n"
            + ("crl_extensions=crlext\n[crlext]\nauthorityKeyIdentifier=keyid:always\n" if akid else ""))
        for leaf in revoked:
            self.ssl("ca", "-config", str(ca / "ca.cnf"), "-revoke", f"{leaf}.pem")
        if stale:
            dates = ("20200101000000Z", "20200102000000Z")
        dates = ["-crl_lastupdate", dates[0], "-crl_nextupdate", dates[1]] if dates else []
        self.ssl("ca", "-config", str(ca / "ca.cnf"), "-gencrl", *dates, "-out", str(ca / "crl.pem"))
        self.ssl("crl", "-in", str(ca / "crl.pem"), "-outform", "DER", "-out", str(ca / "crl.der"))
        return ca / "crl.der"

    def close(self):
        self.directory.cleanup()


def frames(root, crl=None):
    root_bytes = Path(root).read_bytes()
    crl_bytes = Path(crl).read_bytes() if crl else b""
    return struct.pack(">I", len(root_bytes)) + root_bytes + struct.pack(">I", len(crl_bytes)) + crl_bytes


READY_SECONDS = 20  # for a peer to say that it listens


@contextmanager
def getting_ready(child, name):
    """Around the reads of the first lines of a peer. When they take too long it is killed, which ends the read."""
    late = threading.Event()

    def expire():
        late.set()
        child.kill()

    timer = threading.Timer(READY_SECONDS, expire)
    timer.daemon = True
    timer.start()
    try:
        yield
    except AssertionError:
        if not late.is_set():
            raise
    finally:
        timer.cancel()
    assert not late.is_set(), f"{name} was not ready after {READY_SECONDS} s"


@contextmanager
def server(binary, directory, mode="strict", connections=1, stderr=subprocess.DEVNULL):
    # A test here that gets SIGTERM or SIGKILL leaves this child running and its own directories behind: only
    # test/doubles/contract turns SIGTERM into an exception.
    child = subprocess.Popen([binary, str(directory), mode, str(connections)], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=stderr, env=CLEAN_ENV)
    try:
        with getting_ready(child, Path(binary).name):
            line = child.stdout.readline().decode()
            assert line.startswith("READY "), line
        yield child, int(line.split()[1])
    finally:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=5)


@contextmanager
def s_server(pki, directory, connections, *options):
    """Owned real OpenSSL peer for a negative control; material lives only in the per-test directory."""
    child = subprocess.Popen([pki.openssl, "s_server", "-accept", "127.0.0.1:0", "-naccept", str(connections), "-www",
                              "-cert", str(directory / "server-chain.pem"), "-key", str(directory / "server.key"),
                              *options], cwd=pki.work, env=pki.env, stdin=subprocess.DEVNULL,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        with getting_ready(child, "s_server"):
            while line := child.stdout.readline():
                if ready := re.fullmatch(rb"ACCEPT 127\.0\.0\.1:(\d+)\n", line):
                    break
            assert line, "s_server did not start"
        yield child, int(ready[1])
    finally:
        if child.poll() is None:
            child.kill()
        rest(child, 10)


@contextmanager
def crafted_peer(mode):
    """crafted_peer.py in one of its modes, for one connection."""
    child = subprocess.Popen([sys.executable, "-B", str(Path(__file__).resolve().parent / "crafted_peer.py"), mode],
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        with getting_ready(child, f"crafted_peer.py {mode}"):
            ready = child.stdout.readline().split()
            assert ready[:1] == [b"READY"], ready
        yield child, int(ready[1])
    finally:
        if child.poll() is None:
            child.kill()
        rest(child, 10)


def serve(child, response, pieces=1, delay_ms=0, mode="close"):
    """Answer one fixture connection; returns (handshake line, request bytes)."""
    handshake = child.stdout.readline().decode().strip()
    if not handshake.startswith("HANDSHAKE"):
        return handshake, b""
    header = child.stdout.readline().decode().split()
    if not header:  # the client left after its handshake
        return handshake, b""
    request = child.stdout.read(int(header[1]))

    def header_bytes(size):
        return f"SEND {size} {pieces} {delay_ms} {mode}\n".encode()

    # The server handles TLS fragmentation. Stream file-backed contract responses
    # into its pipe without holding a second copy of the 65 MiB boundary cases.
    if isinstance(response, Path):
        with response.open("rb") as source:
            child.stdin.write(header_bytes(os.fstat(source.fileno()).st_size))
            shutil.copyfileobj(source, child.stdin, length=64 * 1024)
    else:
        child.stdin.write(header_bytes(len(response)) + response)
    child.stdin.flush()
    return handshake, request


def helper(binary, *args, stdin=b"", env=None, timeout=20):
    return subprocess.run([binary, *args], input=stdin, capture_output=True, timeout=timeout,
                          env=CLEAN_ENV if env is None else env)


# The call probe (call_probe.ml): declarations, calls and what it reports.
# Shared by test_client.py, test_tls_matrix.py, test_integration.py and
# test_redaction.py.

OK = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
PROFILE = "PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 "
STATUS = PROFILE + "5 100 200"
SENT = f"echo '{STATUS}'; /bin/cat > /dev/null"


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def endpoint(name="api", port=443, **changes):
    value = dict(name=name, host=HOST, port=port, methods=["GET", "POST"], prefix="/v1/", credentials=[],
                 ranges=["127.0.0.0/8"], max_request_body=1024, max_head=4096, max_headers=32, max_body=65536,
                 resolve_ms=500, connect_ms=1000, handshake_ms=2000, idle_ms=500, total_ms=4000, max_concurrent=2)
    value.update(changes)
    return value


def roomy(name="api", **changes):
    """An endpoint whose deadlines cannot end a call on a loaded machine."""
    value = dict(resolve_ms=20000, connect_ms=20000, handshake_ms=20000, idle_ms=20000, total_ms=60000)
    value.update(changes)
    return endpoint(name, **value)


def call(**fields):
    value = dict(endpoint="api", method="GET", path="health", headers=[], body="")
    value.update(fields)
    return value


def redirect(location, status=302, headers=""):
    line = f"Location: {location}\r\n" if location is not None else ""
    return f"HTTP/1.1 {status} Moved\r\n{line}{headers}Content-Length: 0\r\n\r\n".encode()


def says(response, sent=SENT):
    """A stand-in that takes the request and answers `response` (no % or ')."""
    return f"{sent}; printf '" + response.decode().replace("\r\n", "\\r\\n") + "'"


def results(lines):
    return [line for line in lines if "ok" in line]


def errors(lines):
    return [line.get("error", "ok") for line in results(lines)]


def spawned(lines):
    return [line["spawned"] for line in lines if "spawned" in line]


def serve_each(*responses, **options):
    return lambda children: [serve(children[0], response, **options) for response in responses]


def nothing(_children):
    return None


class Cases:
    """Runs each case as it is declared and reports it; `selected` keeps the
    cases whose name contains one of its parts. `secret` is masked in every
    failure that is printed."""

    def __init__(self, selected=(), secret=None):
        self.selected, self.secret, self.ran, self.failures = selected, secret, [], []

    def __call__(self, name):
        def register(function):
            if self.selected and not any(part in name for part in self.selected):
                return
            self.ran.append(name)
            started = time.monotonic()
            try:
                function()
                print("PASS", name, f"({time.monotonic() - started:.1f}s)", flush=True)
            except (AssertionError, subprocess.TimeoutExpired) as error:
                self.failures.append(name)
                text = str(error).replace(self.secret, "<masked>") if self.secret else str(error)
                print("FAIL", name, text[:2000], flush=True)
        return register

    def finish(self):
        print("Eio backend:", *sorted(backends), flush=True)
        assert not self.failures, self.failures
        assert self.ran, "no case was selected"
        asked = BACKEND.get("EIO_BACKEND")
        assert not asked or backends == {"linux" if asked == "io-uring" else asked}, ("another Eio backend", asked, backends)


def fresh(case, probe, helper_build, server_bin, openssl, label):
    """Like `case`, for cases that take a ProbeRunner: each gets a new one,
    with its own temporary directory and keys, removed when the case ends."""
    def named(name):
        def register(function):
            def body():
                runner = ProbeRunner(probe, helper_build, server_bin, openssl, label)
                try:
                    function(runner)
                finally:
                    runner.close()
            case(name)(body)
        return register
    return named


class ProbeRunner:
    """The call probe with its own private operator files: a copy of the built
    helper, a work directory, and a PKI whose root is `root` and whose fixture
    leaf for HOST is served from `serve_dir`. Startup refuses operator files
    outside a private directory resolved to its real path."""

    def __init__(self, probe, helper_build, server_bin, openssl, label="client"):
        self.probe, self.server_bin = probe, server_bin
        self.base = Path(tempfile.mkdtemp(prefix=f"fw-outbound-{label}-")).resolve()
        # For a run that ends in an exception; close() removes it otherwise.
        atexit.register(shutil.rmtree, self.base, ignore_errors=True)
        self.base.chmod(0o700)
        self.bin_dir, self.work, self.material = (self.private(name) for name in ("bin", "work", "material"))
        self.helper = self.bin_dir / "helper"
        shutil.copyfile(helper_build, self.helper)
        self.helper.chmod(0o500)
        self.counter = iter(range(10 ** 6))
        self.pki = Pki(openssl)
        self.pki.root("root")
        self.serve_dir = self.pki.leaf("leaf", "root")
        self.root = self.place(self.pki.work / "root.der")
        # Given the probe's whole stdout and stderr before anything is checked.
        self.observe = None
        self.server_stderr = subprocess.DEVNULL

    def private(self, name):
        path = self.base / name
        path.mkdir(mode=0o700)
        path.chmod(0o700)
        return path

    def place(self, source):
        path = self.material / f"m{next(self.counter)}.der"
        path.write_bytes(Path(source).read_bytes())
        path.chmod(0o600)
        return path

    def trust(self, entries):
        """A manifest for {name: (root, crl or None)}, in ascending name order."""
        path = self.material / f"trust{next(self.counter)}.txt"
        path.write_text("framework.outbound.trust.v1\n" + "".join(
            f"endpoint={name} root={root} crl={crl or '-'}\n" for name, (root, crl) in sorted(entries.items())))
        path.chmod(0o600)
        return path

    def fake_helper(self, name, scripts):
        """A stand-in helper (a shell script, accepted by its own digest through
        the testing seam). It passes startup; in connection mode it runs
        scripts[i] for the endpoint whose port is i + 1."""
        path = self.bin_dir / name
        path.write_text("#!/bin/sh\n"
                        'case "$1" in\n'
                        "  --self-check) echo PROFILE_READY; exit 0 ;;\n"
                        "  --check-material) /bin/cat > /dev/null; echo MATERIAL_OK; exit 0 ;;\n"
                        "esac\n"
                        'case "$2" in\n'
                        + "".join(f"  {port}) {script} ;;\n" for port, script in enumerate(scripts, 1)) + "esac\n")
        path.chmod(0o500)
        return path

    def run(self, endpoints, calls, max_helpers=8, parallel=False, timeout=90, manifest=None, environment="test",
            resolver=None, helper=None, outlive=None, outlive_count=1, helper_sha256=None, variables=None, **options):
        """One probe run. `variables` are added to the probe's environment and
        `options` to its instruction file (call_probe.ml)."""
        names = [e["name"] for e in endpoints]
        helper = helper or self.helper
        spec = self.work / "spec.json"
        spec.write_text(json.dumps(dict(
            helper=str(helper), helper_sha256=helper_sha256 or sha256(helper),
            work=str(self.work), trust=str(manifest or self.trust({n: (self.root, None) for n in names})),
            max_helpers=max_helpers, resolver=resolver or {HOST: ["127.0.0.1"]}, endpoints=endpoints, calls=calls,
            parallel=parallel, outlive=outlive, outlive_count=outlive_count, **options)))
        result = subprocess.run([self.probe, str(spec)], capture_output=True, text=True, timeout=timeout,
                                env={"PATH": os.defpath, "LC_ALL": "C", "FRAMEWORK_ENV": environment,
                                     **BACKEND, **(variables or {})})
        if self.observe:
            self.observe(result.stdout, result.stderr)
        assert result.returncode == 0 and result.stderr == "", (result.returncode, result.stderr)
        first, *lines = [json.loads(line) for line in result.stdout.splitlines()]
        backends.add(first["backend"])
        # Every helper was reaped while the probe still ran, and none is left.
        started = [line["spawned"] for line in lines if "spawned" in line]
        finished = [line for line in lines if "finished" in line]
        assert sorted(started) == sorted(line["finished"] for line in finished), lines
        assert all(line["reaped"] for line in finished), ("a helper was not reaped", lines)
        # Nor is any helper or endpoint slot still held.
        assert lines[-1] == {"helpers_running": 0, "slots_held": 0, "all_reaped": True}, lines
        assert str(self.base) not in result.stdout, "a path reached the probe output"
        return lines

    def with_servers(self, servers, drive, build, **options):
        """Start fixture servers [(directory, mode, connections)], drive them in a
        thread while the probe runs build(ports) in this one, then stop them."""
        children = []
        try:
            for directory, mode, connections in servers:
                context = server(self.server_bin, directory, mode=mode, connections=connections,
                                 stderr=self.server_stderr)
                children.append((context, context.__enter__()))
            box = {}

            def driver():
                try:
                    box["driven"] = drive([child for _, (child, _) in children])
                except (OSError, ValueError) as error:  # a server stopped while being driven
                    box["driven"] = error
            thread = threading.Thread(target=driver, daemon=True)
            thread.start()
            endpoints, calls = build([port for _, (_, port) in children])
            lines = self.run(endpoints, calls, **options)
        finally:
            for context, _ in reversed(children):
                context.__exit__(None, None, None)
        thread.join(10)
        return lines, box.get("driven")

    def close(self):
        self.pki.close()
        leftover = list(self.work.glob("fw-outbound-helper-*"))
        shutil.rmtree(self.base)
        assert not leftover, leftover
