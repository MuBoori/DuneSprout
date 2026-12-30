"""postgres-04 rows P0-P6 on the container hosts: the negative matrix and the live run.

The hosts are Linux containers on one internal bridge inside one colima VM, sharing its kernel,
engine and disk; they are not independent machines. The adversarial interposer (interposer.py)
is a fourth container on the same bridge. Nothing above the live section contacts an engine.
"""
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import hosts_postgres02 as p02  # noqa: E402
import interposer as interposer_module  # noqa: E402

ROWS = {
    "P0": "framework boundary keeps rejecting TCP",
    "P1": "positive mutual-PQ SQL session, observed at both ends",
    "P2": "negative server-side matrix (client presents)",
    "P3": "negative client-side matrix (server presents, via the interposer)",
    "P4": "wrong endpoint",
    "P5": "rotation, revocation, lost acknowledgment (Amendment 9)",
    "P6": "startup refusal",
}

# The spec's case lists, in its order and wording (test_hosts04 compares them with the spec rows).
SPEC_P2 = ("RSA client leaf", "RSA client CA", "extra RSA certificate in the presented list", "mixed ML-DSA-44 issuer",
           "expired leaf", "wrong EKU", "untrusted issuer", "missing client certificate", "unmapped DN",
           "DN mapped to another role")
SPEC_P3 = ("RSA leaf", "RSA anchor", "extra RSA certificate", "mixed issuer", "wrong DNS SAN", "CN-only", "expired",
           "untrusted anchor", "TLS 1.2-only", "X25519-only", "hybrid-only", "wrong suite", "missing ALPN",
           "plaintext PostgreSQL", "N to an SSLRequest", "6-certificate chain", "stall")

P2_CHANNEL = "raw s_client login from the takeover address (its outcome and -msg) and Host A's log, per session"
P3_CHANNEL = "interposer s_server -msg transcript and output (or raw peer bytes), and the probe's outcome"

# P2: the client presents; Host A (the reviewed v4 guard, HBA exact /32 for 172.30.249.11) refuses.
# A chain the guard's verify callback or PKIX refuses fails the TLS handshake ("could not accept
# SSL connection", no FATAL); a certificate it accepts but the cert map refuses ends in FATAL 28000.
# An RSA leaf cannot satisfy Host A's ML-DSA-65-only CertificateRequest, so the client sends an
# empty Certificate and the login is refused like a missing certificate.
_P2_TLS = {"outcome": "tls_denied", "client_certificate_sent": True, "receipts": 1, "tls_refused": 1, "fatal": 0,
           "authorized": 0, "statements": 0}


def _p2_login(sent):
    return {"outcome": "role_denied", "client_certificate_sent": sent, "receipts": 1, "tls_refused": 0, "fatal": 1,
            "authorized": 0, "statements": 0}


P2_EXPECTED = {
    "RSA client leaf": _p2_login(False),
    "RSA client CA": _P2_TLS,
    "extra RSA certificate in the presented list": _P2_TLS,
    "mixed ML-DSA-44 issuer": _P2_TLS,
    "expired leaf": _P2_TLS,
    "wrong EKU": _P2_TLS,
    "untrusted issuer": _P2_TLS,
    "missing client certificate": _p2_login(False),
    "unmapped DN": _p2_login(True),
    "DN mapped to another role": _p2_login(True),
}
P2_CONTROL = "P2 valid SQL-CA guard-client certificate from Host B's address (control)"
# The alert the P2 client received in each TLS refusal (re-review n-4). Three causes are distinguishable;
# the RSA client CA, the extra RSA certificate and the mixed ML-DSA-44 issuer all end in handshake_failure.
# The login refusals (an ErrorResponse after the handshake) assert no alert.
P2_ALERTS = {"expired leaf": "fatal certificate_expired", "untrusted issuer": "fatal unknown_ca",
             "wrong EKU": "fatal unsupported_certificate",
             **{case: "fatal handshake_failure" for case in
                ("RSA client CA", "extra RSA certificate in the presented list", "mixed ML-DSA-44 issuer")}}

# P3: the server presents; the helper refuses. Where the helper's ClientHello leaves the server
# nothing to negotiate (an RSA leaf under mldsa65-only signature algorithms, TLS 1.2, X25519-only,
# hybrid-only, another suite) the server aborts before ServerHello; otherwise the helper sees the
# server's flight and refuses it before releasing its buffered Certificate, CertificateVerify and
# Finished. Raw peers: no TLS record that could carry proof follows the ClientHello.
_P3_EARLY = {"outcome": "refused", "client_hello": True, "server_hello": False, "client_certificate": 0,
             "client_verify": 0, "startup": 0}
_P3_IDENTITY = dict(_P3_EARLY, server_hello=True)
P3_EXPECTED = {case: _P3_EARLY for case in ("RSA leaf", "TLS 1.2-only", "X25519-only", "hybrid-only", "wrong suite")}
P3_EXPECTED |= {case: _P3_IDENTITY for case in ("RSA anchor", "extra RSA certificate", "mixed issuer", "wrong DNS SAN",
                                               "CN-only", "expired", "untrusted anchor", "missing ALPN",
                                               "6-certificate chain")}
P3_EXPECTED |= {case: _P3_EARLY for case in ("plaintext PostgreSQL", "N to an SSLRequest")}
# The helper speaks direct TLS, so a raw `N` (one byte, not a TLS record) is not refused at once:
# like the stall, the session ends at the helper's deadline, and neither may leave an orphan.
DEADLINE_CASES = ("N to an SSLRequest", "stall")
for _case in DEADLINE_CASES:
    P3_EXPECTED[_case] = dict(_P3_EARLY, deadline=True, orphans=0)
P3_CONTROL = "P3 valid ML-DSA-65 chain (control)"

_REFUSED_TLS = {"outcome": "refused", "receipts": 1, "tls_refused": 1, "fatal": 0, "authorized": 0, "statements": 0}
_PACKER_REFUSED = {"exit": 1, "stdout": 0, "stderr": "Generation file refused", "output": False}
WINDOW = "P5 rotation keeps admitted old work for up to 5 s"

# (row, negative, expected outcome, observation channel)
NEGATIVES = (
    [("P2", f"P2 {case}", f"refused ({P2_EXPECTED[case]['outcome']}), no guard authorization, no business query",
      P2_CHANNEL) for case in SPEC_P2]
    + [("P3", f"P3 {case}", "the helper refuses; zero client Certificate and CertificateVerify, no StartupMessage"
        + (", the helper deadline closes the session (it is not refused at once) with no orphan"
           if case in DEADLINE_CASES else ""),
        P3_CHANNEL) for case in SPEC_P3]
    + [("P4", "P4 Host A bundle aimed at Host B", "refused during TLS, no admission, no statement",
        "probe outcome and Host B's log"),
       ("P4", "P4 Host B bundle aimed at Host A", "refused during TLS, no admission, no statement",
        "probe outcome and Host A's log"),
       ("P4", "P4 IP takeover of Host B", "the v5 reader refuses the impostor; zero client proof, no StartupMessage",
        P3_CHANNEL),
       ("P5", WINDOW, "a read admitted on generation 1 is still in flight when generation 2's activation returns "
        "(probe and Host B) and completes after it, and new admissions use the new certificate; a 30 s read admitted "
        "on generation 2 ends by the reader's 2 s statement timeout, within 5 s of generation 3's activation, and the "
        "retired generation's backend then closes; the 5 s bound itself is not exercised (Amendment 10)",
        "probe lines and Host B's pg_stat_activity/pg_stat_ssl"),
       ("P5", "P5 revoke through 3 retires helpers and pools", "no backend and no helper directory remain; the "
        "reader is closed and the revoked generation is Superseded", "probe lines, Host B catalog, app directory"),
       ("P5", "P5 restarted reader refuses its revoked bundle", "Superseded before Host B logs a connection",
        "probe lines and Host B's log"),
       ("P5", "P5 server CRL refuses the old certificate", "the revoked leaf is refused during TLS; a renewed leaf "
        "under the same CA is admitted", "probe outcome and Host B's log"),
       ("P5", "P5 lost COMMIT acknowledgment (Host A co-located socket)", "Commit_unknown after one callback, one "
        "INSERT, a fresh reader sees the row", "probe output and Host A's log"),
       ("P6", "P6 wrong helper digest", "with_reader refuses (exit 7) before any connection",
        "probe exit status and Host B's log"),
       ("P6", "P6 packer RSA server CA", "exit 1, no output", "packer exit, streams and output file"),
       ("P6", "P6 packer RSA client CA", "exit 1, no output", "packer exit, streams and output file"),
       ("P6", "P6 packer RSA client certificate", "exit 1, no output", "packer exit, streams and output file"),
       ("P6", "P6 packer RSA client key", "exit 1, no output", "packer exit, streams and output file"),
       ("P6", "P6 packer non-canonical address", "exit 1, no output", "packer exit, streams and output file"),
       ("P6", "P6 bundle with a non-canonical address", "refused before any connection",
        "probe outcome and Host B's log")])

