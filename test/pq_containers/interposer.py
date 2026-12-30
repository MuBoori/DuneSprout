"""The adversarial interposer for the postgres-04 rows: a labelled container on the fixture bridge.

It runs at 172.30.249.13, or at Host B's address 172.30.249.11 once Host B is stopped and
detached (IP takeover). Its root file system is read-only; its only writable storage is a bounded
tmpfs at /work, so everything it generates (the disposable RSA and X25519-only material allowed
by spec Amendment 9, and its ML-DSA material) is destroyed with the container. It mounts the
native and stage volumes read-only and has no work volume.

The agent (AGENT, run with `python3 -I -c`) generates the material, serves one case at a time
with `openssl s_server -msg`, its transcript on standard output (or a raw Python peer), and reports a bounded JSON summary:
handshake message counts from the transcript, whether a StartupMessage arrived, and the server's
negotiated parameters. It never prints key material or the transcripts' hex dumps. The P2 client
(`openssl s_client` toward Host A from the takeover address) and the P6 packer checks run here too.
"""
import json
import re
import select
import subprocess
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import engine as engine_module  # noqa: E402
import topology  # noqa: E402

LABEL_KEY = engine_module.LABEL_KEY
ADDRESS = "172.30.249.13"
TAKEOVER = topology.ADDRESSES["host-b"]
DNS = "interposer.db.test"
PORT = 5432
WORK = "/work"
OPENSSL = "/opt/framework-pq/openssl-server/bin/openssl"
PACKER = "/opt/framework-stage/prefix/bin/framework-pq-pack-generation"
TMPFS = f"{WORK}:rw,exec,size=96m,mode=0700,uid=65534,gid=65534"
VALID = "valid ML-DSA-65 chain (control)"
IMPOSTOR = "impostor at Host B's address"

# Server configurations. "chain" names the served leaf and key and any extra certificates.
_PQ = {"groups": "MLKEM768", "suite": "TLS_AES_256_GCM_SHA384", "alpn": True, "version": "tls1_3"}
SERVER_CASES = {
    VALID: {"kind": "tls", "leaf": "good", **_PQ},
    "RSA leaf": {"kind": "tls", "leaf": "rsa-server", **_PQ},
    "RSA anchor": {"kind": "tls", "leaf": "rsa-anchored", "chain": "rsa-root", **_PQ},
    "extra RSA certificate": {"kind": "tls", "leaf": "good", "chain": "rsa-root", **_PQ},
    "mixed issuer": {"kind": "tls", "leaf": "mixed-leaf", "chain": "mixed-i44", **_PQ},
    "wrong DNS SAN": {"kind": "tls", "leaf": "wrong-dns", **_PQ},
    "CN-only": {"kind": "tls", "leaf": "cn-only", **_PQ},
    "expired": {"kind": "tls", "leaf": "expired", **_PQ},
    "untrusted anchor": {"kind": "tls", "leaf": "untrusted", "chain": "other-ca", **_PQ},
    "TLS 1.2-only": {"kind": "tls", "leaf": "good", **_PQ, "version": "tls1_2"},
    "X25519-only": {"kind": "tls", "leaf": "good", **_PQ, "groups": "X25519"},
    "hybrid-only": {"kind": "tls", "leaf": "good", **_PQ, "groups": "X25519MLKEM768"},
    "wrong suite": {"kind": "tls", "leaf": "good", **_PQ, "suite": "TLS_AES_128_GCM_SHA256"},
    "missing ALPN": {"kind": "tls", "leaf": "good", **_PQ, "alpn": False},
    "plaintext PostgreSQL": {"kind": "raw", "reply": "error"},
    "N to an SSLRequest": {"kind": "raw", "reply": "N"},
    "6-certificate chain": {"kind": "tls", "leaf": "chain6-leaf", "chain": "chain6", **_PQ},
    "stall": {"kind": "raw", "reply": "stall"},
    IMPOSTOR: {"kind": "tls", "leaf": "impostor", **_PQ},
}


def server_argv(case, port, attempt="{attempt}"):
    """The s_server command for one TLS case. Its material stays under WORK; its `-msg` transcript
    goes to its standard output, which the agent holds and bounds."""
    spec = SERVER_CASES[case]
    pki = f"{WORK}/pki"
    argv = [OPENSSL, "s_server", "-naccept", "1", "-num_tickets", "0", "-accept", f"0.0.0.0:{port}",
            "-cert", f"{pki}/{spec['leaf']}.pem", "-key", f"{pki}/{spec['leaf']}.key", "-verify", "1",
            "-msg"]
    if spec.get("chain"):
        argv += ["-cert_chain", f"{pki}/{spec['chain']}.chain.pem"]
    if spec["version"] == "tls1_2":
        argv += ["-tls1_2", "-cipher", "ECDHE-ECDSA-AES256-GCM-SHA384"]
    else:
        argv += ["-tls1_3", "-ciphersuites", spec["suite"]]
    argv += ["-groups", spec["groups"]]
    if spec["alpn"]:
        argv += ["-alpn", "postgresql"]
    return argv


