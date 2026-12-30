"""Offline checks for the postgres-04 negative matrix (hosts_postgres04.py) and the interposer (interposer.py).

No container engine is contacted. The matrix is compared with the spec's P2 and P3 rows, each
negative must carry its expected facts and observation channel, the interposer's server
configurations, transcript and login parsers are checked on recorded text, and its container
arguments and isolation check are checked against planted faults.
"""
import json
from pathlib import Path
import re
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "test/pq_postgres"))
sys.path.insert(0, str(ROOT / "test/pq_sql_server"))
import hosts_postgres04 as p04  # noqa: E402
import interposer  # noqa: E402

FAILURES = []
SPEC = ROOT / "docs/superpowers/specs/2026-12-07-postgres-container-hosts-design.md"
IMAGE = "sha256:" + "ab" * 32


def check(condition, description):
    print(("ok   " if condition else "FAIL ") + description)
    if not condition:
        FAILURES.append(description)


def spec_cases(row):
    """The case list of a P-row, read from the spec table."""
    line = next(line for line in SPEC.read_text().splitlines() if line.startswith(f"| {row} |"))
    cell = line.split("|")[3]
    listed = cell.split(" of: " if row == "P2" else " each of: ", 1)[1].split(". ", 1)[0]
    listed = listed.replace(", and ", ", ").replace(" and DN mapped", ", DN mapped")
    return [item.strip().replace("`", "") for item in listed.split(",")]


def matrix():
    p2 = spec_cases("P2")
    p3 = spec_cases("P3")
    check(len(p2) == 10 and len(p3) == 17, f"the spec lists 10 P2 and 17 P3 cases ({len(p2)}, {len(p3)})")
    check(list(p04.SPEC_P2) == p2, f"the P2 matrix is the spec's list, in order ({p04.SPEC_P2} != {p2})")
    check(list(p04.SPEC_P3) == p3, f"the P3 matrix is the spec's list, in order ({p04.SPEC_P3} != {p3})")
    rows = {}
    for row, name, expected, channel in p04.NEGATIVES:
        rows.setdefault(row, []).append(name)
        check(bool(expected) and bool(channel), f"{name}: an expected refusal and an observation channel")
    check(rows.get("P2") == [f"P2 {case}" for case in p2], "every P2 case is a negative, named after the spec")
    check(rows.get("P3") == [f"P3 {case}" for case in p3], "every P3 case is a negative, named after the spec")
    for row in ("P4", "P5", "P6"):
        check(bool(rows.get(row)), f"{row} has negatives")
    p4 = rows.get("P4", [])
    check(any("Host A bundle aimed at Host B" in n for n in p4) and any("Host B bundle aimed at Host A" in n for n in p4)
          and any("IP takeover" in n for n in p4), "P4 crosses both endpoints and takes over Host B's address")
    p5 = " ".join(rows.get("P5", []))
    for clause in ("rotation", "revoke", "restarted", "CRL", "COMMIT"):
        check(clause in p5, f"P5 covers {clause}")
    p6 = " ".join(rows.get("P6", []))
    for clause in ("helper digest", "RSA server CA", "RSA client CA", "RSA client certificate", "RSA client key",
                   "non-canonical address"):
        check(clause in p6, f"P6 covers {clause}")
    names = [name for _, name, _, _ in p04.NEGATIVES]
    check(len(names) == len(set(names)), "negative names are unique")
    check(set(names) | set(p04.CONTROLS) == set(p04.EXPECTED_EVIDENCE) and not set(names) & set(p04.CONTROLS),
          "every negative and control has expected facts, and every expected witness is one of them")
    for name in rows.get("P2", []):
        facts = p04.EXPECTED_EVIDENCE[name]
        check(facts.get("authorized") == 0 and facts.get("statements") == 0 and facts.get("receipts") == 1
              and facts.get("outcome") in ("tls_denied", "role_denied"),
              f"{name}: one refused session, no guard authorization and no business query ({facts})")
    for name in rows.get("P3", []):
        facts = p04.EXPECTED_EVIDENCE[name]
        check(facts.get("client_certificate") == 0 and facts.get("client_verify") == 0 and facts.get("startup") == 0
              and facts.get("outcome") == "refused", f"{name}: zero client proof and no StartupMessage ({facts})")
    stall = p04.EXPECTED_EVIDENCE["P3 stall"]
    check(stall.get("deadline") is True and stall.get("orphans") == 0, f"the stall reaches the deadline with no orphan ({stall})")
    # Review m-1: the helper speaks direct TLS, so a raw `N` reply is not refused at once; the
    # session ends at the helper deadline, and it must leave no orphan either.
    n_reply = p04.EXPECTED_EVIDENCE["P3 N to an SSLRequest"]
    check(n_reply.get("deadline") is True and n_reply.get("orphans") == 0,
          f"the N reply is closed by the helper deadline with no orphan ({n_reply})")
    check(set(p04.DEADLINE_CASES) == {"N to an SSLRequest", "stall"}, f"deadline cases ({p04.DEADLINE_CASES})")
    control = p04.EXPECTED_EVIDENCE[p04.P3_CONTROL]
    check(control.get("client_certificate") == 1 and control.get("client_verify") == 1 and control.get("startup") == 1,
          "the interposer's positive control requires the helper's proof and StartupMessage")
    p2control = p04.EXPECTED_EVIDENCE[p04.P2_CONTROL]
    check(p2control.get("outcome") == "login" and p2control.get("authorized") == 1 and p2control.get("statements") == 1,
          "the P2 control logs in and runs the pipelined business query, so its absence in a refusal means something")
    check(set(p04.ROWS) == {f"P{i}" for i in range(7)}, "rows P0-P6")
    packer = [name for name in p04.EXPECTED_EVIDENCE if name.startswith("P6 packer ") and "control" not in name]
    check(len(packer) == 5 and all(p04.EXPECTED_EVIDENCE[name] == {"exit": 1, "stdout": 0, "stderr":
                                   "Generation file refused", "output": False} for name in packer),
          "each packer refusal expects exit 1, no standard output and no output file")


