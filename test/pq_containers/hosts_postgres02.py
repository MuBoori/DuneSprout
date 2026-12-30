"""postgres-02 rows R1-R10 on the container hosts: record checks shared by the live run."""
import os
import re
import sys
import threading
import traceback

ROWS = {
    "R1": "read routing: Fresh to Host A, May_lag to Host B",
    "R2": "writes only on Host A",
    "R3": "lost COMMIT acknowledgement gives Commit_unknown without retry",
    "R4": "least-privilege logins",
    "R5": "Kit tenant writes on Host A's local socket",
    "R6": "remote tenant reads on Host B",
    "R7": "connection receipts",
    "R8": "Host A or Host B loss and promotion",
    "R9": "deployment probe outputs",
    "R10": "out-of-band lineage",
}

# (row, negative, expected outcome, observation channel)
NEGATIVES = [
    ("R4", "crossed role certificate (Host B, same CA)",
     "the enrolled reader's valid app-CA certificate asking for unapproved_replica is refused by the v5 guard",
     "probe output and Host B log"),
    ("R4", "crossed role certificate (Host A, SQL CA with WAL DN)",
     "a SQL-CA certificate carrying the WAL login's DN, asking for fw_guard_reader, is refused", "probe output and Host A log"),
    ("R4", "crossed role certificate (Host A, WAL certificate)",
     "the WAL receiver's own certificate asking for fw_guard_reader is refused", "probe output and Host A log"),
    ("R4", "CA separation (SQL DN from the WAL CA)", "the SQL login's DN issued by the WAL CA is refused",
     "probe output and Host A log"),
    ("R4", "temporary column grant with grant option", "Unsafe_role before any lookup", "probe output and Host B log"),
    ("R4", "revoked primary reader SELECT",
     "with the standby reader activated (one admitted session on Host B), Fresh fails with a database error (42501) "
     "and Host B logs no further session and no qualification_replica statement", "probe output and both logs"),
    ("R4", "revoked standby reader SELECT", "May_lag fails with a database error (42501) and Host A runs no statement",
     "probe output and both logs"),
    ("R4", "migration owner creates a role", "refused with 42501", "psql exit status and Host A log"),
    ("R9", "over-broad /24 HBA rule", "relay_refused and no START_REPLICATION", "relay outcome and Host A log"),
    ("R9", "revoked WAL generation", "generation_refused and the sender stops", "relay outcome and Host A catalog"),
    ("R9", "revoked generation", "Closed for the tenant reader, no lookup", "probe output and Host B log"),
    ("R9", "wrong approval", "stage configuration before any connection", "probe output and both logs"),
    ("R9", "wrong role or database OID", "stage primary_observation, Host B not dialled", "probe output and Host B log"),
    ("R8", "promoted Host B (existing session)", "promotion_refused", "probe output"),
    ("R8", "promoted Host B (fresh session)", "refused by the v5 guard", "probe output and Host B log"),
    ("R8", "Host A loss", "Fresh fails, May_lag served once, no cross-endpoint retry", "probe output and Host B log"),
    ("R8", "Host B loss", "May_lag fails, Fresh served once, no cross-endpoint retry", "probe output and Host A log"),
    ("R3", "lost COMMIT acknowledgment", "Commit_unknown after one callback, one INSERT, a fresh reader sees the row",
     "probe output and Host A log"),
    ("R6", "tenant T2 visibility", "tenant 2's row absent through the scoped and unscoped v5 reads", "probe output"),
    ("R6", "ungranted projection (42501)", "42501 for the ungranted column", "probe output and Host B log"),
]

# Negatives observed inside the reused fixture modules (fixture_evidence.witness), with the
# fixture flags each one needs. Without the flag the witness never arrives and the run fails.
FIXTURE_WITNESSES = {
    "crossed role certificate (Host B, same CA)": ("--qualify-standby",),
    "crossed role certificate (Host A, SQL CA with WAL DN)": ("--qualify-sql",),
    "crossed role certificate (Host A, WAL certificate)": ("--qualify-sql",),
    "CA separation (SQL DN from the WAL CA)": ("--qualify-sql",),
    "over-broad /24 HBA rule": (),
    "revoked WAL generation": (),
    "temporary column grant with grant option": ("--qualify-fence", "--qualify-tenant"),
    "revoked generation": ("--qualify-fence", "--qualify-tenant"),
    "tenant T2 visibility": ("--qualify-fence", "--qualify-tenant"),
    "wrong approval": ("--qualify-fence", "--qualify-deploy-probe"),
    "wrong role or database OID": ("--qualify-fence", "--qualify-deploy-probe"),
    "ungranted projection (42501)": ("--qualify-standby",),
    "promoted Host B (existing session)": ("--qualify-standby",),
    "promoted Host B (fresh session)": ("--qualify-standby",),
}



def _sql_login_refused(*reasons):
    """A Host A SQL login refused in its own session, for the named reasons ("SQLSTATE message")."""
    return {"outcome": "refused", "receipts": 1, "fatal": 1, "authorized": 0, "statements": 0, "reasons": list(reasons)}


# The facts each negative must report. Values are what the run must observe, not what it prints.
EXPECTED_EVIDENCE = {
    "crossed role certificate (Host B, same CA)": {"outcome": "refused", "receipts": 1, "guard_refusals": 1,
                                                   "business": 0},
    # The crossed roles pass TLS (both client CAs are trusted) and are refused by PostgreSQL's cert
    # map for fw_guard_reader; the CA-separated certificate is refused by the installed guard.
    "crossed role certificate (Host A, SQL CA with WAL DN)": _sql_login_refused(
        '28000 certificate authentication failed for user "fw_guard_reader"'),
    "crossed role certificate (Host A, WAL certificate)": _sql_login_refused(
        '28000 certificate authentication failed for user "fw_guard_reader"'),
    "CA separation (SQL DN from the WAL CA)": _sql_login_refused("28000 FWPQ login profile refused"),
    "over-broad /24 HBA rule": {"outcome": "relay_refused", "exit": 0, "start_replication": 0},
    "revoked WAL generation": {"outcome": "generation_refused", "exit": 0, "senders": 0},
    "temporary column grant with grant option": {"outcome": "tenant-v5-delegation-refused", "grant_option": "t",
                                                 "lookups": 0},
    "revoked generation": {"outcome": "tenant-v5-generation-refused", "lookups": 0},
    "tenant T2 visibility": {"outcome": "tenant-v5-caught-up", "primary_lookups": 0, "standby_lookups": 3},
    "wrong approval": {"stage": "configuration", "connections": 0, "reads": 0},
    "wrong role or database OID": {"role_stage": "primary_observation", "oid_stage": "primary_observation",
                                   "standby_dials": 0, "standby_reads": 0},
    "ungranted projection (42501)": {"outcome": "qualified", "denied": 1},
    "promoted Host B (existing session)": {"outcome": "promotion_refused", "exit": 0, "diagnostics": 0},
    "promoted Host B (fresh session)": {"outcome": "refused", "receipts": 1, "guard_refusals": 1, "business": 0},
    # The standby reader is activated first (its pool holds one admitted session on Host B), so a
    # router that also read the standby for Fresh would leave a session or statement after it.
    "revoked primary reader SELECT": {"outcome": "fresh error database", "denied": 1, "standby_activated": 1,
                                      "standby_receipts": 0, "standby_statements": 0},
    "revoked standby reader SELECT": {"outcome": "lag error database", "denied": 1, "primary_statements": 0},
    "migration owner creates a role": {"exit": 1, "denied": 1, "created": 0},
    "Host A loss": {"fresh": "error", "may_lag": "ok", "standby_lookups": 1, "primary_lookups": 0},
    "Host B loss": {"fresh": "ok", "may_lag": "error", "primary_lookups": 1, "standby_lookups": 0},
    "lost COMMIT acknowledgment": {"outcome": "commit-unknown-one-callback", "inserts": 1,
                                   "fresh_reader": "fresh some unknown"},
}