_HANDSHAKE = re.compile(r"^(<<<|>>>) TLS [0-9.]+, Handshake \[length ([0-9a-f]+)\], (\w+)", re.M)
_ALERT = re.compile(r"^<<< TLS [0-9.]+, Alert \[length [0-9a-f]+\]", re.M)


def handshake_counts(transcript):
    """Counts from a server-side `-msg` transcript: `<<<` is what the client sent."""
    counts = {"client_hello": 0, "server_hello": 0, "client_certificate": 0, "client_empty_certificate": 0,
              "client_verify": 0, "client_finished": 0, "client_alerts": len(_ALERT.findall(transcript))}
    for direction, length, name in _HANDSHAKE.findall(transcript):
        received = direction == "<<<"
        if received and name == "ClientHello":
            counts["client_hello"] += 1
        elif not received and name == "ServerHello":
            counts["server_hello"] += 1
        elif received and name in ("Certificate", "CompressedCertificate"):
            # A TLS 1.3 Certificate of 8 bytes (header, context, empty list) carries no certificate.
            key = "client_certificate" if int(length, 16) > 8 else "client_empty_certificate"
            counts[key] += 1
        elif received and name == "CertificateVerify":
            counts["client_verify"] += 1
        elif received and name == "Finished":
            counts["client_finished"] += 1
    return counts


_STARTUP = re.compile(rb"\x00\x00[\x00-\x7f][\x08-\xff]\x00\x03\x00\x00[a-z_]+\x00", re.S)


_RECEIVED_ALERT = re.compile(r"^<<< TLS [0-9.]+, Alert \[length [0-9a-f]+\], (\w+ \w+)", re.M)


def received_alerts(transcript):
    """Alerts a client received, from its own `-msg` transcript (`<<<` is what it received)."""
    return _RECEIVED_ALERT.findall(transcript)


def startup_seen(data):
    """Whether a PostgreSQL v3 StartupMessage (protocol 196608, then a parameter name) is in `data`."""
    return _STARTUP.search(data) is not None


def classify_login(stdout, returncode):
    """A raw login's outcome from the server's first bytes: login, role_denied (with SQLSTATE) or tls_denied."""
    if stdout.startswith(b"R\x00\x00\x00\x08\x00\x00\x00\x00"):
        return "login", None
    if stdout.startswith(b"E"):
        found = re.search(rb"\x00C([0-9A-Z]{5})\x00", b"\x00" + stdout[5:])
        return "role_denied", found.group(1).decode() if found else None
    if not stdout and returncode:
        return "tls_denied", None
    return "unclassified", None


def create_args(hosts, image, address, suffix):
    mounts = []
    for destination, volume in sorted(hosts.read_only.items()):
        mounts += ["--mount", f"type=volume,src={volume},dst={destination},readonly"]
    return ["container", "create", "--pull=never", "--name", f"{hosts.prefix}-{suffix}", "--network", hosts.network,
            "--ip", address, "--label", hosts.label, *topology.LIMITS, "--cap-drop", "ALL", "--read-only",
            "--tmpfs", TMPFS, "--tmpfs", "/tmp:rw,size=8m,mode=1777", "--user", "65534:65534", *mounts,
            image, "sleep", "infinity"]


def check_inspect(entry, hosts, address):
    """The interposer's isolation: label, one network at its address, no port, read-only root,
    tmpfs only, read-only artifact volumes and no work volume, no capabilities."""
    problems = []
    host, networking = entry["HostConfig"], entry["NetworkSettings"]

    def holds(condition, clause):
        if not condition:
            problems.append(clause)
    holds((entry["Config"].get("Labels") or {}).get(LABEL_KEY) == hosts.token, "carries the run's label")
    holds(set(networking["Networks"]) == {hosts.network}
          and networking["Networks"][hosts.network]["IPAddress"] == address, f"one network at {address}")
    holds(not host.get("PublishAllPorts") and not host.get("PortBindings")
          and not any((networking.get("Ports") or {}).values()), "no published port")
    holds(host.get("ReadonlyRootfs") is True, "read-only root file system")
    holds(set(host.get("Tmpfs") or {}) == {WORK, "/tmp"}, "tmpfs at /work and /tmp only")
    holds("ALL" in (host.get("CapDrop") or []) and not host.get("Privileged")
          and "no-new-privileges" in (host.get("SecurityOpt") or []), "no capabilities, no-new-privileges")
    mounts = entry.get("Mounts") or []
    holds(not host.get("Binds") and len(mounts) == len(hosts.read_only)
          and {(m.get("Type"), m.get("Name"), m.get("Destination"), bool(m.get("RW"))) for m in mounts}
          == {("volume", volume, destination, False) for destination, volume in hosts.read_only.items()},
          "only the read-only artifact volumes, no work volume")
    return problems