def server_configurations():
    cases = interposer.SERVER_CASES
    tls_cases = {name for name, case in cases.items() if case["kind"] == "tls"}
    raw_cases = {name for name, case in cases.items() if case["kind"] == "raw"}
    check(raw_cases == {"plaintext PostgreSQL", "N to an SSLRequest", "stall"}, f"three raw peers ({raw_cases})")
    check(set(p04.SPEC_P3) <= set(cases) and interposer.VALID in cases and interposer.IMPOSTOR in cases,
          "every P3 case, the positive control and the takeover impostor have a server configuration")
    for name in sorted(tls_cases):
        argv = interposer.server_argv(name, 5432)
        joined = " ".join(argv)
        check(argv[1] == "s_server" and "-msg" in argv and "-msgfile" not in argv and "-naccept" in argv
              and all(v.startswith(interposer.WORK + "/") for v in (argv[argv.index("-cert") + 1],
                                                                     argv[argv.index("-key") + 1])),
              f"{name}: s_server writes its transcript to the agent and keeps its material under {interposer.WORK}")
        check("-verify" in argv and argv[argv.index("-verify") + 1] == "1", f"{name}: the server asks for a client certificate")
        if name == "TLS 1.2-only":
            check("-tls1_2" in argv and "-tls1_3" not in argv, f"{name}: TLS 1.2 only")
        else:
            check("-tls1_3" in argv, f"{name}: TLS 1.3")
        groups = argv[argv.index("-groups") + 1] if "-groups" in argv else None
        want = {"X25519-only": "X25519", "hybrid-only": "X25519MLKEM768"}.get(name, "MLKEM768")
        check(groups == want, f"{name}: groups {groups} == {want}")
        suite = argv[argv.index("-ciphersuites") + 1] if "-ciphersuites" in argv else None
        check(suite == ("TLS_AES_128_GCM_SHA256" if name == "wrong suite" else "TLS_AES_256_GCM_SHA384")
              or name == "TLS 1.2-only", f"{name}: cipher suite {suite}")
        check(("-alpn" in argv) == (name != "missing ALPN"), f"{name}: ALPN offered unless the case removes it")
        check("rsa" not in joined.lower() or name in ("RSA leaf",) or "rsa" in cases[name].get("chain", ""),
              f"{name}: RSA material only where the case names it")
    check(interposer.server_argv("RSA leaf", 5432)[interposer.server_argv("RSA leaf", 5432).index("-key") + 1]
          .endswith("rsa-server.key"), "the RSA leaf case serves the RSA key")


