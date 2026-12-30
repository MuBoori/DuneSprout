"""Qualify the shared admission coordinator with legacy fixture descriptors in with_postgres.py's private cluster."""
import os
from pathlib import Path
import select
import signal
import subprocess
import sys
import time
from contextlib import ExitStack, contextmanager

EXE = str(Path(sys.argv[1]).resolve())
SOCKET = Path(os.environ["FRAMEWORK_TEST_SOCKET"])
assert os.environ["FRAMEWORK_ENV"] == "test" and SOCKET.is_dir()
assert SOCKET.name == "socket" and SOCKET.parent.name.startswith("fwpg-")
PSQL = [os.environ["FRAMEWORK_TEST_PSQL"], "-X", "-qAt", "-v", "ON_ERROR_STOP=1",
        "-h", str(SOCKET), "-p", "5432", "-d", "framework_test"]
BASE_ENV = {k: v for k, v in os.environ.items()
            if not k.startswith(("PG", "FRAMEWORK_"))}
BASE_ENV.update(FRAMEWORK_ENV="test", FRAMEWORK_TEST_SOCKET=str(SOCKET))


def sql(statement):
    result = subprocess.run([*PSQL, "-U", "framework_admin", "-c", statement],
                            env=BASE_ENV, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            text=True, timeout=5)
    assert result.returncode == 0, "fixture administration failed"
    return result.stdout.strip()


@contextmanager
def child(args, env):
    process = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, env=env, bufsize=0)
    try:
        yield process
    finally:
        process.stdin.close()
        if process.poll() is None:
            process.terminate()
        try:
            process.wait(timeout=0.5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=1)
        process.stdout.close()


def send(process, line):
    process.stdin.write((line + "\n").encode("ascii"))


def receive(process, timeout=8):
    deadline = time.monotonic() + timeout
    buffer = bytearray()
    while len(buffer) < 100:
        ready, _, _ = select.select([process.stdout], [], [], max(0, deadline - time.monotonic()))
        assert ready, "fixture process timeout"
        value = os.read(process.stdout.fileno(), 1)
        assert value, "unexpected fixture process exit"
        if value == b"\n":
            return buffer.decode("ascii")
        buffer.extend(value)
    raise AssertionError("oversized fixture protocol line")


def prepare():
    env = dict(BASE_ENV, FRAMEWORK_TEST_MIGRATION_URI=os.environ["FRAMEWORK_TEST_MIGRATION_URI"])
    subprocess.run([EXE, "prepare"], env=env, check=True, timeout=10)


def baseline():
    # A read of the same one-slot model by separate transactions grants no ownership.
    with ExitStack() as stack:
        readers = [stack.enter_context(child([*PSQL, "-U", "framework_app"], BASE_ENV))
                   for _ in range(2)]
        for reader in readers:
            send(reader, "BEGIN READ ONLY; SELECT pg_backend_pid();")
        pids = [receive(r) for r in readers]
        assert all(pid.isdigit() for pid in pids) and len(set(pids)) == 2
        for reader in readers:
            send(reader, "SELECT (SELECT count(*) FROM quota_bucket) < 1;")
        assert [receive(r) for r in readers] == ["t", "t"]
        for reader in readers:
            send(reader, "COMMIT;")
            send(reader, "\\q")
            assert reader.wait(timeout=2) == 0
    assert sql("SELECT count(*) FROM quota_bucket") == "0"
    print("read-only baseline: two independent readers observed one free slot; zero rows", flush=True)


def privileges():
    assert sql("""SELECT NOT has_table_privilege('framework_app','quota_gate','INSERT')
        AND NOT has_table_privilege('framework_app','quota_gate','DELETE')
        AND NOT has_any_column_privilege('framework_app','quota_gate','INSERT')
        AND has_table_privilege('framework_app','quota_gate','SELECT')
        AND NOT has_any_column_privilege('framework_app','quota_gate','REFERENCES')
        AND NOT EXISTS (SELECT FROM pg_attribute WHERE attrelid='quota_gate'::regclass
           AND attnum>0 AND NOT attisdropped
           AND has_column_privilege('framework_app','quota_gate',attname,'UPDATE')
               IS DISTINCT FROM (attname IN ('physical','floor')))""") == "t", "runtime gate grants exceed contract"


POLICY = (1, 8, 2678400000, 12, 3, 2, 2)
# Numeric IDs are unique across commands, including operations on different workers.
request_id = 0


