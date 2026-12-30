"""Timing for the owned, fresh-process producer benchmark on PostgreSQL."""
from datetime import datetime
from math import ceil
from pathlib import Path
import re
from statistics import median


# initdb's default log_line_prefix in the owned cluster. Read only completed
# executions; parse/bind messages can precede the actual row-lock wait.
DURATION = re.compile(
    r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+) \S+ \[(\d+)\] LOG:\s+"
    r"duration: ([\d.]+) ms\s+(?:statement|execute [^:]+):\s*(.*)$")
WAL = """SELECT to_jsonb(w)->>'wal_write', to_jsonb(w)->>'wal_sync',
    to_jsonb(w)->>'wal_write_time', to_jsonb(w)->>'wal_sync_time' FROM pg_catalog.pg_stat_wal w"""


def percentiles(values):
    return {"p50": round(median(values), 2),
            "p95": round(sorted(values)[ceil(.95 * len(values)) - 1], 2)}


class AdmissionProfile:
    def __init__(self, socket, sql):
        self.sql = sql
        self.log = Path(socket).parent / "server.log"
        self.offset = self.log.stat().st_size
        sql("ALTER ROLE framework_producer SET log_parameter_max_length TO 0; "
            "ALTER ROLE framework_producer SET log_parameter_max_length_on_error TO 0; "
            "ALTER ROLE framework_producer SET log_min_duration_statement TO 0; "
            "ALTER ROLE framework_producer SET track_wal_io_timing TO on")
        self.before = self.wal()

    def wal(self):
        # The shape of pg_stat_wal depends on the server major version.
        fields = self.sql(WAL).split("|")
        return [float(n) for n in fields] if len(fields) == 4 and all(fields) else None

    def group(self, successes):
        gates, measurements = {}, []
        with self.log.open("rb") as stream:
            stream.seek(self.offset)
            for line in stream:
                record = DURATION.match(line.decode("utf-8", errors="replace"))
                if record is None:
                    continue
                stamp, pid, duration, statement = record.groups()
                gate = ('FROM "public"."fw_job_gate"' in statement and "FOR UPDATE" in statement)
                if gate or (statement.strip() == "COMMIT" and pid in gates):
                    time = datetime.strptime(stamp, "%Y-%m-%d %H:%M:%S.%f")
                    if gate:
                        gates[pid] = time, float(duration)
                    else:
                        acquired, gate_ms = gates.pop(pid)
                        held_ms = (time - acquired).total_seconds() * 1000
                        measurements.append((gate_ms, held_ms, float(duration)))
            self.offset = stream.tell()
        if len(measurements) != successes:
            raise RuntimeError("Admission timing coverage differs from confirmed submissions")
        metrics = {}
        if measurements:
            gate, held, commit = zip(*measurements)
            metrics = {"gate_execute_ms": percentiles(gate), "gate_to_commit_end_ms": percentiles(held),
                       "commit_execute_ms": percentiles(commit)}
        after = self.wal()
        counters = None
        if after is not None and self.before is not None:
            names = ("writes", "syncs", "write_ms", "sync_ms")
            counters = {key: round(a - b, 2) for key, a, b in zip(names, after, self.before)}
        self.before = after
        return {"confirmed": successes, "timings": metrics, "cluster_wal": counters}