POSITIVE = """<<< TLS 1.3, Handshake [length 054e], ClientHello
>>> TLS 1.3, Handshake [length 049a], ServerHello
>>> TLS 1.3, Handshake [length 0018], CertificateRequest
>>> TLS 1.3, Handshake [length 15ae], Certificate
>>> TLS 1.3, Handshake [length 0cf5], CertificateVerify
>>> TLS 1.3, Handshake [length 0034], Finished
<<< TLS 1.2, RecordHeader [length 0005]
<<< TLS 1.3, Handshake [length 2a5d], CompressedCertificate
<<< TLS 1.3, Handshake [length 0cf5], CertificateVerify
<<< TLS 1.3, Handshake [length 0034], Finished
"""
EMPTY_CERTIFICATE = """<<< TLS 1.3, Handshake [length 054e], ClientHello
>>> TLS 1.3, Handshake [length 049a], ServerHello
<<< TLS 1.3, Handshake [length 0008], Certificate
<<< TLS 1.3, Handshake [length 0034], Finished
"""
REFUSED = """<<< TLS 1.3, Handshake [length 054e], ClientHello
>>> TLS 1.3, Handshake [length 049a], ServerHello
>>> TLS 1.3, Handshake [length 15ae], Certificate
>>> TLS 1.3, Handshake [length 0cf5], CertificateVerify
>>> TLS 1.3, Handshake [length 0034], Finished
<<< TLS 1.3, Alert [length 0002], fatal bad_certificate
"""


def transcripts():
    positive = interposer.handshake_counts(POSITIVE)
    check(positive == {"client_hello": 1, "server_hello": 1, "client_certificate": 1, "client_empty_certificate": 0,
                       "client_verify": 1, "client_finished": 1, "client_alerts": 0},
          f"a completed mutual handshake counts the client's proof ({positive})")
    empty = interposer.handshake_counts(EMPTY_CERTIFICATE)
    check(empty["client_certificate"] == 0 and empty["client_empty_certificate"] == 1 and empty["client_verify"] == 0,
          f"an empty client Certificate is not proof ({empty})")
    refused = interposer.handshake_counts(REFUSED)
    check(refused["client_certificate"] == 0 and refused["client_verify"] == 0 and refused["client_finished"] == 0
          and refused["client_alerts"] == 1 and refused["server_hello"] == 1,
          f"a refusal after the server's flight shows no client proof ({refused})")
    check(interposer.handshake_counts("")["client_hello"] == 0, "an empty transcript counts nothing")
    startup = b"\x00\x00\x00\x29\x00\x03\x00\x00user\x00fw_guard_reader\x00database\x00postgres\x00\x00"
    check(interposer.startup_seen(b"ACCEPT\n" + startup + b"\nDONE"), "a StartupMessage in the server output is seen")
    check(not interposer.startup_seen(b"ACCEPT\nverify depth is 1\nDONE\n"), "no StartupMessage in a refusal")
    check(not interposer.startup_seen(b"\x00\x00\x00\x08\x04\xd2\x16\x2f"), "an SSLRequest is not a StartupMessage")
    login = b"R\x00\x00\x00\x08\x00\x00\x00\x00" + b"S\x00\x00\x00\x05x" + b"C\x00\x00\x00\x0dSELECT 1\x00"
    check(interposer.classify_login(login, 0) == ("login", None), "AuthenticationOk is a login")
    error = b"E\x00\x00\x00\x30SFATAL\x00C28000\x00Mconnection requires a valid client certificate\x00\x00"
    check(interposer.classify_login(error, 0) == ("role_denied", "28000"), "an ErrorResponse at login is role_denied")
    check(interposer.classify_login(b"", 1) == ("tls_denied", None), "no bytes and a failed client is tls_denied")
    check(interposer.classify_login(b"garbage", 0)[0] == "unclassified", "anything else is unclassified")
    check(interposer.classify_login(b"", 0)[0] == "unclassified", "no bytes from a client that succeeded is unclassified")


class Hosts:
    prefix = "fw-pq-hosts-0123456789ab"
    network = prefix + "-net"
    token = "0123456789ab" * 2
    label = f"{interposer.LABEL_KEY}={token}"
    read_only = {"/opt/framework-pq": "fw-pq-native-0123456789abcdef", "/opt/framework-stage": "fw-pq-stage-0123456789ab-dev"}


def inspected(name, address, faults=()):
    mounts = [{"Type": "volume", "Name": volume, "Destination": dest, "RW": "writable" in faults and dest.endswith("stage")}
              for dest, volume in Hosts.read_only.items()]
    if "work_volume" in faults:
        mounts.append({"Type": "volume", "Name": "x", "Destination": "/qa", "RW": True})
    if "duplicate_mount" in faults:
        mounts.append(dict(mounts[0]))
    networks = {Hosts.network: {"IPAddress": "172.30.249.99" if "address" in faults else address}}
    if "second_network" in faults:
        networks["bridge"] = {"IPAddress": "172.17.0.2"}
    return {"Name": "/" + name,
            "Config": {"Labels": {} if "label" in faults else {interposer.LABEL_KEY: Hosts.token}, "User": "65534:65534"},
            "HostConfig": {"ReadonlyRootfs": "rootfs" not in faults, "Tmpfs": {interposer.WORK: "rw", "/tmp": "rw"},
                           "CapDrop": [] if "caps" in faults else ["ALL"], "SecurityOpt": ["no-new-privileges"],
                           "Privileged": False, "PortBindings": {}, "PublishAllPorts": "published" in faults,
                           "Binds": None, "RestartPolicy": {"Name": "no"}},
            "NetworkSettings": {"Networks": networks, "Ports": {}}, "Mounts": mounts}


