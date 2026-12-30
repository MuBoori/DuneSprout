"""Run matched installed HTTP modes against one owned PostgreSQL fixture."""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
import hashlib
from http.client import HTTPConnection
import json
import os
from pathlib import Path
import platform
import re
import select
from statistics import median
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlencode

from check_installed import fixture, root, stage_consumer
from test_account_catalog import require_owned_environment

MODELS = ("single", "dual")
WAITING = (16, 0)
CLIENT_DOMAINS = 2
OVERLOAD = b"Busy"
URL_PATH = "/notes/17"


def row_body(row):
    return f"{row:02d}".encode("ascii") + b"n" * 126


BODY = row_body(17)


def psql_command(socket_dir):
    return [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1",
            "-h", socket_dir, "-p", "5432", "-U", "framework_admin", "-d", "framework_test"]


def read_line(process):
    if not select.select([process.stdout], [], [], 10)[0]:
        raise RuntimeError("listener protocol timed out")
    return process.stdout.readline()


def command(process, value):
    process.stdin.write(value + b"\n")
    process.stdin.flush()


def listener_usage(process, clean):
    try:
        if clean:
            command(process, b"stop")
        else:
            process.terminate()
    except (BrokenPipeError, ProcessLookupError):
        pass
    end = time.monotonic() + 8
    while (observed := os.wait4(process.pid, os.WNOHANG))[0] == 0:
        if time.monotonic() > end:
            process.kill()
            _, status, _ = os.wait4(process.pid, 0)
            process.returncode = os.waitstatus_to_exitcode(status)
            raise RuntimeError("listener shutdown timed out")
        time.sleep(0.01)
    _, status, use = observed
    process.returncode = os.waitstatus_to_exitcode(status)
    if clean and (process.returncode != 0 or process.stderr.read(1)):
        raise RuntimeError("listener failed to drain cleanly")
    rss_scale = 1 if platform.system() == "Darwin" else 1024
    return dict(lifetime_user_cpu_s=use.ru_utime, lifetime_system_cpu_s=use.ru_stime,
                lifetime_peak_rss_bytes=use.ru_maxrss * rss_scale)


