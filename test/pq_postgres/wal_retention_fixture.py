"""Slotless retention failure on an owned disconnected primary/standby pair."""
import re


def check_retention_gap(work, primary_sql, standby_sql, committed, relay, timeline, replication_empty, until):
    until(replication_empty, "Replacement sender remained connected")
    receive = standby_sql("SELECT pg_last_wal_receive_lsn()")
    if not receive or not re.fullmatch(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}", receive):
        raise RuntimeError("Standby has no verified receive position")
    # pg_walfile_name reports the preceding file at an exact boundary.
    # The receiver needs the segment containing the next byte at receive.
    segment = primary_sql(f"SELECT pg_walfile_name('{receive}'::pg_lsn + 1)")
    if not re.fullmatch(r"[0-9A-F]{24}", segment):
        raise RuntimeError("Primary returned an invalid WAL filename")
    retained = f"SELECT EXISTS (SELECT FROM pg_ls_waldir() WHERE name='{segment}')"
    if primary_sql(retained) != "t":
        raise RuntimeError("Required WAL was already absent before the retention test")

    # Advance only through PostgreSQL's ordinary checkpoint/recycling path.
    # No slot, archive or alternate upstream exists on this disposable pair.
    fence = committed(4, "beyond retention")
    for _ in range(4):
        primary_sql("SELECT pg_switch_wal()")
        primary_sql("CHECKPOINT")
        if primary_sql(retained) == "f":
            break
    else:
        raise RuntimeError("Owned primary retained the disconnected receiver's WAL segment")

    log = work / "server.log"
    offset = log.stat().st_size
    with relay("retention-gap", timeline) as child:
        if child.wait(timeout=12) != 4:
            raise RuntimeError("Missing WAL did not terminate the relay")
    events = (work / "retention-gap.events").read_text().splitlines()
    if events != ["stream_started", "stream_wal_file_unavailable"]:
        raise RuntimeError(f"Missing bounded WAL file diagnostic: {events}")
    with log.open("rb") as stream:
        stream.seek(offset)
        expected = f"requested WAL segment {segment} has already been removed".encode("ascii")
        tail = stream.read(256 * 1024 + 1)
        if len(tail) > 256 * 1024 or expected not in tail:
            raise RuntimeError("Primary did not confirm loss of the requested WAL segment")
    until(replication_empty, "Retention failure left a WAL sender connected")
    if standby_sql(f"""SELECT pg_is_in_recovery() AND pg_last_wal_replay_lsn() < '{fence}'::pg_lsn
        AND NOT EXISTS (SELECT FROM public.fw_wal_marker WHERE id=4)""") != "t":
        raise RuntimeError("Standby advanced past the missing WAL or left recovery")
    print("PostgreSQL recycled the required WAL segment. The relay closed and the standby stayed "
          "in recovery behind the committed marker.", flush=True)