def container():
    argv = interposer.create_args(Hosts, IMAGE, interposer.ADDRESS, "interposer")
    joined = " ".join(argv)
    check(argv[:2] == ["container", "create"] and "--pull=never" in argv and IMAGE in argv and "--read-only" in argv
          and argv[argv.index("--ip") + 1] == interposer.ADDRESS and argv[argv.index("--network") + 1] == Hosts.network
          and Hosts.label in argv and "ALL" in argv and "no-new-privileges" in joined,
          "the interposer is created read-only, from the exact image, on the fixture bridge at its address, labelled")
    tmpfs = argv[argv.index("--tmpfs") + 1]
    check(tmpfs.startswith(interposer.WORK + ":") and "uid=65534" in tmpfs and "size=" in tmpfs,
          f"its only writable storage is a bounded tmpfs at {interposer.WORK} ({tmpfs})")
    mounts = [argv[i + 1] for i, item in enumerate(argv) if item == "--mount"]
    check(len(mounts) == 2 and all(m.endswith(",readonly") and "type=volume" in m for m in mounts)
          and "type=bind" not in joined and "/qa" not in joined, "no work volume: only the read-only artifact volumes")
    name = Hosts.prefix + "-interposer"
    check(interposer.check_inspect(inspected(name, interposer.ADDRESS), Hosts, interposer.ADDRESS) == [],
          "a correct interposer passes its isolation check")
    for fault in ("writable", "work_volume", "duplicate_mount", "address", "second_network", "label", "rootfs", "caps", "published"):
        problems = interposer.check_inspect(inspected(name, interposer.ADDRESS, (fault,)), Hosts, interposer.ADDRESS)
        check(bool(problems), f"the isolation check refuses the planted fault {fault}")


def agent_material():
    source = interposer.AGENT
    check("/qa" not in source and "/fence-writer" not in source, "the agent never names a work or socket volume")
    for match in re.finditer(r'"-out", *([^,)]+)', source):
        check("path(" in match.group(1) or "WORK" in match.group(1) or "/work" in match.group(1)
              or match.group(1).strip() == '"/dev/stdout"',
              f"agent output {match.group(1)} stays under the tmpfs")
    check("PRIVATE KEY" not in source.replace('"PRIVATE KEY"', ""), "the agent prints no key marker")
    compile(source, "interposer-agent", "exec")
    check(True, "the agent source compiles")


def sessions():
    peer = "172.30.249.11"
    log = (f"1.0 00000 [unknown] s1 LOG:  connection received: host={peer} port=1\n"
           "1.1 08P01 [unknown] s1 LOG:  could not accept SSL connection: tlsv1 alert unknown ca\n"
           f"2.0 00000 [unknown] s2 LOG:  connection received: host={peer} port=2\n"
           "2.1 28000 fw_guard_reader s2 FATAL:  connection requires a valid client certificate\n"
           f"3.0 00000 [unknown] s3 LOG:  connection received: host={peer} port=3\n"
           "3.1 00000 fw_guard_reader s3 LOG:  FWPQ installed SQL guard authorized\n"
           "3.2 00000 fw_guard_reader s3 LOG:  statement: SELECT marker FROM public.fw_guard_observation\n"
           "4.0 00000 [unknown] s4 LOG:  connection received: host=[local]\n"
           "4.1 00000 fw_admin s4 LOG:  statement: SELECT 1\n")
    facts = p04.session_facts(log, {peer})
    check(facts == {"receipts": 3, "tls_refused": 1, "fatal": 1, "authorized": 1, "statements": 1, "unexpected": [],
                    "unaccounted": []}, f"sessions are classified by their own lines, Unix sessions excluded ({facts})")
    other = p04.session_facts(log.replace(f"host={peer} port=3", "host=172.30.249.12 port=3"), {peer})
    check(other["unexpected"] == ["172.30.249.12"], "a receipt from another peer is reported")
    silent = p04.session_facts(f"5.0 00000 [unknown] s5 LOG:  connection received: host={peer} port=5\n", {peer})
    check(silent["unaccounted"] == ["s5"], "a session with no outcome is unaccounted")