# TCP connection receipts in each server log over the whole run, each matched with its own
# session's guard admission or FATAL refusal (see receipt_balance); a mismatch fails the run.
# Host A, all from Host B: the WAL stream and the held SQL guard read are admitted; the /24
# relay attempt, the CA-separated SQL certificate and the two crossed-role SQL certificates are
# refused. Host B, all from app: the v5 reader sessions of the reused modules and of this run
# (each single Fresh or May_lag read activates the standby reader first) are admitted; the
# crossed role, the /24 HBA, the CREATEDB drift and the fresh session after promotion are refused.
EXPECTED_RECEIPTS = {
    "host-a": {"receipts": 6, "admitted": 2, "refused": 4},
    "host-b": {"receipts": 23, "admitted": 19, "refused": 4},
}

_RECEIPT = re.compile(r"connection received: host=(\S+) port=\d+")
# Log prefixes: Host A '%n %e %u %c ' (session ID), Host B '%n %e %u %p ' (process ID).
_LINE = re.compile(r"^\S+ \S+ \S+ (\S+) (LOG|FATAL|ERROR|DETAIL|STATEMENT|WARNING|HINT|CONTEXT):  (.*)$", re.M)
_ADMITTED = re.compile(r"FWPQ installed .*guard authorized")
_PASSWORD_LINE = re.compile(r"^[^:\s]+:(\d+|\*):[^:\s]+:[^:\s]+:\S+$", re.M)
WINDOW = 24


def tcp_receipts(log):
    """The peer address of every TCP connection receipt in a server log (Unix receipts excluded)."""
    return [m.group(1) for m in _RECEIPT.finditer(log)]


def receipt_balance(log, peers):
    """Match every TCP connection receipt with its own session's outcome.

    The session field of the log prefix ties each line to one connection. A TCP session is
    admitted when its own session logs a guard authorization, refused when its first outcome is a
    FATAL line, and unaccounted otherwise. Every receipt must also come from an expected peer.
    Unix-socket sessions log `host=[local]` and are not counted.
    """
    sessions, outcome = {}, {}
    for session, level, message in _LINE.findall(log):
        found = _RECEIPT.search(message)
        if found:
            sessions.setdefault(session, found.group(1))
        elif session in sessions and session not in outcome:
            if level == "LOG" and _ADMITTED.search(message):
                outcome[session] = "admitted"
            elif level == "FATAL":
                outcome[session] = "refused"
    values = list(outcome.values())
    return {"receipts": len(sessions), "admitted": values.count("admitted"), "refused": values.count("refused"),
            "unexpected": [peer for peer in sessions.values() if peer not in peers],
            "unaccounted": [session for session in sessions if session not in outcome]}


def any_statements(log, user):
    """Every logged statement by `user`, whatever it names."""
    return len(re.findall(rf"(?m)^\S+ \S+ {re.escape(user)} \S+ LOG:  (?:execute [^:]*|statement): ", log))


def standby_window(before, activated, after, peer, user):
    """Host B facts of one single read, from three snapshots of its log: before the probe, once the
    probe reports the standby reader activated, and after the read. The activation slice must hold
    the reader's admitted session from `peer`; the read window after it must hold no new TCP
    session and no statement by `user`."""
    activation, window = activated[len(before):], after[len(activated):]
    return {"standby_activated": receipt_balance(activation, {peer})["admitted"],
            "standby_receipts": len(tcp_receipts(window)), "standby_statements": any_statements(window, user)}


def receipt_problems(host, balance, expected):
    """Differences between a host's receipt balance and its expected counts (empty when equal)."""
    problems = [f"{host}: {key} {balance[key]} != expected {want}"
                for key, want in expected.items() if balance.get(key) != want]
    if balance.get("unexpected"):
        problems.append(f"{host}: receipts from unexpected peers {balance['unexpected']}")
    if balance.get("unaccounted"):
        problems.append(f"{host}: sessions without an admission or refusal {balance['unaccounted']}")
    if not balance.get("receipts"):
        problems.append(f"{host}: no TCP receipt at all")
    return problems


def evidence_problems(observed, expected):
    """Differences between the witnessed facts and the expected ones (empty when equal)."""
    problems = []
    for name, facts in sorted(expected.items()):
        if name not in observed:
            problems.append(f"no witness for {name}")
        elif observed[name] != facts:
            problems.append(f"{name}: observed {observed[name]} != expected {facts}")
    problems += [f"unexpected witness {name}" for name in sorted(set(observed) - set(expected))]
    return problems


class Witnesses:
    """Negative outcomes reported once each, as facts, by the fixture modules and this run."""

    def __init__(self, expected):
        self.expected, self.observed, self.errors = expected, {}, []

    def record(self, name, facts):
        if name not in self.expected:
            self.errors.append(f"unexpected witness {name}")
        elif name in self.observed:
            self.errors.append(f"witness {name} reported twice")
        else:
            self.observed[name] = dict(facts)

    def problems(self, names=None):
        names = set(self.expected if names is None else names)
        expected = {name: facts for name, facts in self.expected.items() if name in names}
        observed = {name: facts for name, facts in self.observed.items() if name in names}
        return self.errors + evidence_problems(observed, expected)


class FdCapture:
    """Hold everything written to file descriptors 1 and 2, by this process and by every child
    that inherits them, until the sentinel check has read it."""

    def __enter__(self):
        sys.stdout.flush()
        sys.stderr.flush()
        self.read_end, write_end = os.pipe()
        self.saved = (os.dup(1), os.dup(2))
        os.dup2(write_end, 1)
        os.dup2(write_end, 2)
        os.close(write_end)
        self.chunks = []
        self.thread = threading.Thread(target=self._drain, daemon=True)
        self.thread.start()
        return self

    def _drain(self):
        while True:
            chunk = os.read(self.read_end, 65536)
            if not chunk:
                return
            self.chunks.append(chunk)

    def __exit__(self, *exc):
        sys.stdout.flush()
        sys.stderr.flush()
        os.dup2(self.saved[0], 1)
        os.dup2(self.saved[1], 2)
        for fd in self.saved:
            os.close(fd)
        # A child that still holds the pipe keeps it open; its later output is never released.
        self.thread.join(timeout=10)
        return False

    def text(self):
        return b"".join(self.chunks).decode(errors="replace")