class Interposer:
    """A started interposer container and the agent calls into it."""

    def __init__(self, engine, hosts, image, address, suffix="interposer"):
        self.engine, self.hosts, self.address = engine, hosts, address
        self.name = f"{hosts.prefix}-{suffix}"
        engine.run(*create_args(hosts, image, address, suffix))
        engine.run("container", "start", self.name)
        problems = check_inspect(engine.inspect("container", self.name)[0], hosts, address)
        if problems:
            raise topology.TopologyError(f"interposer: {problems}")
        egress = engine.output("exec", self.name, "python3", "-I", "-c", topology.EGRESS).strip()
        if egress != "ENETUNREACH":
            raise topology.TopologyError("interposer: TEST-NET is reachable")
        self.isolation = ["interposer: labelled, one network at " + address + ", no published port, read-only root, "
                          "tmpfs-only storage, read-only artifact volumes, no capabilities, TEST-NET unreachable"]

    def agent(self, *argv, data=None, timeout=120):
        """Run one agent command; returns its JSON reply."""
        done = self.engine.run("exec", "-i", self.name, "python3", "-I", "-c", AGENT, *map(str, argv),
                               data=data, timeout=timeout)
        return json.loads(done.stdout.strip().splitlines()[-1])

    def serving(self, case, port=PORT, start_seconds=20, settle_interval=1.0):
        """Start serving `case`; returns a handle whose stop() returns the summary."""
        spec = SERVER_CASES[case]
        served = ({"kind": "tls", "argv": server_argv(case, port)} if spec["kind"] == "tls"
                  else {"kind": "raw", "reply": spec["reply"]})
        command = [self.engine.docker, *self.engine.target, "exec", "-i", self.name, "python3", "-I", "-c", AGENT,
                   "serve", str(port), json.dumps(served)]
        child = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 env=self.engine.env)
        if not select.select([child.stdout], [], [], start_seconds)[0] or child.stdout.readline().strip() != b"ready":
            child.kill()
            child.communicate(timeout=5)
            self.settle(port, settle_interval)
            raise RuntimeError(f"interposer did not serve {case}")
        return _Serving(child, self, port)

    def settle(self, port, interval=1.0, seconds=15):
        """After a failed start: halt the serving agent (found by pid file or command line) until two
        consecutive halts find none, so an agent that started late, before its pid file, is caught
        too (Task 7 review m-6); then nothing may listen on the port."""
        deadline, quiet = time.monotonic() + seconds, 0
        while True:
            quiet = 0 if self.agent("halt", port)["halted"] else quiet + 1
            if quiet >= 2:
                break
            if time.monotonic() > deadline:
                raise RuntimeError(f"a serving agent for {port} kept appearing in the interposer")
            time.sleep(interval)
        self.idle(port)

    def idle(self, port=PORT):
        """Wait until nothing listens on `port` in the interposer (no server outlived its case)."""
        hexport = f":{port:04X} "
        deadline = time.monotonic() + 10
        while True:
            table = self.engine.output("exec", self.name, "cat", "/proc/net/tcp")
            if not any(hexport in row and row.split()[3] == "0A" for row in table.splitlines()[1:]):
                return
            if time.monotonic() > deadline:
                raise RuntimeError(f"a server still listens on {port} in the interposer")
            time.sleep(0.2)

    def secrets(self):
        """Key material in the tmpfs, read for the sentinel check only (never printed)."""
        return self.agent("secrets")


