"""Count runtime-role statements in the owned cluster's server log between markers.

Only the runtime role has log_statement = 'all', so every `statement:` or
`execute ...:` line in a window belongs to it. The administrator's RAISE LOG
lines are the window markers and are not themselves statements (their DO
blocks are echoed on STATEMENT: lines, which the pattern does not match).

With [diagnostics], the runtime role also logs every statement's duration and
the disposable cluster logs connections and disconnections. Those lines start `LOG:  duration:`,
`LOG:  connection ...` or `LOG:  disconnection:` and never match the pattern,
so statement counts stay exact.
"""
import os
import re
import uuid
from pathlib import Path

import test_account_catalog as catalog

LOG = Path(os.environ["FRAMEWORK_TEST_SOCKET"]).parent / "server.log"
STATEMENT_TEXT = re.compile(r"LOG:  (statement|execute [^:]*): (.*)")


def enable(role, diagnostics=False):
    settings = ["log_statement = 'all'"]
    if diagnostics:
        settings.append("log_min_duration_statement = 0")
    catalog.psql("ADMIN", "; ".join(f"ALTER ROLE {role} SET {setting}" for setting in settings))
    if diagnostics:
        # Connection logging cannot be set per role; enable it for the whole
        # disposable cluster. New backends pick it up after the reload.
        for setting in ("log_connections", "log_disconnections"):
            catalog.psql("ADMIN", f"ALTER SYSTEM SET {setting} = on")
        catalog.psql("ADMIN", "SELECT pg_reload_conf()")


def mark(text):
    catalog.psql("ADMIN", f"DO $$BEGIN RAISE LOG '{text}'; END$$")


def count(action):
    result, window = texts(action)
    return result, len(window)


def attempts(texts):
    """Consumption INSERT, COMMIT and ROLLBACK statements the runtime role sent in a window."""
    inserts = sum(1 for t in texts if t.startswith("INSERT INTO") and "fw_signed_url_consumed" in t)
    commits = sum(1 for t in texts if t.upper() == "COMMIT")
    rollbacks = sum(1 for t in texts if t.upper() == "ROLLBACK")
    return inserts, commits, rollbacks


def capture(action):
    """Run [action] between markers. Returns its result or the exception it raised,
    the runtime role's logged statement texts, and the raw server-log window."""
    marker = uuid.uuid4().hex
    mark(f"fwmark-begin-{marker}")
    try:
        result, error = action(), None
    except Exception as exc:  # reported by the caller with the window
        result, error = None, exc
    mark(f"fwmark-end-{marker}")
    text = LOG.read_text(errors="replace")
    # PostgreSQL echoes the marker's DO block on a STATEMENT: line too; anchor on the LOG: line.
    begin, end = f"LOG:  fwmark-begin-{marker}\n", f"LOG:  fwmark-end-{marker}\n"
    counts = text.count(begin), text.count(end)
    assert counts == (1, 1), f"log markers {counts}"
    window = text.split(begin, 1)[1].split(end, 1)[0]
    return result, error, [m.group(2).strip() for m in STATEMENT_TEXT.finditer(window)], window


BACKEND = re.compile(r"\[(\d+)\] LOG:  (connection|disconnection)")


def without_earlier_sessions(window):
    """The window's lines without the disconnection of a session that was opened
    before it. A client such as psql has exited before its backend logs the
    disconnection, so that line can fall after the begin marker. A session opened
    inside the window always has a connection line there, and keeps both lines."""
    lines = window.splitlines()
    found = [BACKEND.search(line) for line in lines]
    opened = {match[1] for match in found if match and match[2] == "connection"}
    return [line for line, match in zip(lines, found)
            if not (match and match[2] == "disconnection" and match[1] not in opened)]


# Control: only the disconnection without its own connection is dropped.
_SAMPLE = [f"2026-01-01 00:00:00.000 UTC [{pid}] LOG:  {text} user=a database=b" for pid, text in (
    (1, "disconnection: session time: 0:00:00.002"), (2, "connection authorized:"),
    (2, "disconnection: session time: 0:00:00.002"), (3, "connection authorized:"))]
assert without_earlier_sessions("\n".join(_SAMPLE)) == _SAMPLE[1:]


def texts(action):
    """Run [action] and return its result with the runtime role's logged statement texts."""
    result, error, statements, _ = capture(action)
    if error is not None:
        raise error
    return result, statements