def window():
    expected = p04.EXPECTED_EVIDENCE["P5 rotation keeps admitted old work for up to 5 s"]
    lines = ["window-first", "window-renewed in-flight 0.05", "window-kept window", "window-next",
             "window-cut 1.8 timeout", "window-revoked", "clean"]
    good = p04.window_facts(lines, renewed_serial=True, short_active=True, backends=0, helpers=0)
    check(good == expected, f"a probe that keeps the short read and ends the long one by its statement timeout passes ({good})")
    check(expected.get("short_in_flight_at_takeover") is True,
          "the window requires the short read to be in flight when generation 2 takes over (review I-2)")
    for label, lines, active in (
            ("a cut after 9 s", ["window-renewed in-flight 0.05", "window-kept window", "window-cut 9.0 timeout"], True),
            ("admitted work cut by connection loss",
             ["window-renewed in-flight 0.05", "window-kept window", "window-cut 0.2 database"], True),
            ("a lost short read", ["window-renewed in-flight 0.05", "window-kept lost", "window-cut 1.8 timeout"], True),
            ("a short read that finished before the takeover (probe)",
             ["window-renewed resolved 1.60", "window-kept window", "window-cut 1.8 timeout"], True),
            ("a renewal line without the probe's in-flight report",
             ["window-renewed", "window-kept window", "window-cut 1.8 timeout"], True),
            ("a short read Host B no longer runs after the takeover",
             ["window-renewed in-flight 0.05", "window-kept window", "window-cut 1.8 timeout"], False)):
        facts = p04.window_facts(lines, renewed_serial=True, short_active=active, backends=0, helpers=0)
        check(facts != expected, f"{label} fails")


def partial():
    """Amendment 10: P5's 5 s bound is not exercised and P1 is partly observed, so the run never
    reports every row as a full pass."""
    check(set(p04.PARTIAL) == {"P1", "P5"} and all(p04.PARTIAL.values()), f"P1 and P5 are partial ({p04.PARTIAL})")
    check("5 s" in p04.PARTIAL.get("P5", "") and "not exercised" in p04.PARTIAL.get("P5", ""),
          "P5's reason names the unexercised 5 s bound")
    line = p04.pass_line("dev", list(p04.ROWS), ["noowners-socket"])
    check(line == "PARTIAL postgres04-container-hosts dev 5/7 full partial=P1,P5 residual=noowners-socket",
          f"the final line reports 5 full rows and P1, P5 partial ({line})")
    check(not line.startswith("PASS") and "7/7" not in line, "the final line is not a full pass")
    short = p04.pass_line("dev", [row for row in p04.ROWS if row != "P3"])
    check(short == "PARTIAL postgres04-container-hosts dev 4/7 full partial=P1,P5 missing=P3",
          f"a row that did not run is named ({short})")


def p1_sessions():
    """Review I-3/U-2: every admitted app session carries exactly one guard authorization line, and
    the typed query ran in an authorized session."""
    needle = "FWPQ installed standby reader guard authorized"
    log = ("1.0 00000 [unknown] 101 LOG:  connection received: host=172.30.249.12 port=1\n"
           f"1.1 00000 qualification_replica 101 LOG:  {needle}\n"
           "1.2 00000 qualification_replica 101 LOG:  execute <unnamed>: SELECT marker FROM public.fw_route_marker\n"
           "2.0 00000 [unknown] 102 LOG:  connection received: host=172.30.249.12 port=2\n"
           f"2.1 00000 qualification_replica 102 LOG:  {needle}\n")
    good = p04.p1_authorizations(log, {"101", "102"}, needle, "fw_route_marker")
    check(good == {"authorized": 1, "typed_query": True}, f"one authorization in each session ({good})")
    doubled = log.replace("2.1 00000 qualification_replica 102", "1.3 00000 qualification_replica 101")
    facts = p04.p1_authorizations(doubled, {"101", "102"}, needle, "fw_route_marker")
    check(facts["authorized"] != 1, f"two lines in one session and none in another fail ({facts})")
    unauthorized = log.replace(f"1.1 00000 qualification_replica 101 LOG:  {needle}\n", "")
    facts = p04.p1_authorizations(unauthorized, {"101", "102"}, needle, "fw_route_marker")
    check(facts["authorized"] != 1 and facts["typed_query"] is False,
          f"a typed query in a session without its authorization fails ({facts})")


def receive():
    """Review m-3: two probe lines that arrive in one read are both received at once."""
    import types
    script = "import sys, time; sys.stdout.write('first\\nsecond\\n'); sys.stdout.flush(); time.sleep(5)"
    ctx = types.SimpleNamespace(docker_cli=sys.executable, docker_target=["-I", "-c", script], docker_env=None)
    run = types.SimpleNamespace(command=lambda ctx, node, *argv: p04.Run.command(None, ctx, node, *argv))
    child, receive_line, _ = p04.Run.interactive(run, ctx, "node", [])
    try:
        got = [receive_line("first", 5), receive_line("second", 1)]
        check(got == ["first", "second"], f"both buffered lines are received ({got})")
    except AssertionError as error:
        check(False, f"both buffered lines are received ({error})")
    finally:
        child.kill()
        child.wait(timeout=10)