# Positive controls and the P1 observations: name -> (row, what it shows, channel).
CONTROLS = {
    "P1 app to Host B": ("P1", "v5 reader session admitted and read", "pg_stat_ssl, Host B log, x509"),
    "P1 Host B to Host A (WAL)": ("P1", "WAL sender admitted and streaming", "pg_stat_replication, Host A log, x509"),
    "P1 Host B to Host A (SQL guard read)": ("P1", "guard read admitted", "pg_stat_ssl, Host A log, x509"),
    P3_CONTROL: ("P1", "the helper's proof and StartupMessage reach a peer that passes every check", P3_CHANNEL),
    P2_CONTROL: ("P2", "the same raw client logs in and its pipelined query runs", P2_CHANNEL),
    "P6 unmodified helper copy (control)": ("P6", "the copied helper is admitted", "probe outcome"),
    "P6 packer ML-DSA input (control)": ("P6", "the packer writes the bundle", "packer exit and output file"),
    "P6 hand-built bundle with the canonical address (control)": ("P6", "the hand-built bundle is admitted",
                                                                   "probe outcome"),
}

_SESSION_P1 = {"version": "TLSv1.3", "cipher": "TLS_AES_256_GCM_SHA384", "serial_matches": True, "authorized": 1,
               "chain": ["ML-DSA-65", "ML-DSA-65", "ML-DSA-65"]}
EXPECTED_EVIDENCE = {
    **{f"P2 {case}": dict(facts, **({"alerts": [P2_ALERTS[case]]} if case in P2_ALERTS else {}))
       for case, facts in P2_EXPECTED.items()},
    **{f"P3 {case}": facts for case, facts in P3_EXPECTED.items()},
    "P4 Host A bundle aimed at Host B": _REFUSED_TLS,
    "P4 Host B bundle aimed at Host A": _REFUSED_TLS,
    "P4 IP takeover of Host B": _P3_IDENTITY,
    WINDOW: {"short_read": "completed", "short_in_flight_at_takeover": True, "new_admission": "renewed certificate",
             "long_read": "statement timeout", "cut_seconds": "within 5"},
    "P5 revoke through 3 retires helpers and pools": {"revoked": True, "backends": 0, "helper_dirs": 0},
    "P5 restarted reader refuses its revoked bundle": {"outcome": "restart-refused", "receipts": 0, "statements": 0,
                                                       "next": "restart-ready"},
    "P5 server CRL refuses the old certificate": dict(_REFUSED_TLS, renewed="qualified"),
    "P5 lost COMMIT acknowledgment (Host A co-located socket)": {
        "outcome": "commit-unknown-one-callback", "inserts": 1, "fresh_reader": "fresh some unknown"},
    "P6 wrong helper digest": {"exit": 7, "receipts": 0},
    **{f"P6 packer {name}": _PACKER_REFUSED for name in ("RSA server CA", "RSA client CA", "RSA client certificate",
                                                          "RSA client key", "non-canonical address")},
    "P6 bundle with a non-canonical address": {"outcome": "refused", "receipts": 0},
    "P1 app to Host B": dict(_SESSION_P1, session_user="qualification_replica", typed_query=True, outcome="lag some p1"),
    "P1 Host B to Host A (WAL)": dict(_SESSION_P1, session_user="fw_wal_receiver", replication_commands=True),
    "P1 Host B to Host A (SQL guard read)": dict(_SESSION_P1, session_user="fw_guard_reader", typed_query=True,
                                                 outcome="qualified"),
    P3_CONTROL: {"client_certificate": 1, "client_verify": 1, "client_finished": 1, "startup": 1, "server_hello": True,
                 "negotiated": {"cipher": "TLS_AES_256_GCM_SHA384", "group": "MLKEM768", "peer_signature": "mldsa65",
                                "alpn": "postgresql"}, "protocol": "TLS 1.3"},
    P2_CONTROL: {"outcome": "login", "client_certificate_sent": True, "receipts": 1, "tls_refused": 0, "fatal": 0,
                 "authorized": 1, "statements": 1, "rows": 1},
    "P6 unmodified helper copy (control)": {"outcome": "qualified"},
    "P6 packer ML-DSA input (control)": {"exit": 0, "stdout": "digest", "stderr": "", "output": True},
    "P6 hand-built bundle with the canonical address (control)": {"outcome": "qualified"},
}

# P0: the Task 2 guards and the files this work must leave unchanged.
TCP_GUARDS = {"test/test_postgres.ml": "configuration refuses every TCP form",
              "test/test_native_endpoint.ml": "refuses a TCP host before libpq runs",
              "test/test_policy.py": "class TcpBoundaryTests"}
BOUNDARY_PATHS = ("lib/db/postgres.ml", "lib/postgresql_driver/")
TASK6_BASE = "1489d5c76347316fa38669533c60028208728286"

_RECEIPT = re.compile(r"connection received: host=(\S+) port=\d+")
_LINE = re.compile(r"^\S+ \S+ \S+ (\S+) (LOG|FATAL|ERROR|DETAIL|STATEMENT|WARNING|HINT|CONTEXT):  (.*)$", re.M)
_ADMITTED = re.compile(r"FWPQ installed .*guard authorized")
_STATEMENT = re.compile(r"^(?:statement|execute [^:]*): ")


def session_facts(log, peers):
    """Per-session facts of the TCP sessions in a server log slice: receipts, TLS refusals (a failed
    SSL accept), FATAL refusals, guard authorizations and statements, each read from the session's
    own lines (the log prefix's session or process field). Unix sessions are not counted."""
    sessions, lines = {}, {}
    for session, level, message in _LINE.findall(log):
        found = _RECEIPT.search(message)
        if found:
            sessions.setdefault(session, found.group(1))
            lines.setdefault(session, [])
        elif session in sessions:
            lines[session].append((level, message))
    facts = {"receipts": len(sessions), "tls_refused": 0, "fatal": 0, "authorized": 0, "statements": 0,
             "unexpected": [peer for peer in sessions.values() if peer not in peers], "unaccounted": []}
    for session, entries in lines.items():
        tls = sum(1 for level, message in entries if "could not accept SSL connection" in message)
        fatal = sum(1 for level, _ in entries if level == "FATAL")
        authorized = sum(1 for level, message in entries if level == "LOG" and _ADMITTED.search(message))
        facts["tls_refused"] += tls
        facts["fatal"] += fatal
        facts["authorized"] += authorized
        facts["statements"] += sum(1 for level, message in entries if level == "LOG" and _STATEMENT.match(message))
        if not (tls or fatal or authorized):
            facts["unaccounted"].append(session)
    return facts


def window_facts(lines, *, renewed_serial, short_active, backends, helpers):
    """P5 window facts from the probe's lines and the harness's Host B observations. The short read
    counts as kept across the renewal only if the probe saw it unresolved when generation 2's
    activation returned and Host B still ran it on the generation-1 backend right afterwards."""
    cut = next((float(line.split()[1]) for line in lines if line.startswith("window-cut ")), None)
    renewed = next((line.split() for line in lines if line.startswith("window-renewed")), [])
    kept = next((line.split(" ", 1)[1] for line in lines if line.startswith("window-kept ")), None)
    kind = next((line.split()[2] for line in lines if line.startswith("window-cut ") and len(line.split()) > 2), None)
    return {"short_read": "completed" if kept == "window" else f"not completed ({kept})",
            "short_in_flight_at_takeover": len(renewed) > 1 and renewed[1] == "in-flight" and short_active is True,
            "new_admission": "renewed certificate" if renewed_serial else "old certificate",
            "long_read": "statement timeout" if kind == "timeout" else f"ended otherwise ({kind})",
            "cut_seconds": "within 5" if cut is not None and 0.0 <= cut <= 5.0 else f"outside 0-5 ({cut})"}