def start(stack, policy=POLICY, expect="READY"):
    env = dict(BASE_ENV, FRAMEWORK_TEST_APP_URI=os.environ["FRAMEWORK_TEST_APP_URI"])
    proc = stack.enter_context(child([EXE, "worker", *map(str, policy)], env))
    assert receive(proc) == expect, "worker policy startup"
    return proc


def issue(worker, command):
    global request_id
    request_id += 1
    send(worker, f"{request_id} {command}")
    return request_id


def finish(worker, token):
    frame = receive(worker).split(" ", 1)
    assert len(frame) == 2 and frame[0] == str(token), "worker response did not match request"
    return frame[1]


def call(worker, command):
    return finish(worker, issue(worker, command))


def totals(expected_count, expected_attempts):
    actual = sql("""SELECT physical,(SELECT count(*) FROM quota_bucket),
                  (SELECT coalesce(sum(attempts),0) FROM quota_bucket) FROM quota_gate WHERE id=1""")
    assert actual == f"{expected_count}|{expected_count}|{expected_attempts}", "quota cardinality or charge total"


CLOCK = "floor(extract(epoch FROM clock_timestamp())*1000)::bigint"


@contextmanager
def holding(statement):
    with child([*PSQL, "-U", "framework_admin"], BASE_ENV) as holder:
        send(holder, "BEGIN; " + statement + "; SELECT pg_backend_pid();")
        pid = receive(holder)
        assert pid.isdigit()
        yield int(pid)
        send(holder, "COMMIT;")
        send(holder, "\\q")
        assert holder.wait(timeout=2) == 0


def blocked(n, committing=False):
    phase = "upper(trim(query))='COMMIT'" if committing else """EXISTS (SELECT FROM pg_locks l
      WHERE l.pid=pg_stat_activity.pid AND l.relation='quota_gate'::regclass
      AND l.mode='RowShareLock' AND l.granted)"""
    deadline = time.monotonic() + 2.5
    while time.monotonic() < deadline:
        pids = sql(f"""SELECT pid FROM pg_stat_activity WHERE application_name='framework_runtime'
          AND datname=current_database() AND {phase} AND cardinality(pg_blocking_pids(pid))>0""").splitlines()
        if len(pids) == n and all(p.isdigit() for p in pids):
            return pids
        time.sleep(0.02)
    raise AssertionError("required lock wait was not observed")


def reset():
    sql("TRUNCATE quota_bucket; UPDATE quota_gate SET physical=0,floor=0")
    totals(0, 0)


def floor():
    return int(sql("SELECT floor FROM quota_gate WHERE id=1"))


def exact_cap(workers):
    responses = []
    width = POLICY[2]
    now = int(sql("SELECT " + CLOCK))
    if width - now % width < 15000:
        time.sleep((width - now % width) / 1000 + 0.02)
    before = int(sql("SELECT " + CLOCK)) // width
    with holding("UPDATE quota_gate SET floor=floor WHERE id=1"):
        pending = [(w, issue(w, "GO - -")) for w in workers]
        blocked(2)
    responses.extend(finish(w, token) for w, token in pending)
    for _ in range(9):
        pending = [(w, issue(w, "GO - -")) for w in workers]
        responses.extend(finish(w, token) for w, token in pending)
    allowed = responses.count("ADMIT")
    denied = sum(r.startswith("DENY ") and 1 <= int(r[5:]) <= 2678400 for r in responses)
    assert (allowed, denied) == (12, 8), f"expected 12 admissions and 8 denials, saw {allowed} and {denied}"
    assert int(sql("SELECT " + CLOCK)) // width == before, "test crossed window boundary"
    totals(1, 12)
    print("global contention: 12 admissions, 8 denials, 1 retained row, 12 attempts", flush=True)


def deny(response):
    assert response.startswith("DENY ") and 1 <= int(response[5:]) <= 2678400