def serving():
    """Review m-4: a peer that does not stop is killed, and its failure never hides the probe's."""
    import subprocess

    class _Owner:
        def agent(self, *_argv, **_kw):
            return {"halted": 0}

        def idle(self, port=interposer.PORT):
            return None
    child = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(60)"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        interposer._Serving(child, _Owner(), interposer.PORT).stop(timeout=1)
        check(False, "a peer that does not stop raises")
    except RuntimeError:
        check(child.poll() is not None, "the peer that did not stop was killed")
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=10)

    class Stuck:
        def stop(self):
            raise RuntimeError("interposer peer exit 1")

    def probe():
        raise ValueError("the probe's own failure")
    try:
        p04.served(Stuck(), probe, lambda: None)
        check(False, "a failing probe raises")
    except ValueError:
        check(True, "the probe's failure is raised, not the peer's")
    except RuntimeError:
        check(False, "the peer's failure hid the probe's")

    class Fine:
        def stop(self):
            return {"sessions": []}
    check(p04.served(Fine(), lambda: "refused", lambda: None) == ("refused", {"sessions": []}),
          "a served case returns the probe's outcome and the peer's summary")


def alerts():
    """Review m-7: the P2 client reports the alerts it received, so the TLS refusals' causes are recorded."""
    sent = (">>> TLS 1.3, Handshake [length 0dd2], Certificate\n"
            "<<< TLS 1.3, Alert [length 0002], fatal certificate_expired\n"
            "<<< TLS 1.2, RecordHeader [length 0005]\n"
            ">>> TLS 1.3, Alert [length 0002], fatal decode_error\n")
    check(interposer.received_alerts(sent) == ["fatal certificate_expired"], "only alerts the client received")
    check(interposer.received_alerts("") == [], "no alert")
    check(repr(interposer._RECEIVED_ALERT.pattern) in interposer.AGENT, "the agent uses the same alert pattern")