def p3_facts(case, summary, outcome, *, deadline=None, orphans=None):
    """P3/P4 facts from an interposer summary (TLS transcript or raw sessions) and the probe's outcome."""
    if "sessions" in summary:
        sessions = summary["sessions"]
        later = sum(s["later_handshake_or_data"] for s in sessions)
        facts = {"outcome": outcome, "client_hello": any(s["hello"] for s in sessions), "server_hello": False,
                 "client_certificate": later, "client_verify": later, "startup": sum(s["startup"] for s in sessions)}
    else:
        if summary["truncated"] or summary["start_failures"]:
            raise AssertionError(f"{case}: the bounded transcript was truncated or a server did not start")
        counts = interposer_module.handshake_counts("\n".join(summary["transcript"]))
        facts = {"outcome": outcome, "client_hello": counts["client_hello"] > 0,
                 "server_hello": counts["server_hello"] > 0, "client_certificate": counts["client_certificate"],
                 "client_verify": counts["client_verify"], "startup": summary["startup"]}
    if deadline is not None:
        facts["deadline"] = deadline
        facts["orphans"] = orphans
    return facts


def control_facts(summary):
    if summary["truncated"] or summary["start_failures"]:
        raise AssertionError("control: the bounded transcript was truncated or a server did not start")
    counts = interposer_module.handshake_counts("\n".join(summary["transcript"]))
    protocol = "TLS 1.3" if re.search(r"(?m)^>>> TLS 1\.3, Handshake \[length [0-9a-f]+\], ServerHello",
                                      "\n".join(summary["transcript"])) else "other"
    return {"client_certificate": min(counts["client_certificate"], 1), "client_verify": min(counts["client_verify"], 1),
            "client_finished": min(counts["client_finished"], 1), "startup": summary["startup"],
            "server_hello": counts["server_hello"] > 0, "negotiated": summary["negotiated"], "protocol": protocol}


# Rows that run and meet their observed facts but are not a full pass of their spec row
# (Amendment 10). They are never counted as full, so the run never reports 7/7.
PARTIAL = {
    "P1": "partly observed: the helper's client-side post-handshake report and the guard's callback-hit counter do "
          "not exist, and MLKEM768 and a fresh session are not observed on the three real sessions; the guard's "
          "authorization line and the interposer control stand in (Amendment 10, U-2)",
    "P5": "partial: the 5 s bound of 'keeps admitted old work for up to 5 s' is not exercised, because the reader's "
          "client deadline (statement_timeout_ms / 1000 + 0.25 s, about 2.25 s) ends every admitted read first "
          "(Amendment 10, U-1)",
}


def pass_line(profile, ran, residuals=()):
    """The run's last line: rows that ran in full, rows that ran but are partial, and rows that did not run."""
    ran = [row for row in ROWS if row in ran]
    full = [row for row in ran if row not in PARTIAL]
    partial = [row for row in ran if row in PARTIAL]
    missing = [row for row in ROWS if row not in ran]
    line = f"{'PASS' if len(full) == len(ROWS) else 'PARTIAL'} postgres04-container-hosts {profile} {len(full)}/{len(ROWS)} full"
    line += f" partial={','.join(partial)}" if partial else ""
    line += f" missing={','.join(missing)}" if missing else ""
    return line + (f" residual={','.join(residuals)}" if residuals else "")


def final_status(line, required):
    """The run's exit status for its last line (Amendment 11, re-review n-1): only a PASS line exits 0
    under FRAMEWORK_CONTAINER_HOSTS=required, so an exit-code-only wrapper never reads PARTIAL as a pass.
    The default mode reports PARTIAL and exits 0."""
    return 1 if required and not line.startswith("PASS ") else 0


def row_results(ran):
    """Each row's outcome for the --result file: pass, partial (with its reason) or not_run."""
    return {row: ({"outcome": "partial", "reason": PARTIAL[row]} if row in PARTIAL and row in ran
                  else {"outcome": "pass" if row in ran else "not_run", "reason": None}) for row in ROWS}


class HostWatch:
    """A psql session opened on a host before a timed step, so a snapshot costs one query round trip
    and no `docker exec` start-up (re-review n-2: the Host B check right after the takeover raced the
    1.5 s short read). Each query ends with a marker row; a session that does not answer in time is
    killed and the check fails (closed)."""
    END = "fw-watch-end"

    def __init__(self, argv, env=None):
        self.child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                      env=env, bufsize=0)
        self.pending = b""

    def query(self, statement, seconds=10):
        """One statement's rows. Output is read in raw chunks against the deadline, so a partial line
        cannot block past it (Task 7 review m-6)."""
        self.child.stdin.write((statement.strip().rstrip(";") + f";\nSELECT '{self.END}';\n").encode())
        self.child.stdin.flush()
        rows, deadline, fd = [], time.monotonic() + seconds, self.child.stdout.fileno()
        while True:
            while b"\n" in self.pending:
                raw, self.pending = self.pending.split(b"\n", 1)
                line = raw.decode(errors="replace").strip()
                if line == self.END:
                    return rows
                if line:
                    rows.append(line.split("|"))
            wait = deadline - time.monotonic()
            chunk = os.read(fd, 65536) if wait > 0 and select.select([fd], [], [], wait)[0] else None
            if not chunk:
                self.kill()
                raise AssertionError("the host watch did not answer")
            self.pending += chunk

    def kill(self):
        if self.child.poll() is None:
            self.child.kill()
        self.child.wait(timeout=10)

    def close(self):
        if self.child.poll() is None:
            try:
                self.child.stdin.close()
                self.child.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                self.child.kill()
                self.child.wait(timeout=10)


def p1_authorizations(log, sessions, needle, marker):
    """P1 app -> Host B: the guard authorization lines of each admitted session, read from its own
    lines. `authorized` is 1 only if every session has exactly one; `typed_query` only if the typed
    query ran in a session that has its authorization line."""
    entries = {session: [] for session in sessions}
    for session, level, message in _LINE.findall(log):
        if session in entries:
            entries[session].append((level, message))
    counts = {session: sum(1 for level, message in lines if level == "LOG" and needle in message)
              for session, lines in entries.items()}
    typed = any(counts[session] == 1 and any(level == "LOG" and _STATEMENT.match(message) and marker in message
                                             for level, message in lines) for session, lines in entries.items())
    return {"authorized": 1 if counts and all(count == 1 for count in counts.values()) else dict(sorted(counts.items())),
            "typed_query": typed}


def served(serving, action, idle):
    """Run `action` while an interposer case is served, then stop the peer and wait until nothing
    listens. If `action` fails, that failure is raised as is: a peer that then fails to stop does
    not hide it. Returns (action's result, the peer's summary)."""
    try:
        result = action()
    except BaseException:
        try:
            serving.stop()
            idle()
        except Exception:  # noqa: BLE001 - the action's own failure is the one reported
            pass
        raise
    summary = serving.stop()
    idle()
    return result, summary


# ---------------------------------------------------------------------------------------------
# Live run. Everything below needs a READY preflight; nothing above contacts an engine.

import argparse  # noqa: E402
import base64  # noqa: E402
import hashlib  # noqa: E402
import json  # noqa: E402
import os  # noqa: E402
import select  # noqa: E402
import subprocess  # noqa: E402
import time  # noqa: E402

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
for _path in (HERE, ROOT / "test", ROOT / "test/pq_postgres", ROOT / "test/pq_sql_server"):
    if str(_path) not in sys.path:
        sys.path.insert(0, str(_path))

HOST_A, HOST_B, APP = p02.HOST_A, p02.HOST_B, p02.APP_ADDRESS
READER = "qualification_replica"
# The v5 reader's backends on Host B: pid, client serial, running the short window read, running the rotation wait.
READER_PEERS = f"""SELECT a.pid, s.client_serial, a.state='active' AND a.query LIKE '%fw_p5_window_short%',
                   a.state='active' AND a.query LIKE '%fw_v5_rotation_wait%'
                   FROM pg_catalog.pg_stat_activity a JOIN pg_catalog.pg_stat_ssl s USING(pid)
                   WHERE a.usename='{READER}' AND a.client_addr='{APP}'"""
CERTS, REPLICA_CERTS, REPLICA_ARTIFACTS = "/qa/certs", "/qa/replica-certs", "/qa/replica-artifacts"
SERVER_OPENSSL = "/opt/framework-pq/openssl-server/bin/openssl"
CLIENT_OPENSSL = "/opt/framework-pq/openssl-client/bin/openssl"
LIBPQ = "LD_LIBRARY_PATH=/work/baseline/.postgres/install/lib"
FIXTURE_FLAGS = ("--separate-storage", "--qualify-sql", "--qualify-standby", "--qualify-fence")