def dimensions(workers):
    a, b = workers
    reset()
    for _ in range(2):
        assert call(a, "GO shared shared") == "ADMIT"
    old_floor = floor()
    time.sleep(0.003)
    deny(call(b, "GO other shared"))
    assert floor() > old_floor
    totals(3, 6)
    assert call(b, "GO shared other") == "ADMIT"
    deny(call(a, "GO shared fresh"))
    totals(4, 9)
    for token in ("a", "b", "c", "d"):
        assert call(a, "GO " + token + " -") == "ADMIT"
    totals(8, 17)
    for i in range(16):
        pending = [(w, issue(w, "GO id" + str(2*i+j) + " -")) for j, w in enumerate(workers)]
        for w, token in pending:
            deny(finish(w, token))
    totals(8, 17)
    # Existing keys can still be charged at physical capacity.
    assert call(b, "GO a -") == "ADMIT"
    totals(8, 19)
    print("mixed dimensions and 32 fresh-key requests: 8 retained rows, 19 attempts", flush=True)


def final_slot(workers):
    a, b = workers
    reset()
    for token in ("a", "b", "c", "d", "e", "f"):
        assert call(a, "GO " + token + " -") == "ADMIT"
    totals(7, 12)
    with holding("UPDATE quota_gate SET floor=floor"):
        requests = [(a, issue(a, "GO left -")), (b, issue(b, "GO right -"))]
        blocked(2)
    results = [finish(w, t) for w, t in requests]
    assert results.count("ADMIT") == 1
    deny(next(r for r in results if r != "ADMIT"))
    totals(8, 14)
    print("two last-slot waiters admitted one fresh key", flush=True)


def exhaust_across_window(stack):
    reset()
    width = 2000
    sql(f"UPDATE quota_gate SET width_ms={width},peer_limit=1")
    worker = start(stack, (*POLICY[:2], width, POLICY[3], 1, *POLICY[5:]))
    # Start in the first quarter so setup can finish before expiry while leaving
    # the entire held interval within the worker's three-second lock timeout.
    deadline = time.monotonic() + 3
    while int(sql("SELECT " + CLOCK)) % width >= width // 4:
        assert time.monotonic() < deadline, "no suitable database clock observation"
        time.sleep(0.02)
    assert call(worker, "GO a -") == "ADMIT"
    deny(call(worker, "GO a -"))
    totals(2, 2)
    ending = int(sql("SELECT expires FROM quota_bucket WHERE key='q1/p1:a' AND attempts=1"))
    with holding("UPDATE quota_bucket SET attempts=attempts WHERE key='q1/p1:a'") as holder:
        ticket = issue(worker, "GO a -")
        # Only the peer row (the final requested key) is held by this backend.
        deadline = time.monotonic() + 2.5
        while time.monotonic() < deadline:
            observed = sql(f"""SELECT {CLOCK} FROM pg_stat_activity
                WHERE datname=current_database() AND application_name='framework_runtime'
                AND wait_event_type='Lock' AND query LIKE '%quota_bucket%FOR UPDATE%'
                AND {holder}=ANY(pg_blocking_pids(pid))""")
            if observed:
                break
            time.sleep(0.02)
        else:
            raise AssertionError("final bucket lock wait missing")
        assert int(observed) < ending, "final lock wait began after expiry"
        reached = int(observed)
        while reached < ending:
            assert time.monotonic() < deadline, "window did not end during lock wait"
            time.sleep(0.02)
            reached = int(sql("SELECT " + CLOCK))
    result = finish(worker, ticket)
    stop(worker)
    assert result == "ADMIT", "exhausted peer did not reopen after final lock"
    assert reached <= floor() < ending + width
    assert sql(f"""SELECT count(*) FROM quota_bucket
        WHERE key IN ('q1/g0:', 'q1/p1:a') AND attempts=1 AND expires={ending + width}""") == "2"
    totals(2, 2)
    print(f"exhausted peer: last lock observed at {observed}, window end {ending}, "
          f"held through {reached}; ADMIT, both attempts reset to 1, new end {ending + width}, "
          "physical and actual rows both 2", flush=True)


def maintenance(a):
    # Six rows from a previous, epoch-aligned window. The global row sorts last by expiry.
    reset()
    for peer in ("a", "b", "c", "d", "e"):
        assert call(a, f"GO {peer} -") == "ADMIT"
    totals(6, 10)
    sql(f"""UPDATE quota_bucket SET expires=(({CLOCK})/{POLICY[2]}-1)*{POLICY[2]};
          UPDATE quota_bucket SET expires=expires+{POLICY[2]} WHERE key='q1/g0:'""")
    oldest = int(sql("SELECT min(expires) FROM quota_bucket"))
    assert call(a, f"DUE {oldest-1}") == "DUE 0"
    assert call(a, f"DUE {oldest}") == "DUE 2"
    assert call(a, "GO - -") == "ADMIT"
    totals(4, 4)  # two deleted, retained expired global reset in place
    assert call(a, "SWEEP") == "SWEPT 2"
    totals(2, 2)
    assert call(a, "SWEEP") == "SWEPT 1"
    totals(1, 1)
    prior = floor()
    time.sleep(0.003)
    assert call(a, "SWEEP") == "SWEPT 0" and floor() > prior
    totals(1, 1)
    print("bounded cleanup reconciled 6, 4, 2, 1, 1 physical rows", flush=True)