class _Serving:
    """A serving agent. Killing the local `docker exec` client does not end the agent inside the
    interposer, so a peer that does not stop is also halted there (re-review n-3) and its port must
    then be idle."""

    def __init__(self, child, owner, port):
        self.child, self.owner, self.port = child, owner, port

    def stop(self, timeout=40):
        try:
            stdout, _ = self.child.communicate(b"stop\n", timeout=timeout)
        except subprocess.TimeoutExpired:
            self.child.kill()
            self.child.communicate(timeout=10)
            self.owner.agent("halt", self.port)
            self.owner.idle(self.port)
            raise RuntimeError("interposer peer did not stop; it was killed and halted") from None
        if self.child.returncode != 0:
            raise RuntimeError(f"interposer peer exit {self.child.returncode}")
        return json.loads(stdout.strip().splitlines()[-1])


AGENT = r'''
import base64, json, os, re, secrets, select, socket, struct, subprocess, sys, threading, time
WORK = "/work"
PKI = WORK + "/pki"
OPENSSL = "/opt/framework-pq/openssl-server/bin/openssl"
PACKER = "/opt/framework-stage/prefix/bin/framework-pq-pack-generation"
DNS = "interposer.db.test"
TRANSCRIPT_LINES = 600
STARTUP = @STARTUP@
RECEIVED_ALERT = @ALERT@


def path(name, ext="pem"):
    return f"{PKI}/{name}.{ext}"


def ssl(*argv, data=None):
    done = subprocess.run([OPENSSL, *map(str, argv)], input=data, capture_output=True, timeout=30)
    if done.returncode:
        raise SystemExit("openssl " + str(argv[0]) + " failed")
    return done.stdout


def key(name, algorithm="ML-DSA-65"):
    if algorithm == "RSA":
        ssl("genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", path(name, "key"))
    else:
        ssl("genpkey", "-algorithm", algorithm, "-out", path(name, "key"))
    os.chmod(path(name, "key"), 0o600)


def extensions(profile, dns=DNS):
    if profile == "ca":
        return ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign,cRLSign",
                "subjectKeyIdentifier=hash", "authorityKeyIdentifier=keyid:always"]
    usage = "digitalSignature,keyEncipherment" if profile.startswith("rsa") else "digitalSignature"
    found = ["basicConstraints=critical,CA:FALSE", "keyUsage=critical," + usage, "subjectKeyIdentifier=hash",
             "authorityKeyIdentifier=keyid:always"]
    if profile.endswith("server"):
        found += ["extendedKeyUsage=serverAuth", "subjectAltName=DNS:" + dns]
    elif profile.endswith("server-cn-only"):
        found += ["extendedKeyUsage=serverAuth"]
    else:
        found += ["extendedKeyUsage=clientAuth"]
    return found


def root(name, cn, algorithm="ML-DSA-65"):
    key(name, algorithm)
    exts = ["basicConstraints=critical,CA:TRUE", "keyUsage=critical,keyCertSign,cRLSign", "subjectKeyIdentifier=hash"]
    ssl("req", "-new", "-x509", "-key", path(name, "key"), "-subj", "/CN=" + cn, "-days", "2",
        *[part for ext in exts for part in ("-addext", ext)], "-out", path(name))


def csr(name, cn, algorithm="ML-DSA-65"):
    key(name, algorithm)
    return ssl("req", "-new", "-key", path(name, "key"), "-subj", "/CN=" + cn, "-out", "/dev/stdout").decode()


def sign(name, issuer, profile, dns=DNS, expired=False):
    with open(path(name, "ext"), "w") as out:
        out.write("\n".join(extensions(profile, dns)) + "\n")
    dates = ["-not_before", "20200101000000Z", "-not_after", "20210101000000Z"] if expired else ["-days", "2"]
    ssl("req", "-new", "-key", path(name, "key"), "-subj", "/CN=" + CN[name], "-out", path(name, "csr"))
    ssl("x509", "-req", "-in", path(name, "csr"), "-CA", path(issuer), "-CAkey", path(issuer, "key"),
        "-set_serial", str(secrets.randbits(63)), "-extfile", path(name, "ext"), *dates, "-out", path(name))


def chain(name, *members):
    with open(path(name, "chain.pem"), "w") as out:
        for member in members:
            out.write(open(path(member)).read())


CN = {"good": DNS, "rsa-server": DNS, "rsa-anchored": DNS, "mixed-leaf": DNS, "wrong-dns": DNS, "cn-only": DNS,
      "expired": DNS, "untrusted": DNS, "chain6-leaf": DNS, "impostor": "standby-reader.db.test",
      "mixed-i44": "interposer-i44", "c-rsa-ca-leaf": "guard-client", "c-mixed-leaf": "guard-client",
      "c-untrusted": "guard-client", "p6-leaf": "p6-client", "p6-rsa-leaf": "p6-client",
      **{f"i{n}": f"interposer-i{n}" for n in range(1, 6)}}

# P2 client certificates signed by Host B's SQL client CA: name -> (CN, key algorithm, signing profile).
CLIENT_REQUESTS = {
    "c-good": ("guard-client", "ML-DSA-65", "client"),
    "c-rsa-leaf": ("guard-client", "RSA", "client"),
    "c-rsa-ca": ("p2-rsa-ca", "RSA", "ca"),
    "c-i44": ("p2-mixed-i44", "ML-DSA-44", "ca"),
    "c-expired": ("guard-client", "ML-DSA-65", "client-expired"),
    "c-wrong-eku": ("guard-client", "ML-DSA-65", "server"),
    "c-unmapped": ("unmapped-client", "ML-DSA-65", "client"),
    "c-other-role": ("framework-wal-receiver", "ML-DSA-65", "client"),
}


def pki():
    os.makedirs(PKI, mode=0o700)
    os.makedirs(WORK + "/run", mode=0o700)
    root("ca", "interposer-ca")
    root("other-ca", "interposer-other-ca")
    root("rsa-root", "interposer-rsa-root", "RSA")
    for name in ("good", "wrong-dns", "cn-only", "expired", "impostor", "mixed-leaf", "chain6-leaf", "rsa-anchored",
                 "untrusted"):
        key(name)
    key("rsa-server", "RSA")
    key("mixed-i44", "ML-DSA-44")
    sign("good", "ca", "server")
    sign("rsa-server", "ca", "rsa-server")
    sign("rsa-anchored", "rsa-root", "server")
    sign("wrong-dns", "ca", "server", dns="other.db.test")
    sign("cn-only", "ca", "server-cn-only")
    sign("expired", "ca", "server", expired=True)
    sign("untrusted", "other-ca", "server")
    sign("impostor", "ca", "server", dns="standby-reader.db.test")
    sign("mixed-i44", "ca", "ca")
    sign("mixed-leaf", "mixed-i44", "server")
    issuer = "ca"
    for n in range(1, 6):
        key(f"i{n}")
        sign(f"i{n}", issuer, "ca")
        issuer = f"i{n}"
    sign("chain6-leaf", "i5", "server")
    chain("rsa-root", "rsa-root")
    chain("mixed-i44", "mixed-i44")
    chain("other-ca", "other-ca")
    chain("chain6", "i5", "i4", "i3", "i2", "i1")
    ssl("x509", "-in", path("ca"), "-outform", "DER", "-out", path("ca", "der"))
    requests = {name: {"csr": csr(name, cn, algorithm), "expired": profile.endswith("-expired"),
                       "ext": "\n".join(extensions(profile.replace("-expired", ""), dns="guard-client.db.test")) + "\n"}
                for name, (cn, algorithm, profile) in CLIENT_REQUESTS.items()}
    return {"anchor": base64.b64encode(open(path("ca", "der"), "rb").read()).decode(), "requests": requests}


def install(name):
    data = sys.stdin.buffer.read(65537)
    if not data or len(data) > 65536 or b"-----BEGIN CERTIFICATE-----" not in data:
        raise SystemExit("not a certificate")
    with open(path(name), "wb") as out:
        out.write(data)
    return {"installed": name}


def finish_clients():
    key("c-rsa-ca-leaf")
    sign("c-rsa-ca-leaf", "c-rsa-ca", "client")
    chain("c-rsa-ca", "c-rsa-ca")
    key("c-mixed-leaf")
    sign("c-mixed-leaf", "c-i44", "client")
    chain("c-i44", "c-i44")
    key("c-untrusted")
    sign("c-untrusted", "other-ca", "client")
    return {"finished": True}


def summary(texts, outputs, errors):
    lines = [line for text in texts for line in text.splitlines()
             if line.startswith(("<<< TLS", ">>> TLS")) and "RecordHeader" not in line and "InnerContent" not in line]
    data = b"".join(outputs)
    text = data.decode("latin1")
    negotiated = {}
    for label, pattern in (("protocol", r"Protocol version: (\S+)"), ("cipher", r"CIPHER is (\S+)"),
                           ("group", r"Shared groups: (\S+)"), ("peer_signature", r"Peer signature type: (\S+)"),
                           ("alpn", r"ALPN protocols selected: (\S+)")):
        found = re.search(pattern, text)
        if found:
            negotiated[label] = found.group(1)
    reasons = sorted({m.group(1) for m in re.finditer(r":error:[0-9A-F]+:SSL routines:\w+:([a-z ]+)", "".join(errors))})
    return {"transcript": lines[:TRANSCRIPT_LINES], "truncated": len(lines) > TRANSCRIPT_LINES,
            "startup": int(re.search(STARTUP, data, re.S) is not None), "negotiated": negotiated,
            "server_errors": reasons[:4], "attempts": len(texts)}


def serve_tls(argv_of):
    """Serve one s_server per connection until told to stop. The `-msg` transcript goes to the
    server's unbuffered standard output with what it receives; nothing is written to a file."""
    stop = threading.Event()
    texts, outputs, errors, failures = [], [], [], []
    state = {"ready": False}

    def drain(stream, sink):
        while True:
            chunk = stream.read1(65536)
            if not chunk:
                return
            sink.append(chunk)

    def loop():
        attempt = 0
        while not stop.is_set():
            child = subprocess.Popen(["stdbuf", "-o0", *argv_of(attempt)], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            out, err = [], []
            readers = [threading.Thread(target=drain, args=(child.stdout, out), daemon=True),
                       threading.Thread(target=drain, args=(child.stderr, err), daemon=True)]
            for reader in readers:
                reader.start()
            deadline = time.monotonic() + 10
            while b"ACCEPT" not in b"".join(out) and time.monotonic() < deadline and child.poll() is None:
                time.sleep(0.02)
            listening = b"ACCEPT" in b"".join(out)
            state["ready"] = True
            while child.poll() is None and not stop.is_set():
                time.sleep(0.05)
            if child.poll() is None and b"<<< TLS" in b"".join(out):
                grace = time.monotonic() + 8
                while child.poll() is None and time.monotonic() < grace:
                    time.sleep(0.05)
            if child.poll() is None:
                child.kill()
            child.wait()
            for reader in readers:
                reader.join(timeout=2)
            data = b"".join(out)
            if not listening:
                failures.append(b"".join(err).decode("latin1")[-200:])
                time.sleep(0.2)
            elif b"<<< TLS" in data:
                texts.append(data.decode("latin1"))
                outputs.append(data)
                errors.append(b"".join(err).decode("latin1"))
            attempt += 1
    worker = threading.Thread(target=loop, daemon=True)
    worker.start()
    while not state["ready"]:
        time.sleep(0.02)
    print("ready", flush=True)
    sys.stdin.readline()
    stop.set()
    worker.join(timeout=30)
    if worker.is_alive():
        raise SystemExit("the server did not stop")
    result = summary(texts, outputs, errors)
    result["start_failures"] = len(failures)
    return result


def records(data):
    """TLS records in `data` as (content type, length); stops at a partial or non-TLS record."""
    found, at = [], 0
    while at + 5 <= len(data) and data[at] in (20, 21, 22, 23) and data[at + 1] == 3:
        length = struct.unpack("!H", data[at + 3:at + 5])[0]
        found.append((data[at], length))
        at += 5 + length
    return found, at


def serve_raw(reply, port):
    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind(("0.0.0.0", port))
    listener.listen(4)
    print("ready", flush=True)
    sessions = []
    while True:
        ready = select.select([listener, sys.stdin], [], [], 0.2)[0]
        if sys.stdin in ready:
            sys.stdin.readline()
            break
        if listener not in ready:
            continue
        conn, _ = listener.accept()
        started, data, closed = time.monotonic(), b"", None
        conn.settimeout(0.2)
        replied = False
        while time.monotonic() - started < 25:
            try:
                chunk = conn.recv(65536)
            except socket.timeout:
                chunk = None
            if chunk == b"":
                closed = round(time.monotonic() - started, 1)
                break
            if chunk:
                data += chunk
            if data and not replied and reply != "stall":
                replied = True
                if reply == "N":
                    conn.sendall(b"N")
                else:
                    body = b"SFATAL\x00C08P01\x00Minvalid length of startup packet\x00\x00"
                    conn.sendall(b"E" + struct.pack("!I", len(body) + 4) + body)
        conn.close()
        found, consumed = records(data)
        hello = bool(found) and found[0][0] == 22 and data[5:6] == b"\x01"
        later = found[1:] if hello else found
        sessions.append({"hello": hello, "later_handshake_or_data": sum(1 for kind, _ in later if kind in (22, 23)),
                         "later_alerts": sum(1 for kind, _ in later if kind == 21),
                         "unparsed": len(data) - consumed, "closed_after": closed,
                         "startup": int(re.search(STARTUP, data, re.S) is not None)})
    return {"sessions": sessions[:8], "attempts": len(sessions)}


def client(case):
    """P2: one raw PostgreSQL login to Host A from this address, the StartupMessage and a business
    query pipelined, then Terminate."""
    material = {"control": ("c-good", None), "RSA client leaf": ("c-rsa-leaf", None),
                "RSA client CA": ("c-rsa-ca-leaf", "c-rsa-ca"),
                "extra RSA certificate in the presented list": ("c-good", "rsa-root"),
                "mixed ML-DSA-44 issuer": ("c-mixed-leaf", "c-i44"), "expired leaf": ("c-expired", None),
                "wrong EKU": ("c-wrong-eku", None), "untrusted issuer": ("c-untrusted", None),
                "missing client certificate": (None, None), "unmapped DN": ("c-unmapped", None),
                "DN mapped to another role": ("c-other-role", None)}[case]
    leaf, extra = material
    argv = [OPENSSL, "s_client", "-quiet", "-verify_return_error", "-verify_hostname", "wal-primary.db.test",
            "-CAfile", path("host-a-ca"), "-connect", "172.30.249.10:55432", "-servername", "wal-primary.db.test",
            "-tls1_3", "-groups", "MLKEM768", "-sigalgs", "mldsa65",
            "-ciphersuites", "TLS_AES_256_GCM_SHA384", "-alpn", "postgresql", "-msg", "-msgfile", WORK + "/run/client.msg"]
    if leaf:
        argv += ["-cert", path(leaf), "-key", path(leaf, "key")]
    if extra:
        argv += ["-cert_chain", path(extra, "chain.pem")]
    params = b"user\x00fw_guard_reader\x00database\x00postgres\x00\x00"
    query = b"SELECT marker FROM public.fw_guard_observation WHERE marker = 'qualified'\x00"
    data = (struct.pack("!II", len(params) + 8, 196608) + params + b"Q" + struct.pack("!I", len(query) + 4) + query
            + b"X" + struct.pack("!I", 4))
    if os.path.exists(WORK + "/run/client.msg"):
        os.unlink(WORK + "/run/client.msg")
    done = subprocess.run(argv, input=data, capture_output=True, timeout=20)
    out = done.stdout
    if out.startswith(b"R\x00\x00\x00\x08\x00\x00\x00\x00"):
        outcome, state = "login", None
    elif out.startswith(b"E"):
        found = re.search(rb"\x00C([0-9A-Z]{5})\x00", b"\x00" + out[5:])
        outcome, state = "role_denied", found.group(1).decode() if found else None
    elif not out and done.returncode:
        outcome, state = "tls_denied", None
    else:
        outcome, state = "unclassified", None
    message = re.search(rb"\x00M([^\x00]{1,160})\x00", b"\x00" + out[5:]) if outcome == "role_denied" else None
    sent = open(WORK + "/run/client.msg").read() if os.path.exists(WORK + "/run/client.msg") else ""
    presented = [int(length, 16) for length in
                 re.findall(r"(?m)^>>> TLS [0-9.]+, Handshake \[length ([0-9a-f]+)\], (?:Compressed)?Certificate$", sent)]
    rows = len(re.findall(rb"D\x00\x00\x00", out)) if outcome == "login" else 0
    return {"outcome": outcome, "sqlstate": state, "message": message.group(1).decode("latin1") if message else None,
            "client_certificate_sent": any(length > 8 for length in presented), "rows": rows,
            "alerts": re.findall(RECEIVED_ALERT, sent, re.M)[:4]}


def pack():
    """P6: the packer refuses RSA input and a non-canonical address and writes nothing."""
    root("p6-client-ca", "p6-client-ca")
    key("p6-leaf")
    sign("p6-leaf", "p6-client-ca", "client")
    key("p6-rsa-leaf", "RSA")
    sign("p6-rsa-leaf", "p6-client-ca", "rsa-client")
    for name in ("p6-client-ca", "p6-leaf", "p6-rsa-leaf", "rsa-root"):
        ssl("x509", "-in", path(name), "-outform", "DER", "-out", path(name, "der"))
    for name in ("p6-leaf", "p6-rsa-leaf"):
        ssl("pkcs8", "-topk8", "-nocrypt", "-in", path(name, "key"), "-outform", "DER", "-out", path(name, "pk8"))
        os.chmod(path(name, "pk8"), 0o600)
    for name in ("ca", "p6-client-ca", "p6-leaf", "p6-rsa-leaf", "rsa-root"):
        os.chmod(path(name, "der"), 0o600)
    base = {"--sequence": "1", "--address": "172.30.249.13", "--port": "5432", "--dns": DNS,
            "--role": "fw_guard_reader", "--database": "postgres", "--client-cn": "p6-client",
            "--server-ca": path("ca", "der"), "--client-ca": path("p6-client-ca", "der"),
            "--client-cert": path("p6-leaf", "der"), "--client-key": path("p6-leaf", "pk8")}
    cases = {"control": {}, "RSA server CA": {"--server-ca": path("rsa-root", "der")},
             "RSA client CA": {"--client-ca": path("rsa-root", "der")},
             "RSA client certificate": {"--client-cert": path("p6-rsa-leaf", "der")},
             "RSA client key": {"--client-key": path("p6-rsa-leaf", "pk8")},
             "non-canonical address": {"--address": "172.30.249.013"}}
    results = {}
    for index, (name, changes) in enumerate(cases.items()):
        output = f"{WORK}/run/packed-{index}"
        argv = [PACKER]
        for option, value in (base | changes).items():
            argv += [option, value]
        done = subprocess.run(argv + ["--output", output], capture_output=True, text=True, timeout=20)
        results[name] = {"exit": done.returncode, "stdout": "digest" if re.fullmatch(r"[0-9a-f]{96}\n", done.stdout)
                         else len(done.stdout), "stderr": done.stderr.strip(), "output": os.path.exists(output)}
        if os.path.exists(output):
            os.unlink(output)
    return results


def secret_material():
    found = {}
    for name in sorted(os.listdir(PKI)) if os.path.isdir(PKI) else []:
        if name.endswith((".key", ".pk8")):
            raw = open(f"{PKI}/{name}", "rb").read()
            text = raw.decode("ascii", "ignore")
            if "-----BEGIN" in text:
                found[name] = "".join(l for l in text.splitlines() if l and not l.startswith("-----"))
            else:
                found[name] = base64.b64encode(raw).decode()
    return found


def serving_pid(port):
    return WORK + "/serve-" + str(port) + ".pid"


def serving_agents(port):
    """Serving agents for `port` found by command line (python3 -I -c AGENT serve PORT ...), so one
    that has not yet written its pid file is found too."""
    found = []
    for entry in os.listdir("/proc"):
        if entry.isdigit() and int(entry) != os.getpid():
            try:
                with open("/proc/" + entry + "/cmdline", "rb") as source:
                    argv = source.read().split(b"\0")
            except OSError:
                continue
            if len(argv) >= 6 and argv[1:3] == [b"-I", b"-c"] and argv[4:6] == [b"serve", str(port).encode()]:
                found.append(int(entry))
    return found


def halt(port):
    """Kill every serving agent for `port` (by pid file and by command line) and every process
    under it (its s_server), found by parent pid in /proc."""
    roots = set(serving_agents(port))
    try:
        with open(serving_pid(port)) as found:
            roots.add(int(found.read()))
    except (OSError, ValueError):
        pass
    if not roots:
        return {"halted": 0}
    parents = {}
    for entry in os.listdir("/proc"):
        if entry.isdigit():
            try:
                with open("/proc/" + entry + "/stat") as stat:
                    parents[int(entry)] = int(stat.read().rsplit(")", 1)[1].split()[1])
            except (OSError, ValueError, IndexError):
                continue
    victims, frontier = [], [root for root in roots if root in parents]
    while frontier:
        pid = frontier.pop()
        victims.append(pid)
        frontier += [child for child, parent in parents.items() if parent == pid]
    for pid in victims:
        try:
            os.kill(pid, 9)
        except OSError:
            pass
    try:
        os.unlink(serving_pid(port))
    except OSError:
        pass
    return {"halted": len(victims)}


def main():
    command = sys.argv[1]
    if command == "pki":
        result = pki()
    elif command == "install":
        result = install(sys.argv[2])
    elif command == "finish-clients":
        result = finish_clients()
    elif command == "serve":
        port, spec = int(sys.argv[2]), json.loads(sys.argv[3])
        marker = serving_pid(port)
        with open(marker, "w") as out:
            out.write(str(os.getpid()))
        try:
            if spec["kind"] == "tls":
                result = serve_tls(lambda attempt: [part.replace("{attempt}", str(attempt)) for part in spec["argv"]])
            else:
                result = serve_raw(spec["reply"], port)
        finally:
            os.unlink(marker)
    elif command == "halt":
        result = halt(int(sys.argv[2]))
    elif command == "client":
        result = client(sys.argv[2])
    elif command == "pack":
        result = pack()
    elif command == "secrets":
        result = secret_material()
    else:
        raise SystemExit(2)
    print(json.dumps(result), flush=True)
'''

AGENT = (AGENT.replace("@STARTUP@", repr(_STARTUP.pattern)).replace("@ALERT@", repr(_RECEIVED_ALERT.pattern))
         + "\nmain()\n")