SIGN = r'''
import os, secrets, subprocess, sys
openssl, ca, ext, expired = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == "1"
request = sys.stdin.buffer.read(65537)
if not request or len(request) > 65536:
    raise SystemExit(2)
read_end, write_end = os.pipe()
os.write(write_end, ext.encode())
os.close(write_end)
dates = ["-not_before", "20200101000000Z", "-not_after", "20210101000000Z"] if expired else ["-days", "2"]
done = subprocess.run([openssl, "x509", "-req", "-in", "/dev/stdin", "-CA", ca + ".pem", "-CAkey", ca + ".key",
                       "-set_serial", str(secrets.randbits(63)), "-extfile", f"/dev/fd/{read_end}", *dates,
                       "-out", "/dev/stdout"], input=request, pass_fds=(read_end,), capture_output=True, timeout=30)
sys.stdout.buffer.write(done.stdout)
raise SystemExit(done.returncode)
'''

BUILD_BUNDLE = r'''
import hashlib, os, struct, sys
magic, address, out = sys.argv[1].encode(), sys.argv[2], sys.argv[3]
read = lambda name: open(name, "rb").read()
fields = [s.encode("ascii") for s in (address, "standby-reader.db.test", "qualification_replica", "postgres",
                                      "qualification-replica")]
blobs = [read("/qa/replica-certs/standby-ca.der"), read("/qa/replica-certs/app-ca.der"),
         read("/qa/replica-certs/app.der"), read("/qa/replica-certs/app.pk8")]
data = magic + struct.pack("!QH", 1, 5432) + b"".join(struct.pack("!I", len(v)) + v for v in [*fields, *blobs])
fd = os.open(out, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
os.write(fd, data)
os.close(fd)
print(hashlib.sha384(data).hexdigest())
'''

CRL = r'''
import os, subprocess, sys
openssl, work = sys.argv[1], sys.argv[2]
os.chdir(work)
open("index", "w").close()
open("crlnumber", "w").write("01\n")
open("config", "w").write("[ca]\ndefault_ca=local\n[local]\ndatabase=index\nprivate_key=/qa/replica-certs/app-ca.key\n"
                          "certificate=/qa/replica-certs/app-ca.pem\ncrlnumber=crlnumber\ndefault_md=default\n"
                          "default_crl_days=2\n")
for argv in (["ca", "-config", "config", "-revoke", "/qa/replica-certs/app.pem"],
             ["ca", "-config", "config", "-gencrl", "-out", "app.crl"]):
    subprocess.run([openssl, *argv], check=True, capture_output=True, timeout=30)
sys.stdout.write(open("app.crl").read())
'''

PROCESSES = r'''
import os
count = 0
for pid in os.listdir("/proc"):
    if pid.isdigit() and int(pid) != os.getpid():
        try:
            if b"framework-pq-transport-helper" in open(f"/proc/{pid}/cmdline", "rb").read():
                count += 1
        except OSError:
            pass
print(count)
'''


class Quiet02(p02.Run):
    """The postgres-02 run's provisioning and lost-acknowledgment control, without its R rows."""

    def row(self, name, statement):
        self.rows[name].append(statement)