def controls(stack, a):
    reset()
    for index in range(6):
        changed = list(POLICY)
        changed[index] += 1 if index != 2 else -1
        start(stack, changed, "START_ERROR CONFIG")
    for index, bad in [(0, -1), (1, 0), (1, 4097), (2, 0), (2, 2678400001),
                       (3, 0), (4, 1000001), (5, 0), (6, 0), (6, 33)]:
        changed = list(POLICY)
        changed[index] = bad
        start(stack, changed, "START_ERROR CONFIG")
    sql("UPDATE quota_gate SET generation=2")
    assert call(a, "GO - -") == "ERROR CONFIG" and call(a, "SWEEP") == "ERROR CONFIG"
    sql("UPDATE quota_gate SET generation=1")
    for n in (-1, 9):
        sql(f"UPDATE quota_gate SET physical={n}")
        assert call(a, "SWEEP") == "ERROR DATA"
        start(stack, expect="START_ERROR DATA")
    sql("UPDATE quota_gate SET physical=0,floor=253402300799999")
    assert call(a, "GO - -") == "ERROR DATA"
    sql("UPDATE quota_gate SET floor=0,id=2")
    start(stack, expect="START_ERROR CONFIG")
    assert call(a, "GO - -") == "ERROR CONFIG" and call(a, "SWEEP") == "ERROR CONFIG"
    sql("UPDATE quota_gate SET id=1")
    # Malformed input must be rejected before attempting to lock the unavailable gate.
    with holding("UPDATE quota_gate SET floor=floor"):
        for bad in ("EMPTY", "LONG", "UPPER"):
            assert call(a, "GO " + bad + " -") == "ERROR DATA"
    totals(0, 0)
    assert floor() == 0
    sql("UPDATE quota_gate SET capacity=1")
    tiny = start(stack, (1, 1, *POLICY[2:]))
    assert call(tiny, "GO a b") == "DENY 1" and floor() > 0
    totals(0, 0)
    stop(tiny)
    sql("UPDATE quota_gate SET capacity=8")
    print("validated expected policy, gate invariants, input bounds and empty capacity hint", flush=True)


def faults(a):
    reset()
    with holding("UPDATE quota_gate SET floor=floor"):
        ticket = issue(a, "CANCELLABLE")
        blocked(1)
        send(a, "CANCEL")
        assert finish(a, ticket) == "CANCELLED"
    totals(0, 0)
    assert floor() == 0
    with holding("UPDATE quota_gate SET floor=floor"):
        ticket = issue(a, "GO - -")
        blocked(1)
        assert finish(a, ticket) == "ERROR TIMEOUT"
    totals(0, 0)
    assert floor() == 0
    assert call(a, "GO - -") == "ADMIT"
    totals(1, 1)
    sql("""SET ROLE framework_migrator; CREATE TABLE quota_business(value bigint NOT NULL);
        INSERT INTO quota_business VALUES(0); CREATE SEQUENCE quota_fault_seq;
        GRANT SELECT, UPDATE ON quota_business TO framework_app;
        GRANT USAGE ON SEQUENCE quota_fault_seq TO framework_app;
        CREATE FUNCTION quota_mid() RETURNS trigger LANGUAGE plpgsql AS $$
        BEGIN PERFORM nextval('public.quota_fault_seq');
          IF NEW.key LIKE 'q1/i%' THEN RAISE unique_violation; END IF; RETURN NEW; END $$;
        CREATE TRIGGER quota_mid BEFORE INSERT OR UPDATE ON quota_bucket
        FOR EACH ROW EXECUTE FUNCTION quota_mid()""")
    prior = floor()
    assert call(a, "GO a a") == "ERROR CONFLICT"
    assert floor() == prior and sql("SELECT last_value FROM quota_fault_seq") == "2"
    totals(1, 1)
    sql("DROP TRIGGER quota_mid ON quota_bucket")
    assert call(a, "GO a a") == "ADMIT" and call(a, "BUSINESS") == "ROLLED_BACK"
    assert sql("SELECT value FROM quota_business") == "0"
    totals(3, 4)
    # Deferred trigger reaches this separate locked witness only during the actual COMMIT.
    sql("""SET ROLE framework_migrator; ALTER SEQUENCE quota_fault_seq RESTART;
          CREATE FUNCTION quota_commit() RETURNS trigger LANGUAGE plpgsql AS $$
          BEGIN PERFORM nextval('public.quota_fault_seq'); PERFORM value FROM public.quota_business FOR UPDATE;
          RETURN NULL; END $$; CREATE CONSTRAINT TRIGGER quota_commit AFTER UPDATE ON quota_gate
          DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION quota_commit()""")
    prior = floor()
    with holding("UPDATE quota_business SET value=value"):
        ticket = issue(a, "GO - -")
        pid, = blocked(1, committing=True)
        assert sql(f"SELECT pg_terminate_backend({int(pid)})") == "t"
        assert finish(a, ticket) == "ERROR UNKNOWN"
    assert floor() == prior and sql("SELECT last_value FROM quota_fault_seq") == "1"
    totals(3, 4)
    sql("DROP TRIGGER quota_commit ON quota_gate")
    assert call(a, "GO - -") == "ADMIT"
    totals(3, 5)
    print("cancel, lock timeout, partial write, business rollback and COMMIT loss reconciled", flush=True)