def sentinel_run(body, secrets, out):
    """Run `body()` with fd 1 and 2 held (FdCapture). A failure's traceback joins the held text.
    The text is released to `out` only when sentinel_findings finds nothing in it; otherwise only
    the finding names are printed. Returns (exit status, body's result)."""
    failure, result = None, None
    with FdCapture() as held:
        try:
            result = body()
        except BaseException:  # noqa: B036 - any failure's text is scanned before it is shown
            failure = traceback.format_exc()
    text = held.text() + (failure or "")
    findings = sentinel_findings(text, secrets())
    if findings:
        names = ", ".join(sorted(set(finding.split(" of ")[0] for finding in findings)))
        print(f"FAILED sentinel: {len(findings)} finding(s) in {len(text)} characters of held output: {names}",
              file=out, flush=True)
        return 1, None
    out.write(text)
    out.flush()
    return (1, None) if failure else (0, result)


def sentinel_findings(text, secrets):
    """Names of secret material visible in `text`: any 24-character window of a secret, a PEM
    private-key marker, or a password-file line. The secrets are read by the harness only and
    are never printed; the findings name the secret, not its value."""
    findings = []
    for name, value in secrets.items():
        windows = {value[i:i + WINDOW] for i in range(0, max(1, len(value) - WINDOW + 1))}
        if any(window and window in text for window in windows):
            findings.append(f"fragment of {name}")
    if "PRIVATE KEY" in text:
        findings.append("PEM private-key marker")
    if _PASSWORD_LINE.search(text):
        findings.append("password-file line")
    return findings


def row_results(ran):
    """Each row's outcome for the --result file: pass or not_run (postgres-02 has no partial row)."""
    return {row: {"outcome": "pass" if row in ran else "not_run", "reason": None} for row in ROWS}


def pass_line(profile, rows, residuals=()):
    line = f"PASS postgres02-container-hosts {profile} {rows}/{len(ROWS)}"
    return line + (f" residual={','.join(residuals)}" if residuals else "")


# ---------------------------------------------------------------------------------------------
# Live run. Everything below needs a READY preflight; nothing above contacts an engine.

import argparse  # noqa: E402
import json  # noqa: E402
from pathlib import Path  # noqa: E402
import select  # noqa: E402
import subprocess  # noqa: E402
import time  # noqa: E402

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
for _path in (HERE, ROOT / "test", ROOT / "test/pq_postgres", ROOT / "test/pq_sql_server"):
    if str(_path) not in sys.path:
        sys.path.insert(0, str(_path))

ROUTE_WRITER, PRIMARY_READER_LOGIN, STANDBY_READER = "fw_route_writer", "fw_primary_reader", "qualification_replica"
MIGRATION_OWNER = "fw_migration_owner"
WRITER_SOCKET = "/fence-writer"
HOST_A, HOST_B, APP_ADDRESS = "172.30.249.10", "172.30.249.11", "172.30.249.12"
ENGINE_DNS = "127.0.0.11"
FIXTURE_FLAGS = ("--separate-storage", "--qualify-sql", "--qualify-standby", "--qualify-fence", "--qualify-tenant",
                 "--qualify-deploy-probe")
OUTPUT_SCHEMA = ROOT / "docs/pq-postgres-private-standby-output-v1.schema.json"
R4_WITNESSES = ("crossed role certificate (Host B, same CA)", "crossed role certificate (Host A, SQL CA with WAL DN)",
                "crossed role certificate (Host A, WAL certificate)", "CA separation (SQL DN from the WAL CA)",
                "temporary column grant with grant option", "revoked primary reader SELECT",
                "revoked standby reader SELECT", "migration owner creates a role")
R8_WITNESSES = ("Host A loss", "Host B loss", "promoted Host B (existing session)", "promoted Host B (fresh session)")


def statements(log, user, needle, verb="SELECT"):
    """Logged statements (log_statement=all) by `user` that mention `needle` and start with `verb`."""
    pattern = re.compile(rf"^\S+ \S+ {re.escape(user)} (?:\S+ )?LOG:  (?:execute [^:]*|statement): {verb}\b.*{re.escape(needle)}",
                         re.M)
    return len(pattern.findall(log))


def logged_statements(log, user):
    """The full text of every statement `user` sent (log_statement=all), continuation lines included."""
    return re.findall(rf"(?ms)^\S+ \S+ {re.escape(user)} \S+ LOG:  statement: (.*?)(?=^\d+\.\d+ |\Z)", log)


def denied(log, user, message):
    """ERROR lines with SQLSTATE 42501 for `user` whose message starts with `message`."""
    return len(re.findall(rf"(?m)^\S+ 42501 {re.escape(user)} \S+ ERROR:  {re.escape(message)}", log))


def listening(exec_in, node):
    """TCP listening sockets of a container, as (address, port) pairs, from /proc/net/tcp and tcp6."""
    found = []
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        for row in exec_in(node, "cat", table, root=True).splitlines()[1:]:
            fields = row.split()
            if fields[3] != "0A":
                continue
            address, port = fields[1].split(":")
            if len(address) == 8:
                address = ".".join(str(int(address[i:i + 2], 16)) for i in (6, 4, 2, 0))
            found.append((address, int(port, 16)))
    return sorted(found)


