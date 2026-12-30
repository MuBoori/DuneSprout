"""Time durable inserts through verified standby visibility on the private PG19 pair."""
import json
import re
from time import monotonic_ns, sleep


def measure(primary_sql, standby_sql, *, pace_seconds=0):
    rows_per_batch = 256
    if primary_sql("SELECT current_setting('fsync') = 'on' AND current_setting('synchronous_commit') = 'on'") != "t":
        raise RuntimeError("Benchmark requires durable local commits")
    primary_sql("CREATE TABLE public.fw_replay_bench(id integer PRIMARY KEY, payload varchar(512) NOT NULL)")
    samples = []
    for batch in range(8):
        first = batch * rows_per_batch + 1
        last = first + rows_per_batch - 1
        start = monotonic_ns()
        fence = primary_sql(f"""BEGIN;
            INSERT INTO public.fw_replay_bench
            SELECT id, repeat(lpad(to_hex(id), 8, '0'), 64) FROM generate_series({first},{last}) AS id;
            COMMIT;
            SELECT pg_current_wal_flush_lsn()""")
        committed = monotonic_ns()
        if not re.fullmatch(r"[0-9A-F]{1,8}/[0-9A-F]{1,8}", fence):
            raise RuntimeError("Benchmark received an invalid commit fence")
        query = f"""SELECT pg_is_in_recovery() AND pg_last_wal_receive_lsn() >= '{fence}'::pg_lsn
            AND pg_last_wal_replay_lsn() >= '{fence}'::pg_lsn AND count(*) = {rows_per_batch}
            AND bool_and(payload = repeat(lpad(to_hex(id), 8, '0'), 64))
            FROM public.fw_replay_bench WHERE id BETWEEN {first} AND {last}"""
        while standby_sql(query) != "t":
            if monotonic_ns() - committed >= 5_000_000_000:
                raise RuntimeError("Benchmark standby failed the commit fence or row-content check")
            sleep(0.01)
        end = monotonic_ns()
        if batch:
            samples.append({"commit_us": (committed-start)//1000, "visible_us": (end-start)//1000})
        if pace_seconds and batch < 7:
            sleep(pace_seconds)
    return {"schema_version": 1, "rows_per_batch": rows_per_batch, "payload_bytes_per_row": 512,
            "warmup_batches": 1, "samples": samples}


def report(samples):
    print("WAL replay benchmark " + json.dumps(samples, separators=(",", ":")), flush=True)