def stored_faults(a):
    reset()
    assert call(a, "GO a -") == "ADMIT"
    prior = floor()
    sql("UPDATE quota_bucket SET attempts=0 WHERE key='q1/p1:a'")
    assert call(a, "GO a -") == "ERROR DATA" and floor() == prior
    totals(2, 1)
    sql("UPDATE quota_bucket SET attempts=4 WHERE key='q1/p1:a'")
    assert call(a, "GO a -") == "ERROR DATA"
    totals(2, 5)
    sql("UPDATE quota_bucket SET attempts=1,expires=expires+1 WHERE key='q1/p1:a'")
    assert call(a, "GO a -") == "ERROR DATA"
    totals(2, 2)
    sql(f"UPDATE quota_bucket SET expires=expires-1+{POLICY[2]} WHERE key='q1/p1:a'")
    assert call(a, "GO a -") == "ERROR DATA" and floor() == prior
    totals(2, 2)
    # Both selected rows are expired. Deleting the first is provisional: the malformed
    # second row must cause a complete rollback even though the budget is exhausted.
    sql(f"UPDATE quota_bucket SET expires={POLICY[2]}; UPDATE quota_bucket SET attempts=4 WHERE key='q1/p1:a'")
    assert call(a, "SWEEP") == "ERROR DATA" and floor() == prior
    totals(2, 5)
    sql("UPDATE quota_bucket SET attempts=1; UPDATE quota_bucket SET key='bad-key' WHERE key='q1/g0:'")
    assert call(a, "SWEEP") == "ERROR DATA" and floor() == prior
    totals(2, 2)
    reset()
    assert call(a, "GO - -") == "ADMIT"
    prior = floor()
    # PostgreSQL BEFORE row triggers can deliberately suppress an otherwise exact write.
    sql("""SET ROLE framework_migrator; CREATE FUNCTION quota_skip() RETURNS trigger
           LANGUAGE plpgsql AS $$ BEGIN RETURN NULL; END $$""")
    for operation, table, command in [
        ("INSERT", "quota_bucket", "GO a -"), ("UPDATE", "quota_bucket", "GO - -"),
        ("UPDATE", "quota_gate", "GO a -"), ("DELETE", "quota_bucket", "SWEEP")]:
        if operation == "DELETE":
            sql(f"UPDATE quota_bucket SET expires={POLICY[2]}")
        sql(f"CREATE TRIGGER quota_skip BEFORE {operation} ON {table} FOR EACH ROW EXECUTE FUNCTION quota_skip()")
        assert call(a, command) == "ERROR DATA" and floor() == prior
        totals(1, 1)
        sql(f"DROP TRIGGER quota_skip ON {table}")
    assert call(a, "SWEEP") == "SWEPT 1"
    totals(0, 0)
    # Inject a targeted conflict *after* the requested keys were locked and planned.
    assert call(a, "GO - -") == "ADMIT"
    prior = floor()
    sql("""SET ROLE framework_migrator; CREATE FUNCTION quota_conflict() RETURNS trigger
          LANGUAGE plpgsql AS $$ BEGIN INSERT INTO public.quota_bucket(key,attempts,expires)
          VALUES('q1/p1:a',1,NEW.expires); RETURN NEW; END $$;
          CREATE TRIGGER quota_conflict AFTER UPDATE ON quota_bucket
          FOR EACH ROW EXECUTE FUNCTION quota_conflict()""")
    assert call(a, "GO a -") == "ERROR DATA" and floor() == prior
    totals(1, 1)
    sql("DROP TRIGGER quota_conflict ON quota_bucket")
    assert call(a, "GO a -") == "ADMIT"
    totals(2, 3)
    print("corrupt counts, keys, windows and unexpected affected rows rolled back", flush=True)