class Run:
    def __init__(self, profile):
        self.profile = profile
        self.rows = {row: [] for row in ROWS}
        self.witnesses = Witnesses(EXPECTED_EVIDENCE)
        self.outputs = []
        self.secrets = {}
        self.timing = {}

    def row(self, name, statement):
        """Record and print a row. Call only after every assertion the statement depends on."""
        self.rows[name].append(statement)
        print(f"{name}: {statement}", flush=True)

    def require(self, names):
        problems = self.witnesses.problems(names)
        assert not problems, problems

    # -- probes --------------------------------------------------------------------------------
    def probe_command(self, ctx, *argv):
        return [ctx.docker_cli, *ctx.docker_target, "exec", "-i", "--user", "65534:65534", ctx.app,
                "env", "EIO_BACKEND=posix", str(ctx.stage / "libexec/private-router-bridge-probe"), *map(str, argv)]

    def common(self, ctx, mode):
        pins, candidate = ctx.fence["pins"], ctx.fence["candidate"]
        return (mode, ctx.system, pins[0], pins[1], candidate[0], candidate[1],
                ctx.stage / "lib/framework-db-pq/framework-pq-transport-helper", ctx.fence["reader_socket"],
                WRITER_SOCKET)

    def single(self, ctx, mode, key):
        """One Fresh or May_lag read of `key` through the router, after the probe has activated the
        standby reader. Returns the probe's outcome line and both logs as they were once the
        activation was reported, before the read."""
        child, receive, send = self.interactive(ctx, (mode, key, *self.common(ctx, mode)[1:]))
        try:
            receive(f"{mode} activated", seconds=30)
            activated = self.logs(ctx)
            send("read")
            outcome = self.finish(child, mode).strip()
        finally:
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=5)
        return outcome, activated

    def interactive(self, ctx, argv):
        child = subprocess.Popen(self.probe_command(ctx, *argv), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, env=ctx.docker_env)

        def receive(*wanted, seconds=15):
            assert select.select([child.stdout], [], [], seconds)[0], f"probe timed out waiting for {wanted}"
            line = child.stdout.readline().decode(errors="replace").strip()
            assert line in wanted, f"probe printed {line!r}, expected one of {wanted} (exit {child.poll()})"
            return line

        def send(line):
            child.stdin.write(line.encode() + b"\n")
            child.stdin.flush()
        return child, receive, send

    def finish(self, child, what):
        stdout, stderr = child.communicate(timeout=15)
        assert child.returncode == 0 and stderr == b"", f"{what} probe exit {child.returncode}"
        return stdout.decode()

    def migrate(self, ctx, statement):
        """Run application schema statements as the migration owner, from `app` over Host A's
        co-located socket (peer-mapped, Unix only)."""
        return ctx.run(ctx.app, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", WRITER_SOCKET, "-p", ctx.port,
                       "-U", MIGRATION_OWNER, "-d", "postgres", "-c", statement)

    def replayed(self, ctx):
        position = ctx.primary_sql("SELECT pg_current_wal_flush_lsn()")
        ctx.await_value(lambda: ctx.standby_sql(f"SELECT pg_last_wal_replay_lsn() >= '{position}'::pg_lsn") == "t",
                        "Host B did not replay")

    def logs(self, ctx):
        return ctx.primary_log_text(), ctx.standby_log_text()

    def timed(self, name, call, *args):
        start = time.monotonic()
        try:
            return call(*args)
        finally:
            self.timing[name] = round(time.monotonic() - start, 1)

    # -- hooks ---------------------------------------------------------------------------------
    def provision(self, ctx):
        ctx.primary_sql(f"""CREATE ROLE {MIGRATION_OWNER} LOGIN; CREATE ROLE {ROUTE_WRITER} LOGIN;
          CREATE ROLE {PRIMARY_READER_LOGIN} LOGIN;
          GRANT CONNECT ON DATABASE postgres TO {MIGRATION_OWNER}, {ROUTE_WRITER}, {PRIMARY_READER_LOGIN};
          GRANT CREATE ON SCHEMA public TO {MIGRATION_OWNER}""")
        # The application migration runs as the migration owner, not the admin channel. Host A is
        # still in bootstrap here (its own socket only, local trust); later migrations use the
        # peer-mapped co-located socket (migrate).
        ctx.run(ctx.primary, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", ctx.primary_local, "-p", ctx.port,
                "-U", MIGRATION_OWNER, "-d", "postgres", "-c", f"""
          CREATE TABLE public.fw_route_marker(id bigint PRIMARY KEY, body text NOT NULL);
          GRANT INSERT(id, body), SELECT(id) ON public.fw_route_marker TO {ROUTE_WRITER};
          GRANT SELECT(id, body) ON public.fw_route_marker TO {PRIMARY_READER_LOGIN}, {STANDBY_READER}""")

    def during_stream(self, ctx):
        # The relay session is bounded (54 s), so only the checks that need streaming run here.
        start = time.monotonic()
        self.collect_secrets(ctx)
        self.lineage(ctx)
        self.route(ctx)
        self.revoked_standby_select(ctx)
        self.timing["during_stream"] = round(time.monotonic() - start, 1)

    def lineage(self, ctx):
        """R10: out-of-band lineage, read through the admin channels on each host."""
        a = ctx.primary_sql("SELECT (pg_control_system()).system_identifier, (pg_control_checkpoint()).timeline_id")
        b = ctx.standby_sql("SELECT (pg_control_system()).system_identifier, pg_is_in_recovery()")
        assert a.split("|")[0] == b.split("|")[0] == ctx.system and b.endswith("|t")
        sender = ctx.primary_sql(f"""SELECT r.client_addr, s.version, s.cipher FROM pg_stat_replication r
            JOIN pg_stat_ssl s USING(pid) WHERE r.usename='fw_wal_receiver' AND r.state='streaming'""")
        assert sender == f"{HOST_B}|TLSv1.3|TLS_AES_256_GCM_SHA384", sender
        receiver = ctx.standby_sql("SELECT status, sender_host, received_tli FROM pg_stat_wal_receiver")
        status, sender_host, tli = receiver.split("|")
        assert status == "streaming" and sender_host.startswith("/qa/") and tli == ctx.timeline, receiver
        self.row("R10", f"system identifier {ctx.system} on Host A and Host B (pg_control_system), timeline {ctx.timeline}; "
                        f"Host A sends WAL to {HOST_B} over TLSv1.3/TLS_AES_256_GCM_SHA384 (pg_stat_replication); "
                        f"Host B's receiver is streaming from the relay's local socket directory {sender_host} "
                        f"(pg_stat_wal_receiver), which dials {HOST_A}:55432")

    def route(self, ctx):
        """R1 and R2 through the trusted composition read_router ~primary ~standby."""
        def served(old, new):
            return (statements(new[0], PRIMARY_READER_LOGIN, "fw_route_marker")
                    - statements(old[0], PRIMARY_READER_LOGIN, "fw_route_marker"),
                    statements(new[1], STANDBY_READER, "fw_route_marker")
                    - statements(old[1], STANDBY_READER, "fw_route_marker"))
        paused = False
        child, receive, send = self.interactive(ctx, self.common(ctx, "route"))
        try:
            ctx.standby_sql("SELECT pg_wal_replay_pause()")
            paused = True
            ctx.await_value(lambda: ctx.standby_sql("SELECT pg_get_wal_replay_pause_state()") == "paused",
                            "Host B replay did not pause")
            receive("route-written")
            flushed = ctx.primary_sql("SELECT pg_current_wal_flush_lsn()")
            ctx.await_value(lambda: ctx.standby_sql(f"""SELECT pg_last_wal_receive_lsn() >= '{flushed}'::pg_lsn
                 AND pg_last_wal_replay_lsn() < '{flushed}'::pg_lsn""") == "t", "Host B did not receive the write")
            logs0 = self.logs(ctx)
            send("paused")
            receive("route-fresh")
            logs1 = self.logs(ctx)
            assert served(logs0, logs1) == (1, 0), f"Fresh read was served by {served(logs0, logs1)}"
            recovery = (ctx.primary_sql("SELECT pg_is_in_recovery()"), ctx.standby_sql("SELECT pg_is_in_recovery()"))
            assert recovery == ("f", "t"), recovery
            send("fresh-observed")
            receive("route-lag-absent")
            logs2 = self.logs(ctx)
            assert served(logs1, logs2) == (0, 1), f"paused May_lag read was served by {served(logs1, logs2)}"
            ctx.standby_sql("SELECT pg_wal_replay_resume()")
            paused = False
            self.replayed(ctx)
            send("replayed")
            receive("route-may-lag")
            logs3 = self.logs(ctx)
            assert served(logs2, logs3) == (0, 1), f"May_lag read was served by {served(logs2, logs3)}"
            send("lag-observed")
            receive("route-reader-write-refused")
            self.finish(child, "route")
        finally:
            if paused:
                ctx.standby_sql("SELECT pg_wal_replay_resume()")
            if child.poll() is None:
                child.kill()
                child.communicate(timeout=5)
        a3, b3 = self.logs(ctx)
        inserts_a = statements(a3, ROUTE_WRITER, "fw_route_marker", "INSERT")
        assert inserts_a == 1 and "fw_route_marker" not in "".join(
            line for line in b3.splitlines() if "INSERT" in line), "a write reached Host B"
        assert re.search(rf"(?m)^\S+ 42501 {PRIMARY_READER_LOGIN} ", a3), "the primary reader's write was not refused"
        assert ctx.primary_sql("SELECT body FROM public.fw_route_marker WHERE id=801") == "routed"
        assert ctx.primary_sql("SELECT count(*) FROM public.fw_route_marker WHERE id=802") == "0"
        self.row("R1", "Fresh read served by Host A over the co-located socket (one fw_primary_reader SELECT in Host A's "
                       "log, none in Host B's; Host A not in recovery); May_lag reads served by Host B over v5 PQ TLS "
                       "(one qualification_replica SELECT each in Host B's log, none in Host A's; Host B in recovery)")
        self.row("R2", "with Host B's replay paused after it received the write, Fresh saw the marker on Host A and "
                       "May_lag returned none from Host B; after resume and replay May_lag saw it; the write ran once on "
                       "Host A as fw_route_writer, no INSERT reached Host B, the primary reader's INSERT was refused "
                       "with 42501")

    def revoked_standby_select(self, ctx):
        """R4: the migration owner revokes the standby reader's SELECT; May_lag fails on Host B and
        Host A runs nothing. The grant is restored and replayed for the later rows."""
        before = self.logs(ctx)
        self.migrate(ctx, f"REVOKE SELECT(id, body) ON public.fw_route_marker FROM {STANDBY_READER}")
        try:
            self.replayed(ctx)
            outcome, _ = self.single(ctx, "lag", 801)
            after = self.logs(ctx)
        finally:
            self.migrate(ctx, f"GRANT SELECT(id, body) ON public.fw_route_marker TO {STANDBY_READER}")
            self.replayed(ctx)
        new_a, new_b = after[0][len(before[0]):], after[1][len(before[1]):]
        self.witnesses.record("revoked standby reader SELECT", {
            "outcome": outcome, "denied": denied(new_b, STANDBY_READER, "permission denied for table fw_route_marker"),
            "primary_statements": any_statements(new_a, PRIMARY_READER_LOGIN)})

    def privileges(self, ctx):
        """R4: least privilege of every login, from Host A's catalog, Host B's replayed copy and the
        floor cluster; the migration owner and its refusal."""
        query = """SELECT string_agg(format('%s:%s%s%s%s%s', rolname, rolsuper::int, rolcreaterole::int,
                     rolcreatedb::int, rolbypassrls::int, rolreplication::int), ',' ORDER BY rolname)
                   FROM pg_roles WHERE rolcanlogin"""
        roles = dict(item.split(":") for item in ctx.primary_sql(query).split(","))
        assert ctx.standby_sql(query) == ctx.primary_sql(query)
        assert roles.pop("fw_admin") == "11111", "fw_admin is not the bootstrap superuser"
        assert roles.pop("fw_wal_receiver") == "00001"
        assert MIGRATION_OWNER in roles and all(flags == "00000" for flags in roles.values()), roles
        for login in roles:
            creates = ctx.primary_sql(f"""SELECT has_schema_privilege('{login}', 'public', 'CREATE'),
                has_database_privilege('{login}', 'postgres', 'CREATE')""")
            assert creates == ("t|f" if login == MIGRATION_OWNER else "f|f"), (login, creates)
        owners = dict(item.split(":") for item in ctx.primary_sql("""SELECT string_agg(c.relname || ':' ||
            pg_get_userbyid(c.relowner), ',' ORDER BY c.relname) FROM pg_class c JOIN pg_namespace n
            ON n.oid=c.relnamespace WHERE n.nspname='public' AND pg_get_userbyid(c.relowner) <> 'fw_admin'""").split(","))
        assert set(owners.values()) == {MIGRATION_OWNER}, "a runtime login owns a relation"
        migrated = sorted(name for name in owners if name in ("fw_route_marker", "demo_tenant_notes"))
        assert migrated == ["demo_tenant_notes", "fw_route_marker"], owners
        log_a = ctx.primary_log_text()
        def migrations(user):
            return [text for text in logged_statements(log_a, user) if "CREATE TABLE" in text
                    and ("demo_tenant_notes" in text or "fw_route_marker" in text)]
        assert len(migrations(MIGRATION_OWNER)) == 1, "the tenant migration did not run once as the migration owner"
        assert not migrations("fw_admin"), "the admin channel ran an application migration"
        tcp_rules = ctx.primary_sql(f"""SELECT count(*) FROM pg_hba_file_rules WHERE type <> 'local' AND auth_method <> 'reject'
            AND NOT (user_name <@ ARRAY['fw_guard_reader','fw_wal_receiver']::text[])""")
        owner_rules = ctx.primary_sql(f"""SELECT count(*) FROM pg_hba_file_rules WHERE type <> 'local'
            AND '{MIGRATION_OWNER}' = ANY(user_name)""")
        assert tcp_rules == owner_rules == "0", "the migration owner or another login has a TCP rule on Host A"
        readers = f"'{PRIMARY_READER_LOGIN}','{STANDBY_READER}','fw_guard_reader','fw_deploy_primary_reader'"
        mutation = ctx.primary_sql(f"""SELECT count(*) FROM information_schema.role_table_grants
            WHERE grantee IN ({readers}) AND privilege_type <> 'SELECT'""")
        mutation_columns = ctx.primary_sql(f"""SELECT count(*) FROM information_schema.column_privileges
            WHERE grantee IN ({readers}) AND privilege_type <> 'SELECT'""")
        assert mutation == mutation_columns == "0", "a reader login can mutate"
        # An owner's own privileges are listed with itself as grantor; anything granted on to
        # another login is counted.
        delegable = ctx.primary_sql("""SELECT count(*) FROM information_schema.column_privileges
            WHERE is_grantable='YES' AND grantee <> grantor""")
        assert delegable == "0", "a login holds a grant option"
        destructive = ctx.primary_sql("""SELECT count(*) FROM information_schema.role_table_grants
            WHERE grantee <> grantor AND privilege_type IN ('TRUNCATE','REFERENCES','TRIGGER')""")
        assert destructive == "0"
        floor = ctx.run(ctx.standby, "psql", "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", "/qa/floor-local", "-p", "5432",
                        "-U", "fw_admin", "-d", "fw_wal_policy", "-c", f"""{query.replace('WHERE rolcanlogin',
                        "WHERE rolcanlogin AND rolname <> 'fw_admin'")};
            SELECT count(*) FROM information_schema.role_table_grants WHERE grantee='fw_floor_reader'
              AND privilege_type <> 'SELECT';
            SELECT count(*) FROM information_schema.column_privileges WHERE grantee='fw_floor_reader'
              AND privilege_type <> 'SELECT'""").split()
        floor_roles = dict(item.split(":") for item in floor[0].split(","))
        assert floor_roles.get("fw_floor_reader") == "00000" and all(v == "00000" for v in floor_roles.values()), floor_roles
        assert floor[1:] == ["0", "0"], "the floor reader can mutate"
        before = ctx.primary_log_text()
        try:
            self.migrate(ctx, "CREATE ROLE fw_migration_probe_role")
            code = 0
        except subprocess.CalledProcessError as error:
            code = error.returncode
        observed = ctx.primary_log_text()[len(before):]
        self.witnesses.record("migration owner creates a role", {
            "exit": code, "denied": denied(observed, MIGRATION_OWNER, "permission denied to create role"),
            "created": int(ctx.primary_sql("SELECT count(*) FROM pg_roles WHERE rolname='fw_migration_probe_role'"))})
        self.logins = (sorted(roles), sorted(floor_roles))

    def revoked_primary_select(self, ctx):
        """R4: the migration owner revokes the primary reader's SELECT. The probe activates the
        standby reader first, so a pool to Host B exists; Fresh then fails on Host A, and after the
        activation Host B logs no new session and no statement by the standby reader. The grant is
        restored for the later rows."""
        before = self.logs(ctx)
        self.migrate(ctx, f"REVOKE SELECT(id, body) ON public.fw_route_marker FROM {PRIMARY_READER_LOGIN}")
        try:
            outcome, activated = self.single(ctx, "fresh", 801)
            after = self.logs(ctx)
        finally:
            self.migrate(ctx, f"GRANT SELECT(id, body) ON public.fw_route_marker TO {PRIMARY_READER_LOGIN}")
        new_a = after[0][len(before[0]):]
        self.witnesses.record("revoked primary reader SELECT", {
            "outcome": outcome, "denied": denied(new_a, PRIMARY_READER_LOGIN, "permission denied for table fw_route_marker"),
            **standby_window(before[1], activated[1], after[1], APP_ADDRESS, STANDBY_READER)})

    def least_privilege(self, ctx):
        self.privileges(ctx)
        self.revoked_primary_select(ctx)
        self.require(R4_WITNESSES)
        logins, floor_logins = self.logins
        self.row("R4", f"Host A logins: {', '.join(logins)}, plus fw_admin (bootstrap superuser, admin channel) and "
                       "fw_wal_receiver (REPLICATION only); none has superuser, CREATEROLE, CREATEDB, BYPASSRLS or "
                       f"REPLICATION, CREATE on the database, a grant option or TRUNCATE/REFERENCES/TRIGGER granted to it; "
                       f"only {MIGRATION_OWNER} may create in schema public and it owns the migrated tables "
                       "(fw_route_marker, the tenant schema), migrated over Host A's Unix sockets only (no TCP rule), "
                       "and its CREATE ROLE was refused with 42501; reader logins hold SELECT only (same on Host B); "
                       f"floor cluster logins {', '.join(floor_logins)} likewise, the floor reader SELECT only; crossed "
                       "role certificates on Host A and Host B, the CA-separated certificate and the delegable grant "
                       "were refused (each Host A refusal by its pinned reason); with the standby reader activated, revoking the "
                       "primary reader's SELECT failed Fresh and Host B logged no further session or statement, "
                       "revoking the standby reader's SELECT failed May_lag with no statement on Host A")

    def commit_unknown(self, ctx):
        """R3: lost COMMIT acknowledgement through an app-local gate to Host A's socket."""
        ctx.exec_in(ctx.app, "mkdir", "-m", "700", "/qa/gate")
        gate = subprocess.Popen([ctx.docker_cli, *ctx.docker_target, "exec", "-i", "--user", "65534:65534", ctx.app,
                                 "python3", "-B", "/fixture/commit_gate.py", "/qa/gate",
                                 f"{WRITER_SOCKET}/.s.PGSQL.55432"],
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ctx.docker_env)
        probe = None
        try:
            def gate_line(seconds=20):
                assert select.select([gate.stdout], [], [], seconds)[0], "commit gate timed out"
                return gate.stdout.readline().decode().strip()
            assert gate_line() == "gate-ready"
            before = statements(ctx.primary_log_text(), ROUTE_WRITER, "fw_route_marker", "INSERT")
            probe = subprocess.Popen(self.probe_command(ctx, "commit", "/qa/gate"), stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ctx.docker_env)
            assert gate_line() == "gate-held"
            committed = ctx.primary_sql("SELECT body FROM public.fw_route_marker WHERE id=803")
            assert committed == "unknown", "the withheld COMMIT was not durable on Host A"
            gate.stdin.write(b"release\n")
            gate.stdin.flush()
            assert gate_line() == "gate-dropped"
            stdout, stderr = probe.communicate(timeout=20)
            assert probe.returncode == 0 and stderr == b"", f"commit probe exit {probe.returncode}"
            gate.communicate(timeout=10)
            after = statements(ctx.primary_log_text(), ROUTE_WRITER, "fw_route_marker", "INSERT")
        finally:
            for child in (probe, gate):
                if child is not None and child.poll() is None:
                    child.kill()
                    child.communicate(timeout=5)
        # A fresh reader, through the router as the primary reader, observes the actual outcome.
        fresh, _ = self.single(ctx, "fresh", 803)
        self.witnesses.record("lost COMMIT acknowledgment", {
            "outcome": stdout.decode().strip(), "inserts": after - before, "fresh_reader": fresh})
        self.require(("lost COMMIT acknowledgment",))
        self.row("R3", "a lost COMMIT acknowledgement gave Commit_unknown after one callback; Host A's log has one "
                       "INSERT and no retry; a fresh Fresh read as fw_primary_reader observed the committed row")

    def deployment_offline(self, ctx):
        """R9 offline: --check-private-standby over the reviewed declaration (no connection)."""
        pins = ctx.fence["pins"]
        fields = dict(standby_host="2" * 32, app_host="3" * 32, standby_address=HOST_B, app_address=APP_ADDRESS,
                      port=5432, system_identifier=ctx.system, server_dns="standby-reader.db.test",
                      server_ca_spki=pins[0], reader_role=STANDBY_READER, database="postgres",
                      reader_cn="qualification-replica", reader_ca_spki=pins[1], evidence="e" * 96,
                      expected=ctx.fence["enrollment"])
        command = [ctx.docker_cli, *ctx.docker_target, "exec", "-i", "--user", "65534:65534", ctx.app,
                   str(ctx.stage / "bin/framework-pq-deployment-probe"), "--check-private-standby"]
        payload = "".join(f"{k}={v}\n" for k, v in fields.items()).encode()
        before = self.logs(ctx)
        done = subprocess.run(command, input=payload, capture_output=True, timeout=25, env=ctx.docker_env)
        result = json.loads(done.stdout)
        assert done.returncode == 0 and done.stderr == b"" and self.schema.accepts(result)
        assert result == {"schema_version": 1, "operation": "check-private-standby", "ok": True}
        assert self.logs(ctx) == before, "the offline check opened a connection"
        wrong = subprocess.run(command, input=payload.replace(ctx.fence["enrollment"].encode(), b"0" * 96),
                               capture_output=True, timeout=25, env=ctx.docker_env)
        refused = json.loads(wrong.stderr)
        assert wrong.returncode == 2 and wrong.stdout == b"" and self.schema.accepts(refused) \
            and refused["stage"] == "configuration"
        self.outputs += [result, refused]

    def tenant(self, ctx):
        """R5: Kit tenant writes on Host A's local socket, foreign rows, a second tenant and revocation in a unit."""
        child, receive, send = self.interactive(ctx, ("tenant", WRITER_SOCKET))
        revoke = None
        try:
            receive("tenant-own-rows")
            receive("tenant-foreign-rows")
            second = receive("tenant-second-bind-refused", "tenant-second-use-refused")
            receive("tenant-in-unit")
            revoke = subprocess.Popen([ctx.docker_cli, *ctx.docker_target, "exec", "-i", "--user", "65534:65534",
                                       ctx.primary, "env", "PGPASSFILE=/qa/fence-admin.pgpass", str(ctx.pg / "psql"),
                                       "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", str(ctx.primary_local), "-p", "55432",
                                       "-U", "fw_admin", "-d", "postgres", "-c",
                                       "UPDATE public.fw_tenant_bindings SET active=false WHERE login_name='fw_fence_writer'"],
                                      stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ctx.docker_env)
            time.sleep(2)
            waiting = ctx.primary_sql("""SELECT count(*) FROM pg_stat_activity WHERE usename='fw_admin'
                AND wait_event_type='Lock' AND query LIKE 'UPDATE public.fw_tenant_bindings%'""")
            blocked = revoke.poll() is None and waiting == "1"
            send("commit")
            receive("tenant-unit-committed")
            revoke.communicate(timeout=15)
            assert revoke.returncode == 0, "the revocation failed"
            send("next")
            after = receive("tenant-revoked-unsafe-role", "tenant-revoked-other-error")
            self.finish(child, "tenant")
        finally:
            for process in (child, revoke):
                if process is not None and process.poll() is None:
                    process.kill()
                    process.communicate(timeout=5)
        unit_row = ctx.primary_sql("SELECT count(*) FROM public.demo_tenant_notes WHERE note_key='r5-unit' AND tenant_id=1")
        assert unit_row == "1" and ctx.primary_sql(
            "SELECT count(*) FROM public.demo_tenant_notes WHERE note_key IN ('r5','r5-after')") == "0"
        assert ctx.primary_sql("SELECT body FROM public.demo_tenant_notes WHERE id=1") == "foreign control"
        assert blocked, "the revocation did not wait on the binding lock during the open unit"
        assert after == "tenant-revoked-unsafe-role", after
        self.row("R5", "Tenant_notes bound to tenant 1 as fw_fence_writer on Host A's local socket created, updated, "
                       "found and removed its row; update and remove of tenant 2's row returned false and left it "
                       f"unchanged; tenant 2: {second}; a revocation during an open unit waited on the binding lock "
                       "until the unit committed (the unit's row is committed), and the next write gave Unsafe_role")

    def loss(self, ctx):
        done = subprocess.run(self.probe_command(ctx, *self.common(ctx, "loss")), capture_output=True, timeout=60,
                              env=ctx.docker_env)
        assert done.returncode == 0 and done.stderr == b"", f"loss probe exit {done.returncode}"
        lines = done.stdout.decode().split()
        return dict(zip(lines[0::2], lines[1::2]))

    def lookups(self, before, after):
        return (statements(after[0], PRIMARY_READER_LOGIN, "fw_route_marker")
                - statements(before[0], PRIMARY_READER_LOGIN, "fw_route_marker"),
                statements(after[1], STANDBY_READER, "fw_route_marker")
                - statements(before[1], STANDBY_READER, "fw_route_marker"))

    def after_revocation(self, ctx):
        """R4, R3, R9 offline and R5 (none needs the stream), then R8: Host B loss, then Host A loss,
        after the WAL revocation (the reviewed relay bounds a streaming session to 54 s) and before
        promotion."""
        self.collect_secrets(ctx)
        self.least_privilege(ctx)
        self.commit_unknown(ctx)
        self.deployment_offline(ctx)
        self.tenant(ctx)
        # The spec's order: Host B first, then Host A, each restarted before the next step.
        before = self.logs(ctx)
        ctx.stop_standby()
        try:
            outcome = self.loss(ctx)
        finally:
            ctx.start_standby()
        ctx.await_value(lambda: ctx.standby_sql("SELECT pg_is_in_recovery()") == "t", "Host B did not come back")
        primary, standby = self.lookups(before, self.logs(ctx))
        self.witnesses.record("Host B loss", {"fresh": outcome.get("fresh"), "may_lag": outcome.get("may_lag"),
                                              "primary_lookups": primary, "standby_lookups": standby})
        before = self.logs(ctx)
        ctx.stop_primary()
        try:
            outcome = self.loss(ctx)
        finally:
            ctx.start_primary()
        primary, standby = self.lookups(before, self.logs(ctx))
        self.witnesses.record("Host A loss", {"fresh": outcome.get("fresh"), "may_lag": outcome.get("may_lag"),
                                              "standby_lookups": standby, "primary_lookups": primary})

    def after_promotion(self, ctx):
        self.require(R8_WITNESSES)
        self.row("R8", "Host B loss: May_lag failed and Fresh was served by Host A once, none on Host B; Host A loss: "
                       "Fresh failed and May_lag was served by Host B once, none on Host A; promoted Host B refused "
                       "the existing session (promotion_refused) and a fresh session (v5 guard refusal)")
        self.receipts(ctx)
        self.collect_secrets(ctx)

    def receipts(self, ctx):
        """R7: TCP connection receipts, matched per session and against the expected count, and listeners."""
        log_a, log_b = self.logs(ctx)
        a = receipt_balance(log_a, {HOST_B})
        b = receipt_balance(log_b, {APP_ADDRESS})
        self.balance = (a, b)
        problems = (receipt_problems("host-a", a, EXPECTED_RECEIPTS["host-a"])
                    + receipt_problems("host-b", b, EXPECTED_RECEIPTS["host-b"]))
        assert not problems, problems
        # 127.0.0.11 is the engine's embedded DNS resolver, present in every user-network container's
        # namespace on loopback only; it is recorded and excluded, nothing else may listen.
        listeners = {node: [entry for entry in listening(ctx.exec_in, name) if entry[0] != ENGINE_DNS]
                     for node, name in (("host-a", ctx.primary), ("host-b", ctx.standby), ("app", ctx.app))}
        assert listeners == {"host-a": [(HOST_A, 55432)], "host-b": [(HOST_B, 5432)], "app": []}, listeners
        self.row("R7", f"Host A logged {a['receipts']} TCP sessions, all from {HOST_B}: {a['admitted']} admitted by "
                       f"the guard and {a['refused']} refused, each in its own session; Host B logged {b['receipts']} "
                       f"TCP sessions, all from {APP_ADDRESS}: {b['admitted']} admitted and {b['refused']} refused; "
                       "both equal the expected counts; listeners: Host A "
                       f"{HOST_A}:55432, Host B {HOST_B}:5432, app none (besides the engine's loopback DNS resolver "
                       f"{ENGINE_DNS})")

    def collect_secrets(self, ctx, strict=True):
        """Read private keys and the admin password into memory for the sentinel check. Never printed.
        Called through the fixture's secrets hook once the keys are issued and again before cleanup
        (strict=False: a node that cannot be read is skipped, so the run's own failure is kept), and
        at three points of the run, so material removed later in the run is still covered. A skipped
        node is named (its name only) so the scan's coverage is visible."""
        skipped = []
        for node in (ctx.primary, ctx.standby, ctx.app):
            try:
                self._collect_node(ctx, node)
            except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
                if strict:
                    raise
                skipped.append(node)
        if skipped:
            print(f"secrets: could not read {', '.join(skipped)} (names only); "
                  "secret material on it is not in the scan", flush=True)
        if strict:
            assert self.secrets, "no secret material was found to check against"

    def _collect_node(self, ctx, node):
        import base64
        names = ctx.exec_in(node, "find", "/qa", "-type", "f", "(", "-name", "*.key", "-o", "-name", "*.pk8",
                            "-o", "-name", "*.pgpass", "-o", "-name", "*.bundle", ")", root=True).split()
        for name in names:
            data = ctx.exec_in(node, "cat", name, root=True, binary=True)
            text = data.decode("ascii", errors="ignore")
            if "-----BEGIN" in text:
                body = "".join(line for line in text.splitlines() if line and not line.startswith("-----"))
                self.secrets[f"{node}:{name}"] = body
            elif name.endswith(".pgpass"):
                for index, line in enumerate(text.splitlines()):
                    self.secrets[f"{node}:{name}:{index}"] = line.rsplit(":", 1)[-1]
            else:
                self.secrets[f"{node}:{name}"] = base64.b64encode(data).decode()