def finish():
    import subprocess
    child = subprocess.Popen([sys.executable, "-I", "-c", "print('window-revoked'); print('clean')"],
                             stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    first = child.stdout.readline().decode().strip()
    code, rest, diagnostics = p04.Run.finish(None, child)
    check(first == "window-revoked" and (code, rest, diagnostics) == (0, "clean", 0),
          f"finish returns the output the line reader buffered ({first!r}, {rest!r})")


def p0():
    check(p04.TCP_GUARDS == {"test/test_postgres.ml": "configuration refuses every TCP form",
                             "test/test_native_endpoint.ml": "refuses a TCP host before libpq runs",
                             "test/test_policy.py": "class TcpBoundaryTests"}, "the P0 guards are named")
    for path, needle in p04.TCP_GUARDS.items():
        check(needle in (ROOT / path).read_text(), f"{path} still holds {needle!r}")
    check(p04.BOUNDARY_PATHS == ("lib/db/postgres.ml", "lib/postgresql_driver/"), "the P0 diff paths")


def partial_status():
    """Amendment 11 (re-review n-1): a PARTIAL run exits 1 under FRAMEWORK_CONTAINER_HOSTS=required, so
    an exit-code-only wrapper never reads it as a pass; PASS exits 0; the default mode reports it and exits 0."""
    line = p04.pass_line("dev", list(p04.ROWS), ["noowners-socket"])
    check(p04.final_status(line, required=True) == 1, "PARTIAL exits 1 in required mode")
    check(p04.final_status(line, required=False) == 0, "PARTIAL exits 0 in the default mode")
    passing = "PASS postgres04-container-hosts dev 7/7 full residual=noowners-socket"
    check(p04.final_status(passing, required=True) == 0 and p04.final_status(passing, required=False) == 0,
          "PASS exits 0 in both modes")
    check(p04.final_status("PASS-ish postgres04", required=True) == 1, "only a PASS line exits 0 in required mode")


def row_results():
    """The machine-readable rows (--result) say what the last line says: P1 and P5 partial, with reasons."""
    rows = p04.row_results(list(p04.ROWS))
    check(list(rows) == list(p04.ROWS), "every row in order")
    check({row for row, entry in rows.items() if entry["outcome"] == "partial"} == {"P1", "P5"},
          f"P1 and P5 are partial ({rows})")
    check(all(entry["reason"] == p04.PARTIAL[row] for row, entry in rows.items() if row in p04.PARTIAL),
          "each partial row carries its reason")
    check(all(entry == {"outcome": "pass", "reason": None} for row, entry in rows.items() if row not in p04.PARTIAL),
          "the other rows pass with no reason")
    missing = p04.row_results([row for row in p04.ROWS if row != "P3"])
    check(missing["P3"] == {"outcome": "not_run", "reason": None}, f"a row that did not run is not_run ({missing['P3']})")


def host_watch():
    """Re-review n-2: the Host B snapshot after the takeover is one query on a psql session opened
    before the takeover, not a new docker exec racing the 1.5 s read."""
    fake = ("import sys\n"
            "for line in sys.stdin:\n"
            "    if 'fw-watch-end' in line:\n"
            "        print('fw-watch-end', flush=True)\n"
            "    elif 'pg_stat_activity' in line:\n"
            "        print('101|0A|t|f', flush=True); print('102|0B|f|f', flush=True)\n")
    watch = p04.HostWatch([sys.executable, "-I", "-c", fake])
    try:
        rows = watch.query("SELECT 1 FROM pg_catalog.pg_stat_activity")
        check(rows == [["101", "0A", "t", "f"], ["102", "0B", "f", "f"]], f"the rows of one query ({rows})")
        check(watch.query("SELECT 1 FROM pg_catalog.pg_stat_activity") == rows, "the session is reused")
    finally:
        watch.close()
    check(watch.child.poll() is not None, "close ends the session")
    silent = p04.HostWatch([sys.executable, "-I", "-c", "import time; time.sleep(30)"])
    try:
        silent.query("SELECT 1", seconds=0.5)
        check(False, "a watch that never answers raises")
    except AssertionError:
        check(silent.child.poll() is not None, "a watch that never answers is killed")
    finally:
        silent.close()
    check("pg_stat_activity" in p04.READER_PEERS and "fw_p5_window_short" in p04.READER_PEERS,
          "one reader-peers query serves both channels")


def serving_halt():
    """Re-review n-3: a peer that does not stop is killed locally and its agent is halted in the
    interposer, and nothing may still listen afterwards."""
    import subprocess
    calls = []

    class Owner:
        def agent(self, *argv, **_kw):
            calls.append(("agent", *map(str, argv)))
            return {"halted": 1}

        def idle(self, port=interposer.PORT):
            calls.append(("idle", port))

    child = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(60)"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        interposer._Serving(child, Owner(), 5432).stop(timeout=1)
        check(False, "a peer that does not stop raises")
    except RuntimeError:
        check(child.poll() is not None, "the local client was killed")
        check(calls == [("agent", "halt", "5432"), ("idle", 5432)],
              f"the in-container agent was halted and the port checked ({calls})")
    finally:
        if child.poll() is None:
            child.kill()
            child.wait(timeout=10)
    check('command == "halt"' in interposer.AGENT and "serve-" in interposer.AGENT,
          "the agent records its serving pid and has a halt command")


def m6_watch_and_start():
    """Task 7 review m-6: a partial watch line cannot block past the deadline; the watch and the
    interactive probe are opened inside the try that closes them; a serving agent that fails to
    start is halted until none is found (by its command line too, before any pid file) and the
    port is idle."""
    import inspect
    import subprocess
    import time
    stalled = p04.HostWatch([sys.executable, "-I", "-c",
                             "import sys, time; sys.stdout.write('101|0A'); sys.stdout.flush(); time.sleep(8)"])
    started = time.monotonic()
    try:
        stalled.query("SELECT 1", seconds=0.5)
        check(False, "a watch that sends a partial line raises")
    except AssertionError:
        check(time.monotonic() - started < 3 and stalled.child.poll() is not None,
              f"a partial line does not block past the deadline ({time.monotonic() - started:.1f} s)")
    finally:
        stalled.close()
        if stalled.child.poll() is None:
            stalled.child.kill()
            stalled.child.wait(timeout=10)
    source = inspect.getsource(p04.Run.p5_window)
    opened = [source.index(text) for text in ("self.host_b_watch(ctx)", "self.interactive(ctx, ctx.app, argv)")]
    check(all(index > source.index("try:") for index in opened) and "if watch is not None" in source,
          "p5_window opens the watch and the probe inside the try that closes them")
    replies = [0, 1, 0, 0]
    calls = []

    class Engine:
        docker, target, env = sys.executable, ["-I", "-c", "import time; time.sleep(30)"], None
    item = object.__new__(interposer.Interposer)
    item.engine, item.name = Engine(), "fw-test-interposer"

    def agent(*argv, **_kw):
        calls.append(("agent", *map(str, argv)))
        return {"halted": replies.pop(0) if replies else 0}
    item.agent = agent
    item.idle = lambda port=interposer.PORT: calls.append(("idle", port))
    try:
        item.serving("plaintext PostgreSQL", port=5432, start_seconds=0.5, settle_interval=0.05)
        check(False, "a peer that does not start raises")
    except RuntimeError:
        check(calls == [("agent", "halt", "5432")] * 4 + [("idle", 5432)],
              f"a failed start halts until no agent is found twice, then checks the port ({calls})")
    check("/cmdline" in interposer.AGENT and "def serving_agents" in interposer.AGENT,
          "halt also finds a serving agent by its command line, before it writes a pid file")
    # The agent's halt against a simulated /proc: an agent serving 5432 that has not written its pid
    # file yet (pid 10) and its s_server (11) are killed; another port's agent (12) and others are not.
    import types
    namespace = {}
    exec(interposer.AGENT.rsplit("\nmain()\n", 1)[0], namespace)
    code = b"x"
    procs = {10: (b"python3\0-I\0-c\0" + code + b"\0serve\0005432\0{}\0", 1),
             11: (b"/opt/openssl\0s_server\0", 10),
             12: (b"python3\0-I\0-c\0" + code + b"\0serve\0005433\0{}\0", 1),
             13: (b"python3\0-I\0-c\0" + code + b"\0halt\0005432\0", 1)}
    killed = []

    def fake_open(path, mode="r"):
        import io as io_module
        parts = path.split("/")
        if len(parts) == 4 and parts[1] == "proc" and int(parts[2]) in procs:
            argv, parent = procs[int(parts[2])]
            if parts[3] == "cmdline":
                return io_module.BytesIO(argv)
            return io_module.StringIO(f"{parts[2]} (x) S {parent} 0 0")
        raise OSError(path)
    namespace["open"] = fake_open
    namespace["os"] = types.SimpleNamespace(listdir=lambda _p: [str(pid) for pid in procs] + ["self"], getpid=lambda: 13,
                                            kill=lambda pid, _sig: killed.append(pid),
                                            unlink=lambda _p: (_ for _ in ()).throw(OSError()))
    result = namespace["halt"](5432)
    check(sorted(killed) == [10, 11] and result == {"halted": 2},
          f"halt kills a serving agent found by command line and its child, and nothing else ({killed}, {result})")


def p2_alerts():
    """Re-review n-4: the alerts the P2 client received are asserted, not only recorded."""
    distinct = {"expired leaf": "fatal certificate_expired", "untrusted issuer": "fatal unknown_ca",
                "wrong EKU": "fatal unsupported_certificate"}
    shared = {case: "fatal handshake_failure" for case in
              ("RSA client CA", "extra RSA certificate in the presented list", "mixed ML-DSA-44 issuer")}
    check(p04.P2_ALERTS == distinct | shared, f"the six TLS refusals' alerts ({p04.P2_ALERTS})")
    for case, alert in (distinct | shared).items():
        check(p04.EXPECTED_EVIDENCE[f"P2 {case}"].get("alerts") == [alert], f"P2 {case} expects {alert}")
    for case in ("RSA client leaf", "missing client certificate", "unmapped DN", "DN mapped to another role"):
        check("alerts" not in p04.EXPECTED_EVIDENCE[f"P2 {case}"], f"P2 {case} (a login refusal) asserts no alert")
    observed = dict(p04.EXPECTED_EVIDENCE["P2 expired leaf"], alerts=["fatal unknown_ca"])
    witnesses = p04.p02.Witnesses({"P2 expired leaf": p04.EXPECTED_EVIDENCE["P2 expired leaf"]})
    witnesses.record("P2 expired leaf", observed)
    check(witnesses.problems() != [], "a changed alert fails the row")


def finish_doc():
    """Re-review n-5: finish()'s docstring matches the unbuffered pipes."""
    doc = p04.Run.finish.__doc__ or ""
    check("buffered reader" not in doc and "unbuffered" in doc, f"finish() describes unbuffered pipes ({doc!r})")


def main():
    for section in (matrix, server_configurations, transcripts, container, agent_material, sessions, window, partial,
                    p1_sessions, finish, receive, serving, alerts, p0, partial_status, row_results, host_watch,
                    serving_halt, m6_watch_and_start, p2_alerts, finish_doc):
        try:
            section()
        except Exception as error:  # a crashing section is a failure, and the others still run
            check(False, f"{section.__name__} raised {type(error).__name__}: {error}")
    if FAILURES:
        print(f"{len(FAILURES)} postgres-04 check(s) failed")
        sys.exit(1)
    print("postgres-04 checks passed")


if __name__ == "__main__":
    main()