def retry_hints(stack, a):
    reset()
    longest = "x" * 248  # q1/p248: is 8 bytes.
    assert call(a, f"GO {longest} -") == "ADMIT"
    assert call(a, f"GO {longest}x -") == "ERROR DATA"
    assert sql("SELECT max(octet_length(key)) FROM quota_bucket") == "256"
    for name in ("a", "b", "c", "d", "e", "f"):
        assert call(a, f"GO {name} -") == "ADMIT"
    totals(8, 14)
    ending = int(sql("SELECT min(expires) FROM quota_bucket"))
    before = int(sql("SELECT " + CLOCK))
    response = call(a, "GO missing -")
    after = int(sql("SELECT " + CLOCK))
    deny(response)
    assert (ending-after+999)//1000 <= int(response[5:]) <= (ending-before+999)//1000
    # Local maintenance size can differ between workers without changing stored policy.
    single = start(stack, (*POLICY[:6], 1))
    sql(f"UPDATE quota_bucket SET expires=expires-{POLICY[2]} WHERE key LIKE 'q1/p%'")
    assert call(single, "GO fresh fresh") == "DENY 1"
    totals(7, 13)
    stop(single)
    print("verified 256-byte key, earliest-live retry and one-second backlog retry", flush=True)


def stop(worker):
    send(worker, "STOP")
    assert worker.wait(timeout=3) == 0


def main():
    prepare()
    sql("""SET ROLE framework_migrator;
        GRANT SELECT, UPDATE (physical,floor) ON quota_gate TO framework_app;
        GRANT SELECT, INSERT, UPDATE, DELETE ON quota_bucket TO framework_app""")
    privileges()
    assert sql("""SELECT inet_server_addr() IS NULL AND current_setting('listen_addresses')=''
                 AND EXISTS (SELECT FROM pg_catalog.pg_database WHERE datname=current_database()
                             AND datlocprovider='c' AND datcollate='C')
                 AND NOT has_schema_privilege('framework_app','framework_internal','USAGE')
                 AND NOT has_schema_privilege('framework_app','public','CREATE')
                 AND pg_get_userbyid(relowner)='framework_migrator'
                 FROM pg_class WHERE oid='quota_gate'::regclass""") == "t"
    assert sql("""SELECT pg_get_indexdef('quota_expiry_key'::regclass,1,true)='expires'
                  AND pg_get_indexdef('quota_expiry_key'::regclass,2,true)='key'""") == "t"
    baseline()
    totals(0, 0)
    with ExitStack() as stack:
        workers = [start(stack), start(stack)]
        assert floor() == 0
        exact_cap(workers)
        dimensions(workers)
        final_slot(workers)
        stop(workers[1])
        maintenance(workers[0])
        controls(stack, workers[0])
        faults(workers[0])
        stored_faults(workers[0])
        retry_hints(stack, workers[0])
        stop(workers[0])
        exhaust_across_window(stack)


if __name__ == "__main__":
    def interrupted(_signum, _frame):
        raise KeyboardInterrupt("coordinator terminated")
    signal.signal(signal.SIGTERM, interrupted)
    try:
        main()
    except Exception as error:
        # Tracebacks can include a SQL statement or a bound fixture value on the
        # failing source line. Report only the location and a fixed diagnostic.
        trace = error.__traceback__
        while trace.tb_next is not None:
            trace = trace.tb_next
        print(f"quota fixture failed in {trace.tb_frame.f_code.co_name} at line {trace.tb_lineno}",
              file=sys.stderr)
        raise SystemExit(1) from None