class Run:
    def __init__(self, profile, engine, artifacts):
        self.profile, self.engine, self.artifacts = profile, engine, artifacts
        self.rows = {row: [] for row in ROWS}
        self.witnesses = p02.Witnesses(EXPECTED_EVIDENCE)
        self.r02 = Quiet02(profile)
        self.interposer_secrets = {}
        self.timing = {}
        self.details = {}
        self.interposers = []

    @property
    def secrets(self):
        return {**self.r02.secrets, **{f"interposer:{k}": v for k, v in self.interposer_secrets.items()}}

    def row(self, name, statement):
        self.rows[name].append(statement)
        print(f"{name}: {statement}", flush=True)

    def require(self, names):
        problems = self.witnesses.problems(names)
        assert not problems, problems

    # -- helpers -------------------------------------------------------------------------------
    def sha(self, ctx, node, path):
        code = "import hashlib,sys; print(hashlib.sha384(open(sys.argv[1],'rb').read()).hexdigest())"
        return ctx.exec_in(node, "python3", "-c", code, path).strip()

    def put(self, ctx, node, path, data):
        code = ("import os,sys; d=sys.stdin.buffer.read(); fd=os.open(sys.argv[1],os.O_CREAT|os.O_EXCL|os.O_WRONLY,0o600); "
                "os.write(fd,d); os.close(fd)")
        ctx.exec_in(node, "python3", "-c", code, path, data=data, binary=True)

    def serial(self, ctx, node, pem):
        found = ctx.exec_in(node, CLIENT_OPENSSL, "x509", "-noout", "-serial", "-in", pem).strip()
        return str(int(found.split("=")[1], 16))

    def algorithms(self, ctx, node, pem):
        text = ctx.exec_in(node, CLIENT_OPENSSL, "x509", "-noout", "-text", "-in", pem)
        signature = re.search(r"Signature Algorithm: (\S+)", text).group(1)
        key = re.search(r"Public Key Algorithm: (\S+)", text).group(1)
        return signature, key

    def chain(self, ctx, node, leaf, issuer):
        """[leaf signature, leaf key, issuer key] algorithms of a leaf and its issuing CA."""
        leaf_signature, leaf_key = self.algorithms(ctx, node, leaf)
        return [leaf_signature, leaf_key, self.algorithms(ctx, node, issuer)[1]]

    def command(self, ctx, node, *argv):
        return [ctx.docker_cli, *ctx.docker_target, "exec", "-i", "--user", "65534:65534", node, *map(str, argv)]

    def interactive(self, ctx, node, argv):
        # Unbuffered: `select` on the pipe then sees every line. A buffered reader could hold a second
        # line that arrived in the same read, and the next `select` would wait for nothing.
        child = subprocess.Popen(self.command(ctx, node, *argv), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, env=ctx.docker_env, bufsize=0)

        def receive(prefix, seconds=20):
            assert select.select([child.stdout], [], [], seconds)[0], f"probe timed out waiting for {prefix}"
            line = child.stdout.readline().decode(errors="replace").strip()
            if not line.startswith(prefix):
                if child.poll() is None:
                    child.kill()
                child.wait(timeout=10)
                # Only the OCaml runtime's uncaught-exception line, which names the failed check.
                failure = [row for row in child.stderr.read(4096).decode(errors="replace").splitlines()
                           if row.startswith("Fatal error: exception Failure(")][:1]
                raise AssertionError(f"probe printed {line!r}, expected {prefix} (exit {child.returncode}; {failure})")
            return line

        def send(line):
            child.stdin.write(line.encode() + b"\n")
            child.stdin.flush()
        return child, receive, send

    def finish(self, child, seconds=20):
        """The probe's exit, the rest of its output and the size of its diagnostics. The pipes are
        unbuffered (bufsize=0), so `receive` holds nothing back and the rest is read here directly."""
        child.stdin.close()
        assert select.select([child.stdout], [], [], seconds)[0], "probe did not finish"
        stdout = child.stdout.read()
        stderr = child.stderr.read()
        child.wait(timeout=seconds)
        return child.returncode, stdout.decode(errors="replace").strip(), len(stderr)

    def standby_probe(self, ctx, operation, *rest):
        pins = ctx.fence["pins"]
        return ["env", "EIO_BACKEND=posix", LIBPQ, ctx.stage / "libexec/private-standby-reader-probe", operation,
                READER, ctx.system, *pins, *rest]

    def helper(self, ctx):
        return ctx.stage / "lib/framework-db-pq/framework-pq-transport-helper"

    def read(self, ctx, bundle, sha, helper=None):
        """One v5 reader `read` from app; returns (exit, outcome)."""
        argv = self.standby_probe(ctx, "read", bundle, sha, helper or self.helper(ctx), ctx.fence["reader_socket"])
        done = subprocess.run(self.command(ctx, ctx.app, *argv), capture_output=True, timeout=60, env=ctx.docker_env)
        return done.returncode, done.stdout.decode(errors="replace").strip()

    def sql_probe(self, ctx, node, socket_parent, bundle, sha, timeout=60):
        argv = ["env", "EIO_BACKEND=posix", LIBPQ, ctx.stage / "libexec/private-sql-bridge-probe", self.helper(ctx),
                socket_parent, bundle, sha]
        done = subprocess.run(self.command(ctx, node, *argv), capture_output=True, timeout=timeout, env=ctx.docker_env)
        return done.stdout.decode(errors="replace").strip() if done.returncode == 0 else f"exit {done.returncode}"

    def pack(self, ctx, output, *, address, port, dns, server_ca, role="fw_guard_reader", sequence=1, leaf="app"):
        digest = ctx.exec_in(ctx.app, ctx.stage / "bin/framework-pq-pack-generation", "--sequence", sequence,
                             "--address", address, "--port", port, "--dns", dns, "--role", role,
                             "--database", "postgres", "--client-cn", "qualification-replica",
                             "--server-ca", server_ca, "--client-ca", f"{REPLICA_CERTS}/app-ca.der",
                             "--client-cert", f"{REPLICA_CERTS}/{leaf}.der", "--client-key", f"{REPLICA_CERTS}/{leaf}.pk8",
                             "--output", output, *(["--purpose", "standby-reader"] if role == READER else [])).strip()
        assert re.fullmatch(r"[0-9a-f]{96}", digest)
        return digest

    def reader_peers(self, ctx):
        return [line.split("|") for line in ctx.standby_sql(READER_PEERS).splitlines() if line]

    def host_b_watch(self, ctx):
        return HostWatch([ctx.docker_cli, *ctx.docker_target, "exec", "-i", "--user", "65534:65534", ctx.standby,
                          *map(str, (ctx.pg / "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", ctx.standby_local,
                                     "-p", 5432, "-U", "fw_admin", "-d", "postgres"))], env=ctx.docker_env)

    def collect(self, nodes, strict=True):
        self.r02.collect_secrets(nodes, strict=strict)
        for item in self.interposers:
            try:
                self.interposer_secrets.update({f"{item.name}:{k}": v for k, v in item.secrets().items()})
            except (RuntimeError, subprocess.SubprocessError, ValueError):
                if strict:
                    raise

    # -- hooks ---------------------------------------------------------------------------------
    def provision(self, ctx):
        self.r02.provision(ctx)
        # Fixture objects through the admin channel (setup, as the reused modules do): the P5 short
        # window view, and the row the P1 May_lag read returns.
        ctx.primary_sql(f"""CREATE VIEW public.fw_p5_window_short AS
              SELECT 'window'::text AS marker FROM pg_catalog.pg_sleep(1.5);
            GRANT SELECT(marker) ON public.fw_p5_window_short TO {READER};
            INSERT INTO public.fw_route_marker VALUES (804, 'p1')""")

    def during_stream(self, ctx):
        start = time.monotonic()
        self.collect(ctx)
        self.p1_wal(ctx)
        self.p1_sql(ctx)
        self.p1_app(ctx)
        self.timing["during_stream"] = round(time.monotonic() - start, 1)

    def after_revocation(self, ctx):
        start = time.monotonic()
        self.collect(ctx)
        self.p5_window(ctx)
        self.p5_restart(ctx)
        self.p5_crl(ctx)
        self.p5_commit(ctx)
        self.p6_app(ctx)
        self.p4_crossed(ctx)
        self.p3(ctx)
        self.timing["after_revocation"] = round(time.monotonic() - start, 1)

    def after_promotion(self, ctx):
        start = time.monotonic()
        self.takeover(ctx)
        self.receipts(ctx)
        self.collect(ctx)
        self.timing["after_promotion"] = round(time.monotonic() - start, 1)

    # -- P1 ------------------------------------------------------------------------------------
    def p1_wal(self, ctx):
        found = ctx.primary_sql(f"""SELECT r.pid, s.version, s.cipher, s.client_serial, a.usename
            FROM pg_stat_replication r JOIN pg_stat_ssl s USING(pid) JOIN pg_stat_activity a USING(pid)
            WHERE r.usename='fw_wal_receiver' AND r.state='streaming' AND r.client_addr='{HOST_B}' AND s.ssl""")
        pid, version, cipher, serial, user = found.split("|")
        session = self.session_lines(ctx.primary_log_text(), lambda s: s.endswith(f".{int(pid):x}"))
        facts = {"version": version, "cipher": cipher, "serial_matches": serial == self.serial(ctx, ctx.standby, f"{CERTS}/wal.pem"),
                 "authorized": sum("FWPQ installed physical WAL guard authorized" in m for _, m in session),
                 "chain": self.chain(ctx, ctx.standby, f"{CERTS}/wal.pem", f"{CERTS}/wal-ca.pem"), "session_user": user,
                 "replication_commands": any("received replication command: IDENTIFY_SYSTEM" in m for _, m in session)
                 and any("received replication command: START_REPLICATION" in m for _, m in session)}
        self.witnesses.record("P1 Host B to Host A (WAL)", facts)

    def session_lines(self, log, select_session):
        return [(level, message) for session, level, message in _LINE.findall(log) if select_session(session)]

    def p1_sql(self, ctx):
        bundle = "/qa/artifacts/sql.bundle"
        sha = self.sha(ctx, ctx.standby, bundle)
        argv = ["env", "EIO_BACKEND=posix", LIBPQ, ctx.stage / "libexec/private-sql-bridge-probe", self.helper(ctx),
                "/qa/sql-local", bundle, sha, "--hold"]
        query = f"""SELECT a.pid, s.version, s.cipher, s.client_serial, a.usename
            FROM pg_stat_activity a JOIN pg_stat_ssl s USING(pid)
            WHERE a.usename='fw_guard_reader' AND a.client_addr='{HOST_B}' AND s.ssl"""
        earlier = {line.split("|")[0] for line in ctx.primary_sql(query).splitlines()}
        child, receive, send = self.interactive(ctx, ctx.standby, argv)
        try:
            receive("sql-live")
            found = [line for line in ctx.primary_sql(query).splitlines() if line.split("|")[0] not in earlier]
            assert len(found) == 1, found
            pid, version, cipher, serial, user = found[0].split("|")
            send("continue")
            code, outcome, _ = self.finish(child)
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=5)
        session = self.session_lines(ctx.primary_log_text(), lambda s: s.endswith(f".{int(pid):x}"))
        self.witnesses.record("P1 Host B to Host A (SQL guard read)", {
            "version": version, "cipher": cipher, "serial_matches": serial == self.serial(ctx, ctx.standby, f"{CERTS}/sql.pem"),
            "authorized": sum("FWPQ installed SQL guard authorized" in m for _, m in session),
            "chain": self.chain(ctx, ctx.standby, f"{CERTS}/sql.pem", f"{CERTS}/sql-ca.pem"), "session_user": user,
            "typed_query": any(_STATEMENT.match(m) and "fw_guard_observation" in m for level, m in session if level == "LOG"),
            "outcome": outcome if code == 0 else f"exit {code}"})

    def p1_app(self, ctx):
        query = f"""SELECT a.pid, s.version, s.cipher, s.client_serial, a.usename
            FROM pg_stat_activity a JOIN pg_stat_ssl s USING(pid)
            WHERE a.usename='{READER}' AND a.client_addr='{APP}' AND s.ssl"""
        earlier = {line.split("|")[0] for line in ctx.standby_sql(query).splitlines()}
        child, receive, send = self.interactive(ctx, ctx.app, ["env", "EIO_BACKEND=posix",
                                                ctx.stage / "libexec/private-router-bridge-probe", "lag", 804,
                                                *self.r02.common(ctx, "lag")[1:]])
        try:
            receive("lag activated", seconds=30)
            found = [line for line in ctx.standby_sql(query).splitlines() if line.split("|")[0] not in earlier]
            send("read")
            code, outcome, _ = self.finish(child)
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=5)
        assert found, "no admitted v5 reader session from app"
        rows = [line.split("|") for line in found]
        pids = {row[0] for row in rows}
        log = ctx.standby_log_text()
        authorizations = p1_authorizations(log, pids, "FWPQ installed standby reader guard authorized", "fw_route_marker")
        candidate = self.serial(ctx, ctx.app, f"{REPLICA_CERTS}/app.pem")
        self.witnesses.record("P1 app to Host B", {
            "version": rows[0][1] if len({r[1] for r in rows}) == 1 else "mixed",
            "cipher": rows[0][2] if len({r[2] for r in rows}) == 1 else "mixed",
            "serial_matches": all(row[3] == candidate for row in rows),
            "authorized": authorizations["authorized"],
            "chain": self.chain(ctx, ctx.app, f"{REPLICA_CERTS}/app.pem", f"{REPLICA_CERTS}/app-ca.pem"),
            "session_user": rows[0][4],
            "typed_query": authorizations["typed_query"],
            "outcome": outcome if code == 0 else f"exit {code}"})
        self.details["P1 app sessions"] = len(rows)

    # -- P5 ------------------------------------------------------------------------------------
    def reader_bundles(self, ctx):
        candidate = ctx.fence["candidate"]
        names = ("standby-reader-renewed", "standby-reader-above-floor")
        rest = [(f"{REPLICA_ARTIFACTS}/{name}.bundle", self.sha(ctx, ctx.app, f"{REPLICA_ARTIFACTS}/{name}.bundle"))
                for name in names]
        return [tuple(candidate), *rest]

    def p5_window(self, ctx):
        bundles = self.reader_bundles(ctx)
        serials = {leaf: self.serial(ctx, ctx.app, f"{REPLICA_CERTS}/{leaf}.pem") for leaf in ("app", "renewed")}
        argv = self.standby_probe(ctx, "window", self.helper(ctx), ctx.fence["reader_socket"],
                                  *[item for bundle in bundles for item in bundle])
        lines, watch, child = [], None, None
        try:
            # Opened inside the try, so a failure to start either never leaves the other behind
            # (Task 7 review m-6).
            watch = self.host_b_watch(ctx)
            child, receive, send = self.interactive(ctx, ctx.app, argv)
            lines.append(receive("window-first", seconds=30))
            first = ctx.await_value(lambda: [p for p in self.reader_peers(ctx) if p[1] == serials["app"]] or None,
                                    "no generation-1 backend")
            # The watch session is open and has answered once before the timed step.
            assert any(p[1] == serials["app"] for p in watch.query(READER_PEERS)), "the Host B watch sees no reader"
            # The reader's 2 s statement timeout bounds every admitted read, so the harness sends the
            # next command at once; the probe checks the read is still in flight when it arrives.
            send("short")
            send("renew")
            lines.append(receive("window-renewed"))
            # Host B's view right after the takeover, one query on the open watch session: the
            # generation-1 backend still runs the short read.
            started = time.monotonic()
            short_active = any(p[1] == serials["app"] and p[2] == "t" for p in watch.query(READER_PEERS))
            self.details["window takeover snapshot (s)"] = round(time.monotonic() - started, 3)
            renewed = ctx.await_value(lambda: [p for p in self.reader_peers(ctx) if p[1] == serials["renewed"]] or None,
                                      "no generation-2 backend after the renewal", seconds=3)
            lines.append(receive("window-kept"))
            ctx.await_value(lambda: not any(p[1] == serials["app"] for p in self.reader_peers(ctx)) or None,
                            "the generation-1 backend outlived its work", seconds=8)
            # Generation 3's bundle carries the renewed leaf too, so generation 2's backends are
            # identified by process id before generation 3 connects.
            second = {p[0] for p in self.reader_peers(ctx) if p[1] == serials["renewed"]}
            assert second, "no generation-2 backend before the long read"
            send("long")
            send("next")
            lines.append(receive("window-next"))
            lines.append(receive("window-cut", seconds=15))
            ctx.await_value(lambda: not any(p[0] in second for p in self.reader_peers(ctx)) or None,
                            "the generation-2 backend outlived its work", seconds=8)
            send("revoke")
            lines.append(receive("window-revoked"))
            code, rest, diagnostics = self.finish(child)
            lines += rest.splitlines()
        finally:
            if watch is not None:
                watch.close()
            if child is not None and child.poll() is None:
                child.kill()
                child.communicate(timeout=5)
        assert code == 0 and diagnostics == 0 and lines[-1] == "clean", (code, lines)
        ctx.await_value(lambda: not self.reader_peers(ctx) or None, "a reader backend outlived the revocation")
        backends = len(self.reader_peers(ctx))
        helpers = len(ctx.exec_in(ctx.app, "ls", "-A", ctx.fence["reader_socket"]).split())
        self.witnesses.record(WINDOW, window_facts(lines, renewed_serial=bool(renewed) and bool(first),
                                                   short_active=short_active, backends=backends, helpers=helpers))
        self.witnesses.record("P5 revoke through 3 retires helpers and pools",
                              {"revoked": "window-revoked" in lines, "backends": backends, "helper_dirs": helpers})
        self.details["window"] = [line for line in lines if line.startswith(("window-renewed", "window-kept", "window-cut"))]
        self.details["window short read active on Host B after the takeover"] = short_active

    def p5_restart(self, ctx):
        bundles = self.reader_bundles(ctx)
        argv = self.standby_probe(ctx, "restart", self.helper(ctx), ctx.fence["reader_socket"], 2,
                                  *[item for bundle in bundles for item in bundle])
        before = ctx.standby_log_text()
        child, receive, send = self.interactive(ctx, ctx.app, argv)
        try:
            refused = receive("restart-refused", seconds=30)
            window = ctx.standby_log_text()[len(before):]
            facts = session_facts(window, {APP})
            send("approve-next")
            ready = receive("restart-ready")
            send("finish")
            code, rest, _ = self.finish(child)
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=5)
        assert code == 0 and rest == "clean", (code, rest)
        self.witnesses.record("P5 restarted reader refuses its revoked bundle", {
            "outcome": refused, "receipts": facts["receipts"], "statements": p02.any_statements(window, READER),
            "next": ready})

    def p5_crl(self, ctx):
        app_dir = "/qa/p5-crl"
        ctx.exec_in(ctx.app, "mkdir", "-m", "700", app_dir)
        crl = ctx.exec_in(ctx.app, "python3", "-I", "-c", CRL, SERVER_OPENSSL, app_dir)
        assert "-----BEGIN X509 CRL-----" in crl
        control = f"{REPLICA_ARTIFACTS}/p5-crl-control.bundle"
        control_sha = self.pack(ctx, control, address=HOST_B, port=5432, dns="standby-reader.db.test",
                                server_ca=f"{REPLICA_CERTS}/standby-ca.der", role=READER, leaf="renewed")
        crl_file = f"{REPLICA_CERTS}/app.crl"
        conf = "/qa/standby-db/postgresql.auto.conf"
        original = ctx.exec_in(ctx.standby, "cat", conf)

        def apply(content, expected):
            ctx.write(ctx.standby, conf, content)
            ctx.exec_in(ctx.standby, ctx.pg / "pg_ctl", "-D", "/qa/standby-db", "reload")
            ctx.await_value(lambda: ctx.standby_sql("SHOW ssl_crl_file") == expected or None,
                            "Host B did not reload ssl_crl_file")
        ctx.write(ctx.standby, crl_file, crl)
        apply(original + f"ssl_crl_file='{crl_file}'\n", crl_file)
        try:
            before = ctx.standby_log_text()
            code, outcome = self.read(ctx, *ctx.fence["candidate"])
            refused = session_facts(ctx.standby_log_text()[len(before):], {APP})
            reasons = re.findall(r"could not accept SSL connection: ([^\n]{0,80})", ctx.standby_log_text()[len(before):])
            renewed_code, renewed = self.read(ctx, control, control_sha)
        finally:
            apply(original, "")
            ctx.exec_in(ctx.standby, "rm", "-f", crl_file)
        self.witnesses.record("P5 server CRL refuses the old certificate", {
            "outcome": outcome if code == 0 else f"exit {code}",
            **{key: refused[key] for key in ("receipts", "tls_refused", "fatal", "authorized", "statements")},
            "renewed": renewed if renewed_code == 0 else f"exit {renewed_code}"})
        self.details["crl reason"] = reasons

    def p5_commit(self, ctx):
        self.r02.commit_unknown(ctx)
        self.witnesses.record("P5 lost COMMIT acknowledgment (Host A co-located socket)",
                              self.r02.witnesses.observed["lost COMMIT acknowledgment"])

    # -- P6 on app -----------------------------------------------------------------------------
    def p6_app(self, ctx):
        good, bad = "/qa/p6-good", "/qa/p6-bad"
        for directory in (good, bad):
            ctx.exec_in(ctx.app, "mkdir", "-m", "700", directory)
            ctx.exec_in(ctx.app, "cp", self.helper(ctx), f"{directory}/helper")
            ctx.exec_in(ctx.app, "chmod", "0755", f"{directory}/helper")
        ctx.exec_in(ctx.app, "python3", "-c", "import sys; open(sys.argv[1], 'ab').write(b'\\0')", f"{bad}/helper")
        before = ctx.standby_log_text()
        code, _ = self.read(ctx, *ctx.fence["candidate"], helper=f"{bad}/helper")
        receipts = len(p02.tcp_receipts(ctx.standby_log_text()[len(before):]))
        self.witnesses.record("P6 wrong helper digest", {"exit": code, "receipts": receipts})
        code, outcome = self.read(ctx, *ctx.fence["candidate"], helper=f"{good}/helper")
        self.witnesses.record("P6 unmodified helper copy (control)", {"outcome": outcome if code == 0 else f"exit {code}"})
        ctx.exec_in(ctx.app, "mkdir", "-m", "700", "/qa/p6-bundles")
        for name, address in (("P6 hand-built bundle with the canonical address (control)", HOST_B),
                              ("P6 bundle with a non-canonical address", "172.30.249.011")):
            path = f"/qa/p6-bundles/{'canonical' if address == HOST_B else 'noncanonical'}.bundle"
            sha = ctx.exec_in(ctx.app, "python3", "-I", "-c", BUILD_BUNDLE, "FWPQR001", address, path).strip()
            before = ctx.standby_log_text()
            code, outcome = self.read(ctx, path, sha)
            receipts = len(p02.tcp_receipts(ctx.standby_log_text()[len(before):]))
            facts = {"outcome": outcome if code == 0 else f"exit {code}"}
            if address != HOST_B:
                facts["receipts"] = receipts
            self.witnesses.record(name, facts)

    # -- P4 crossed ----------------------------------------------------------------------------
    def p4_crossed(self, ctx):
        ctx.exec_in(ctx.app, "mkdir", "-m", "700", "/qa/p4", "/qa/p4-client")
        self.put(ctx, ctx.app, "/qa/p4/host-a-ca.der", ctx.exec_in(ctx.primary, "cat", f"{CERTS}/server-ca.der", binary=True))
        a_at_b = self.pack(ctx, "/qa/p4/a-at-b.bundle", address=HOST_B, port=5432, dns="wal-primary.db.test",
                           server_ca="/qa/p4/host-a-ca.der")
        b_at_a = self.pack(ctx, "/qa/p4/b-at-a.bundle", address=HOST_A, port=55432, dns="standby-reader.db.test",
                           server_ca=f"{REPLICA_CERTS}/standby-ca.der")
        for name, bundle, sha, log in (("P4 Host A bundle aimed at Host B", "/qa/p4/a-at-b.bundle", a_at_b,
                                        ctx.standby_log_text),
                                       ("P4 Host B bundle aimed at Host A", "/qa/p4/b-at-a.bundle", b_at_a,
                                        ctx.primary_log_text)):
            before = log()
            outcome = self.sql_probe(ctx, ctx.app, "/qa/p4-client", bundle, sha)
            facts = session_facts(log()[len(before):], {APP})
            self.witnesses.record(name, {"outcome": outcome, **{key: facts[key] for key in (
                "receipts", "tls_refused", "fatal", "authorized", "statements")}})

    # -- P3 and P6 in the interposer -----------------------------------------------------------
    def start_interposer(self, ctx, address, suffix):
        item = interposer_module.Interposer(self.engine, ctx.hosts, self.artifacts["build_image"]["id"], address, suffix)
        self.interposers.append(item)
        material = item.agent("pki", timeout=300)
        self.interposer_secrets.update({f"{item.name}:{k}": v for k, v in item.secrets().items()})
        return item, material

    def helper_processes(self, ctx):
        return int(ctx.exec_in(ctx.app, "python3", "-I", "-c", PROCESSES).strip())

    def p3(self, ctx):
        item, material = self.start_interposer(ctx, interposer_module.ADDRESS, "interposer")
        ctx.exec_in(ctx.app, "mkdir", "-m", "700", "/qa/p3", "/qa/p3-client")
        self.put(ctx, ctx.app, "/qa/p3/interposer-ca.der", base64.b64decode(material["anchor"]))
        sha = self.pack(ctx, "/qa/p3/p3.bundle", address=interposer_module.ADDRESS, port=interposer_module.PORT,
                        dns=interposer_module.DNS, server_ca="/qa/p3/interposer-ca.der")
        self.transcripts = {}
        for case in (P3_CONTROL.removeprefix("P3 "), *SPEC_P3):
            serving = item.serving(case)
            started = time.monotonic()
            outcome, summary = served(serving, lambda: self.sql_probe(ctx, ctx.app, "/qa/p3-client", "/qa/p3/p3.bundle",
                                                                      sha), item.idle)
            self.transcripts[case] = summary.get("transcript", [])
            if case == P3_CONTROL.removeprefix("P3 "):
                self.witnesses.record(P3_CONTROL, control_facts(summary))
                continue
            extra = {}
            if "sessions" in summary:
                closed = [s["closed_after"] for s in summary["sessions"]]
                self.details.setdefault("raw peer closed after (s)", {})[case] = closed
            if case in DEADLINE_CASES:
                extra = {"deadline": bool(closed) and all(c is not None and 3.5 <= c <= 9 for c in closed),
                         "orphans": self.helper_processes(ctx)
                         + len(ctx.exec_in(ctx.app, "ls", "-A", "/qa/p3-client").split())}
            self.witnesses.record(f"P3 {case}", p3_facts(case, summary, outcome, **extra))
            self.details.setdefault("P3 server errors", {})[case] = summary.get("server_errors", [])
            self.timing[f"P3 {case}"] = round(time.monotonic() - started, 1)
        packed = item.agent("pack", timeout=180)
        self.witnesses.record("P6 packer ML-DSA input (control)", packed.pop("control"))
        for name, facts in packed.items():
            self.witnesses.record(f"P6 packer {name}", facts)

    # -- takeover: P4 impostor and P2 ------------------------------------------------------------
    def takeover(self, ctx):
        ctx.stop_standby()
        self.engine.run("network", "disconnect", ctx.hosts.network, ctx.standby)
        try:
            item, material = self.start_interposer(ctx, interposer_module.TAKEOVER, "interposer-takeover")
            try:
                for name, request in material["requests"].items():
                    signed = ctx.exec_in(ctx.standby, "python3", "-I", "-c", SIGN, SERVER_OPENSSL, f"{CERTS}/sql-ca",
                                         request["ext"], "1" if request["expired"] else "0", data=request["csr"])
                    item.agent("install", name, data=signed)
                item.agent("finish-clients")
                item.agent("install", "host-a-ca", data=ctx.exec_in(ctx.primary, "cat", f"{CERTS}/server-ca.pem"))
                self.interposer_secrets.update({f"{item.name}:{k}": v for k, v in item.secrets().items()})
                serving = item.serving(interposer_module.IMPOSTOR)
                (code, outcome), summary = served(serving, lambda: self.read(ctx, *ctx.fence["candidate"]), item.idle)
                self.transcripts["takeover"] = summary.get("transcript", [])
                self.witnesses.record("P4 IP takeover of Host B", p3_facts("takeover", summary,
                                                                           outcome if code == 0 else f"exit {code}"))
                self.details["P2 reasons"] = {}
                for case in ("control", *SPEC_P2):
                    before = ctx.primary_log_text()
                    result = item.agent("client", case, timeout=60)
                    window = ctx.primary_log_text()[len(before):]
                    facts = session_facts(window, {interposer_module.TAKEOVER})
                    observed = {"outcome": result["outcome"], "client_certificate_sent": result["client_certificate_sent"],
                                **{key: facts[key] for key in ("receipts", "tls_refused", "fatal", "authorized",
                                                               "statements")}}
                    reason = re.findall(r"could not accept SSL connection: ([^\n]{0,80})", window)
                    self.details["P2 reasons"][case] = (result["sqlstate"], result["message"], reason, result["alerts"])
                    if case in P2_ALERTS:
                        observed["alerts"] = result["alerts"]
                    if case == "control":
                        observed["rows"] = result["rows"]
                        self.witnesses.record(P2_CONTROL, observed)
                    else:
                        self.witnesses.record(f"P2 {case}", observed)
            finally:
                try:
                    self.interposer_secrets.update({f"{item.name}:{k}": v for k, v in item.secrets().items()})
                finally:
                    self.interposers.remove(item)
                    self.engine.run("container", "rm", "--force", item.name)
        finally:
            self.engine.run("network", "connect", "--ip", HOST_B, ctx.hosts.network, ctx.standby)

    def receipts(self, ctx):
        a = session_facts(ctx.primary_log_text(), {HOST_B, APP})
        b = session_facts(ctx.standby_log_text(), {APP})
        assert not a["unexpected"] and not b["unexpected"], (a["unexpected"], b["unexpected"])
        assert not a["unaccounted"] and not b["unaccounted"], (a["unaccounted"], b["unaccounted"])
        self.balance = (a, b)