@contextmanager
def server(exe, env, mode, waiting):
    with subprocess.Popen([exe, "bench-" + mode, str(waiting)], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as process:
        clean = False
        try:
            match = re.fullmatch(rb"READY ([0-9]{1,5})\n", read_line(process))
            if not match or not 1 <= int(match[1]) <= 65535:
                raise RuntimeError("invalid listener readiness")
            usage = {}
            yield process, int(match[1]), usage
            clean = True
        finally:
            observed = listener_usage(process, clean)
            if clean:
                usage.update(observed)


def cpu(process):
    command(process, b"cpu")
    result = re.fullmatch(rb"CPU ([0-9]+\.[0-9]+) ([0-9]+\.[0-9]+)\n", read_line(process))
    if not result:
        raise RuntimeError("invalid listener CPU sample")
    return tuple(map(float, result.groups()))


def request(port, path=URL_PATH):
    client = HTTPConnection("127.0.0.1", port, timeout=5)
    try:
        client.request("GET", path, headers={"Connection": "close"})
        response = client.getresponse()
        return response.status, response.read(257)
    finally:
        client.close()


def until(probe, expected):
    end = time.monotonic() + 6
    while probe() != expected:
        if time.monotonic() >= end:
            raise RuntimeError("PostgreSQL witness did not reach expected state")
        time.sleep(0.025)


def load(loadgen, port, files, count, clients):
    result = subprocess.run(
        [loadgen, "-url", f"http://127.0.0.1:{port}{URL_PATH}", "-expected", str(files[0]),
         "-expected-overload", str(files[1]), "-content-type", "text/plain; charset=utf-8",
         "-keep-alive", "-requests", str(count), "-clients", str(clients)],
        capture_output=True, text=True, timeout=70,
        env=dict(os.environ, GOMAXPROCS=str(CLIENT_DOMAINS)))
    if result.returncode not in (0, 2) or result.stderr:
        raise RuntimeError("load generator failed")
    data = json.loads(result.stdout)
    del data["first_error"]
    assert data["client_gomaxprocs"] == CLIENT_DOMAINS
    assert data["submitted"] == count == data["requests"] + data["overloaded"] + data["errors"]
    assert data["requests"] + data["overloaded"] <= data["completed_http"] <= count
    assert result.returncode == (2 if data["errors"] else 0)
    return data


def force_overload(sql, psql, env, loadgen, port, files):
    with subprocess.Popen(psql, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0) as holder:
        try:
            command(holder, b"BEGIN; LOCK public.public_notes IN ACCESS EXCLUSIVE MODE; SELECT 'locked';")
            assert read_line(holder) == b"locked\n"

            def held_read():
                for _ in range(32):
                    value = request(port)
                    if value != (503, OVERLOAD):
                        return value
                raise RuntimeError("overload smoke did not admit its held reader")

            with ThreadPoolExecutor(max_workers=2) as clients:
                active = [clients.submit(held_read) for _ in range(2)]
                try:
                    until(lambda: sql("""SELECT count(DISTINCT pid) FROM pg_locks
                        JOIN pg_stat_activity USING (pid) WHERE usename='framework_app'
                        AND mode='AccessShareLock' AND NOT granted
                        AND relation='public.public_notes'::regclass"""), "2")
                    data = load(loadgen, port, files, 4, 1)
                    assert data["overloaded"] == data["completed_http"] == 4
                finally:
                    command(holder, b"ROLLBACK;")
                    holder.stdin.close()
                assert all(result.result(timeout=6) == (200, BODY) for result in active)
            assert holder.wait(timeout=5) == 0
        finally:
            if holder.poll() is None:
                holder.kill()
                holder.wait(timeout=5)


def owned_run(args, exe):
    require_owned_environment()
    direct = args.owned_direct_executable
    variants = {"direct": (direct, "single"), "static": (exe, "single")} if direct else {
        mode: (exe, mode) for mode in MODELS}
    budgets = (16,) if direct else WAITING
    env = {key: value for key, value in os.environ.items() if not key.startswith(("PG", "FRAMEWORK_"))}
    env.update(FRAMEWORK_ENV="test", EIO_BACKEND="posix")
    socket_dir = os.environ["FRAMEWORK_TEST_SOCKET"]
    app_uri = "postgresql:///?" + urlencode(dict(host=socket_dir, dbname="framework_test", user="framework_app"))
    app_env = dict(env, FRAMEWORK_TEST_APP_URI=app_uri)
    psql = psql_command(socket_dir)

    def sql(statement):
        return subprocess.check_output([*psql, "-c", statement], text=True, env=env, timeout=6).strip()

    readers = "SELECT count(*) FROM pg_stat_activity WHERE usename='framework_app'"
    sql("""CREATE TABLE public.public_notes (id bigint PRIMARY KEY, body text NOT NULL);
        INSERT INTO public.public_notes
          SELECT n, lpad(n::text, 2, '0') || repeat('n',126) FROM generate_series(1,64) AS n;
        GRANT SELECT(id,body) ON public.public_notes TO framework_app;""")
    assert sql("SHOW fsync") == "on"
    assert sql("SELECT has_column_privilege('framework_app','public.public_notes','body','UPDATE')") == "f"
    if args.measure:
        postgres_binary = Path(os.environ["FRAMEWORK_TEST_PSQL"]).with_name("postgres")
        digests = {}
        binaries = {"consumer_sha256": exe, "loadgen_sha256": args.loadgen,
                    "postgres_sha256": postgres_binary}
        if direct:
            binaries["direct_consumer_sha256"] = direct
        for name, path in binaries.items():
            with path.open("rb") as binary:
                digests[name] = hashlib.file_digest(binary, "sha256").hexdigest()
        if platform.system() == "Darwin":
            processor = subprocess.check_output(["sysctl", "-n", "machdep.cpu.brand_string"],
                                                text=True, timeout=5).strip()
        else:
            processor = platform.machine()
        source_revision = subprocess.check_output(
            ["git", "-C", root, "rev-parse", "HEAD"], text=True, timeout=5).strip()
        db_settings = {setting: sql(f"SHOW {setting}") for setting in (
            "synchronous_commit", "shared_buffers", "max_connections", "work_mem",
            "wal_level", "unix_socket_permissions")}
        print(json.dumps(dict(type="metadata", profile="release", host=platform.platform(),
            cpus=os.cpu_count(), processor=processor, source_revision=source_revision,
            direct_revision=args.direct_revision, comparison="role-plan" if direct else "listener-domains",
            postgres=sql("SHOW server_version"), fsync=True, postgres_settings=db_settings,
            ocaml=subprocess.check_output(["ocamlc", "-version"], text=True, env=env, timeout=5).strip(),
            dune=subprocess.check_output(["dune", "--version"], text=True, env=env, timeout=5).strip(),
            **digests,
            warming_requests=args.warmup, requests=args.requests, rounds=args.rounds, clients=8,
            client_gomaxprocs=CLIENT_DOMAINS,
            http_connections=8, db_connections=2, db_waiting=list(budgets), keep_alive=True,
            http_deadline_s=25, db_checkout_deadline_s=2, db_statement_deadline_s=20,
            db_lock_deadline_s=15, uri=URL_PATH, response_bytes=len(BODY),
            table_rows=64, allocations=None, listener_peak_rss_scope="process lifetime",
            listener_measured_cpu_scope="all listener threads after warmup; PostgreSQL excluded")), flush=True)

    bad = False
    samples = {(waiting, variant): [] for waiting in budgets for variant in variants}
    with tempfile.TemporaryDirectory(prefix="fw-notes-bench-bodies-") as scratch:
        files = (Path(scratch) / "success", Path(scratch) / "overload")
        for file, content in zip(files, (BODY, OVERLOAD), strict=True):
            file.write_bytes(content)
        for round_number in range(args.rounds):
            for waiting in budgets:
                order = tuple(variants) if round_number % 2 == 0 else tuple(reversed(variants))
                for variant in order:
                    executable, mode = variants[variant]
                    with server(executable, app_env, mode, waiting) as (process, port, usage):
                        until(lambda: sql(readers), "2")
                        assert request(port) == (200, BODY)
                        assert request(port, "/notes/18") == (200, row_body(18))
                        assert request(port, "/notes/65") == (404, b"Missing")
                        if not args.measure and waiting == 0:
                            force_overload(sql, psql, env, args.loadgen, port, files)
                        warm = load(args.loadgen, port, files, args.warmup, 8)
                        before = cpu(process)
                        sample = load(args.loadgen, port, files, args.requests, 8)
                        after = cpu(process)
                        assert all(end >= start for start, end in zip(before, after, strict=True))
                        assert sql(readers) == "2"
                    until(lambda: sql(readers), "0")
                    bad |= bool(warm["errors"] or sample["errors"])
                    if args.measure:
                        record = dict(type="sample", round=round_number + 1, mode=variant,
                            max_waiting=waiting, warmup=warm, load=sample, listener=usage,
                            listener_measured_user_cpu_s=round(after[0] - before[0], 6),
                            listener_measured_system_cpu_s=round(after[1] - before[1], 6),
                            overload_fraction=sample["overloaded"] / sample["submitted"])
                        samples[waiting, variant].append(record)
                        print(json.dumps(record), flush=True)
                    else:
                        assert sample["requests"] > 0 and (waiting == 0 or sample["overloaded"] == 0)
                        print(f"Correctness smoke passed for {variant} with {waiting} total waiters.", flush=True)
    if args.measure:
        for (waiting, mode), records in samples.items():
            keys = ("attempted_per_second", "completed_per_second", "requests_per_second",
                    "overloaded_per_second", "p50_ms", "p95_ms", "p99_ms")
            values = {key: median(report["load"][key] for report in records) for key in keys}
            values["overload_fraction"] = median(report["overload_fraction"] for report in records)
            print(json.dumps(dict(type="median", mode=mode, max_waiting=waiting,
                                  samples=len(records), **values)), flush=True)
    if bad:
        raise RuntimeError("one or more workloads had unexpected results")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--loadgen", required=True, type=Path)
    parser.add_argument("--measure", action="store_true")
    parser.add_argument("--wait-for-start", action="store_true", help="wait for 'measure' on stdin after staging")
    parser.add_argument("--rounds", type=int)
    parser.add_argument("--warmup", type=int)
    parser.add_argument("--requests", type=int)
    parser.add_argument("--direct-source", type=Path, help="compare a local Direct checkout and this checkout on one HTTP domain")
    parser.add_argument("--owned-executable", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--owned-direct-executable", type=Path, help=argparse.SUPPRESS)
    parser.add_argument("--direct-revision", help=argparse.SUPPRESS)
    args = parser.parse_args()
    args.loadgen = args.loadgen.resolve(strict=True)
    args.rounds = args.rounds if args.rounds is not None else 3 if args.measure else 1
    args.warmup = args.warmup if args.warmup is not None else 512 if args.measure else 32
    args.requests = args.requests if args.requests is not None else 4096 if args.measure else 96
    if not (1 <= args.rounds <= 8 and 8 <= args.warmup <= 4096 and 8 <= args.requests <= 32768):
        parser.error("request or round count outside fixture bounds")
    if platform.system() not in ("Darwin", "Linux"):
        parser.error("listener process accounting requires Darwin or Linux")
    if args.owned_executable:
        owned_run(args, args.owned_executable.resolve(strict=True))
    else:
        with ExitStack() as staging:
            app, env = staging.enter_context(stage_consumer("release", byte=False))
            direct_args = []
            if args.direct_source:
                source = args.direct_source.resolve(strict=True)
                direct, _ = staging.enter_context(stage_consumer("release", byte=False, source_root=source))
                revision = subprocess.check_output(["git", "-C", source, "rev-parse", "HEAD"],
                                                   text=True, timeout=5).strip()
                direct_args = ["--owned-direct-executable", direct / "_build/default/consumer.exe",
                               "--direct-revision", revision]
            if args.wait_for_start:
                print("Staged installed consumer ready. Waiting to measure.", file=sys.stderr, flush=True)
                if sys.stdin.readline() != "measure\n":
                    raise RuntimeError("measurement was not released")
            command_line = [sys.executable, "-B", root / "test/with_postgres.py", "--fsync",
                            "--suite-timeout", "540", "--owned-tree", sys.executable, "-B",
                            fixture / "benchmark.py", "--owned-executable", app / "_build/default/consumer.exe",
                            "--loadgen", args.loadgen, "--rounds", str(args.rounds),
                            "--warmup", str(args.warmup), "--requests", str(args.requests), *direct_args]
            if args.measure:
                command_line.append("--measure")
            subprocess.run(command_line, cwd=app, env=env, check=True, timeout=600)


if __name__ == "__main__":
    main()