def live(engine, args, artifacts, state=None):
    import private_bridge_fixture as fixture
    import private_bridge_deploy as deploy
    import fixture_evidence
    from discovery_schema import DiscoverySchema

    run = Run(args.profile)
    if state is not None:
        state["run"] = run
    run.schema = DiscoverySchema(json.loads(OUTPUT_SCHEMA.read_text()))

    def observe(result):
        assert run.schema.accepts(result), "a deployment probe output is outside the v1 schema"
        run.outputs.append(result)
    deploy.RESULT_OBSERVERS.append(observe)
    fixture_evidence.OBSERVERS.append(run.witnesses.record)
    removed = {}
    hooks = {"local_peers": [(ROUTE_WRITER, ROUTE_WRITER), (PRIMARY_READER_LOGIN, PRIMARY_READER_LOGIN),
                             (MIGRATION_OWNER, MIGRATION_OWNER)],
             "fixture_scripts": ("commit_gate.py",), "provision": run.provision, "migrate": run.migrate,
             "secrets": lambda nodes: run.collect_secrets(nodes, strict=False),
             "during_stream": run.during_stream, "after_revocation": run.after_revocation,
             "after_promotion": run.after_promotion, "cleaned": removed.update}
    fixture_args = fixture.parse(["--native-volume", artifacts["native"]["volume"],
                                  "--stage-volume", artifacts["stages"][args.profile]["volume"],
                                  "--image", artifacts["build_image"]["id"], *FIXTURE_FLAGS])
    try:
        fixture.run(fixture_args, hooks, engine=engine)
    finally:
        deploy.RESULT_OBSERVERS.remove(observe)
        fixture_evidence.OBSERVERS.remove(run.witnesses.record)
    problems = run.witnesses.problems()
    assert not problems, problems
    phases = {r.get("phase") for r in run.outputs if r.get("ok") and r.get("operation") == "qualify-private-standby"}
    assert phases == {"paused", "caught_up"}, phases
    run.row("R6", "remote tenant reads on Host B through the v5 reader: tenant 1's rows visible, tenant 2's row absent, "
                  "the ungranted projection failed with 42501, lag, RLS, OID, delegable grant, binding and generation "
                  "refusals (private_bridge_tenant); the fence refused an unreplayed write and returned it through v5 "
                  "after catch-up")
    run.row("R9", f"{len(run.outputs)} deployment probe outputs matched the v1 output schema, including paused and "
                  "caught_up; --check-private-standby passed offline and refused a wrong approval; "
                  "--authorized-private-standby-read-only refused the wrong approval with no connection, the wrong role "
                  "and database OID, the temporary column grant and the lag; the relay refused the /24 HBA and the "
                  "revoked generation; --check-config and --authorized-read-only are not run (Amendment 8)")
    for row, name, _, channel in NEGATIVES:
        print(f"negative {row} {name}: {run.witnesses.observed[name]} ({channel})", flush=True)
    print(f"timing (s): {run.timing}", flush=True)
    assert all(run.rows[row] for row in ROWS), [row for row in ROWS if not run.rows[row]]
    assert removed.get("containers") and len(removed["containers"]) == 3, removed
    return run


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=("dev", "release"), required=True)
    parser.add_argument("--context")
    parser.add_argument("--result", type=Path, help="write the rows' outcomes here as JSON after a clean run")
    args = parser.parse_args(argv)
    import preflight
    artifacts = json.loads((HERE / "artifacts.json").read_text())
    native = artifacts["native"]
    items = [{"name": "native", "volume": native["volume"], "manifest": native["manifest"],
              "sha256": native["sha256"], "sealed": True}, artifacts["stages"][args.profile]]

    def after_ready(engine):
        state = {}
        status, run = sentinel_run(lambda: live(engine, args, artifacts, state),
                                   lambda: state["run"].secrets if "run" in state else {}, sys.stdout)
        if status:
            return status
        print(f"sentinel: {len(run.secrets)} secret items, none visible in the held output (fd 1 and 2, children "
              "and failure text included)")
        ran = [row for row in ROWS if run.rows[row]]
        if args.result:
            args.result.write_text(json.dumps({"rows": row_results(ran), "residuals": list(engine.residuals)}))
        print(pass_line(args.profile, len(ran), engine.residuals))
        return 0
    return preflight.guarded(after_ready, context=args.context, image=artifacts["build_image"]["id"],
                             artifacts=items, root=ROOT)


if __name__ == "__main__":
    sys.exit(main())