def p0(revision):
    """P0 offline: the boundary files are unchanged from the Task 6 base to the stage revision, and the
    Task 2 guards are present at that revision (the gate runs them in dev and release)."""
    diff = subprocess.run(["git", "-C", str(ROOT), "diff", "--quiet", TASK6_BASE, revision, "--", *BOUNDARY_PATHS],
                          capture_output=True, timeout=30)
    present = all(needle in subprocess.run(["git", "-C", str(ROOT), "show", f"{revision}:{path}"], capture_output=True,
                                           text=True, timeout=30, check=True).stdout
                  for path, needle in TCP_GUARDS.items())
    return diff.returncode == 0, present


def live(engine, args, artifacts, state=None):
    import private_bridge_fixture as fixture

    run = Run(args.profile, engine, artifacts)
    if state is not None:
        state["run"] = run
    revision = artifacts["stages"][args.profile]["revision"]
    unchanged, present = p0(revision)
    assert unchanged and present, (unchanged, present)
    removed = {}
    hooks = {"local_peers": [(p02.ROUTE_WRITER, p02.ROUTE_WRITER), (p02.PRIMARY_READER_LOGIN, p02.PRIMARY_READER_LOGIN),
                             (p02.MIGRATION_OWNER, p02.MIGRATION_OWNER)],
             "fixture_scripts": ("commit_gate.py",), "provision": run.provision, "migrate": run.r02.migrate,
             "secrets": lambda nodes: run.collect(nodes, strict=False),
             "during_stream": run.during_stream, "after_revocation": run.after_revocation,
             "after_promotion": run.after_promotion, "cleaned": removed.update}
    fixture_args = fixture.parse(["--native-volume", artifacts["native"]["volume"],
                                  "--stage-volume", artifacts["stages"][args.profile]["volume"],
                                  "--image", artifacts["build_image"]["id"], *FIXTURE_FLAGS])
    fixture.run(fixture_args, hooks, engine=engine)
    problems = run.witnesses.problems()
    assert not problems, problems
    a, b = run.balance
    run.row("P0", f"the Task 2 TCP guards ({'; '.join(TCP_GUARDS.values())}) are present at the stage revision "
                  f"{revision[:12]} and run in the dev and release gates; {' and '.join(BOUNDARY_PATHS)} are unchanged "
                  f"from {TASK6_BASE[:12]} to it")
    run.row("P1", "PARTLY OBSERVED (Amendment 10): app -> Host B (v5 reader, May_lag through the router), Host B -> Host A WAL (v4 relay) and Host B -> "
                  "Host A SQL guard read: each session TLSv1.3/TLS_AES_256_GCM_SHA384 in pg_stat_ssl, its client serial "
                  "is the presented certificate's, every admitted session logged exactly one guard authorization line (set only when "
                  "the guard's verify callback accepted the chain), leaf and issuer are ML-DSA-65, and the mapped "
                  "session_user ran its permitted typed query (SELECT through the router and the guard read; "
                  "IDENTIFY_SYSTEM and START_REPLICATION on the walsender); client side: the helper released its "
                  "Certificate, CertificateVerify, Finished and StartupMessage to an interposer that passed every check "
                  "(TLS 1.3, TLS_AES_256_GCM_SHA384, MLKEM768, mldsa65, ALPN postgresql); not observed: the helper's "
                  "own post-handshake report (no channel exists), a guard callback-hit counter (none exists), and MLKEM768 "
                  "and a fresh session on the three real sessions")
    run.row("P2", f"from the takeover address {HOST_B}, Host A refused all {len(SPEC_P2)} client presentations with no "
                  "guard authorization and no business query, while the same client with a valid certificate logged "
                  "in and ran the pipelined query")
    run.row("P3", f"the helper refused all {len(SPEC_P3)} interposer presentations at {interposer_module.ADDRESS} with "
                  "zero client Certificate and CertificateVerify and no StartupMessage; the stall and the raw N reply "
                  "were each closed at the helper deadline (the N reply is not refused at once) and left no helper "
                  "process or directory")
    run.row("P4", "a Host A bundle aimed at Host B and a Host B bundle aimed at Host A were refused during TLS; the "
                  f"impostor that took over {HOST_B} while Host B was stopped and detached got no client proof")
    run.row("P5", "PARTIAL (Amendment 10): the admitted generation-1 read was still in flight when generation 2's "
                  "activation returned (probe and Host B) and completed after it, while new admissions used the renewed "
                  f"certificate; a 30 s read admitted on generation 2 ended by the reader's 2 s statement timeout "
                  f"{run.details['window']} after the next activation, and the retired backend closed; the 5 s bound is "
                  "NOT EXERCISED (the reader's client deadline, about 2.25 s, ends every admitted read first); "
                  "revoke through 3 left no backend and no helper "
                  "directory; a restarted reader refused its revoked bundles before Host B logged a connection; Host B's "
                  "CRL refused the revoked leaf and admitted the renewed one; a lost COMMIT acknowledgment on Host A's "
                  "co-located socket gave Commit_unknown without replay (Amendment 9: neither crosses the bridge to "
                  "Host A)")
    run.row("P6", "a helper with a wrong digest was refused before any connection (an unmodified copy was admitted); "
                  "the packer refused RSA server CA, client CA, client certificate and client key input and a "
                  "non-canonical address with no output; a hand-built bundle with a non-canonical address was refused "
                  "before any connection (the same bundle with the canonical address was admitted)")
    for row, name, _, channel in NEGATIVES:
        print(f"negative {row} {name}: {run.witnesses.observed[name]} ({channel})", flush=True)
    for name, (row, _, channel) in CONTROLS.items():
        print(f"control {row} {name}: {run.witnesses.observed[name]} ({channel})", flush=True)
    print(f"details: {json.dumps(run.details, sort_keys=True)}", flush=True)
    print(f"receipts: Host A {a['receipts']} TCP sessions ({a['authorized']} admitted, {a['tls_refused']} refused in "
          f"TLS, {a['fatal']} refused at login); Host B {b['receipts']} ({b['authorized']} admitted, {b['tls_refused']} "
          f"refused in TLS, {b['fatal']} refused at login); every session accounted, all from expected peers", flush=True)
    for case, lines in run.transcripts.items():
        print(f"transcript {case}: {' | '.join(line.split(', ', 1)[-1] for line in lines[:40])}", flush=True)
    print(f"timing (s): {run.timing}", flush=True)
    assert all(run.rows[row] for row in ROWS), [row for row in ROWS if not run.rows[row]]
    assert removed.get("containers") and len(removed["containers"]) == 4, removed
    return run


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=("dev", "release"), required=True)
    parser.add_argument("--context")
    parser.add_argument("--result", type=Path, help="write the rows' outcomes here as JSON after a clean run")
    args = parser.parse_args(argv)
    import preflight
    import engine as engine_module
    artifacts = json.loads((HERE / "artifacts.json").read_text())
    native = artifacts["native"]
    items = [{"name": "native", "volume": native["volume"], "manifest": native["manifest"],
              "sha256": native["sha256"], "sealed": True}, artifacts["stages"][args.profile]]

    def after_ready(engine):
        required = engine_module.mode(os.environ) == "required"
        state = {}
        status, run = p02.sentinel_run(lambda: live(engine, args, artifacts, state),
                                       lambda: state["run"].secrets if "run" in state else {}, sys.stdout)
        if status:
            return status
        print(f"sentinel: {len(run.secrets)} secret items, none visible in the held output (fd 1 and 2, children "
              "and failure text included)")
        for row, reason in PARTIAL.items():
            print(f"partial {row}: {reason}")
        ran = [row for row in ROWS if run.rows[row]]
        if args.result:
            args.result.write_text(json.dumps({"rows": row_results(ran), "residuals": list(engine.residuals)}))
        line = pass_line(args.profile, ran, engine.residuals)
        print(line)
        return final_status(line, required)
    return preflight.guarded(after_ready, context=args.context, image=artifacts["build_image"]["id"],
                             artifacts=items, root=ROOT)


if __name__ == "__main__":
    sys.exit(main())
