"""Run only under with_postgres.py against its disposable private cluster."""
from concurrent.futures import ThreadPoolExecutor
from http.client import HTTPConnection
import os
from pathlib import Path
import select
import subprocess
import sys
import time
from urllib.parse import urlencode

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from test_account_catalog import require_owned_environment

require_owned_environment()
exe = str(Path(sys.argv[1]).resolve())
env = {key: value for key, value in os.environ.items() if not key.startswith(("PG", "FRAMEWORK_"))}
env.update(FRAMEWORK_ENV="test", EIO_BACKEND="posix")
socket_dir = os.environ["FRAMEWORK_TEST_SOCKET"]
reader_env = dict(env, FRAMEWORK_TEST_APP_URI=os.environ["FRAMEWORK_TEST_APP_URI"])
editor_uri = "postgresql:///?" + urlencode(
    {"host": socket_dir, "dbname": "framework_test", "user": "framework_note_editor"})
writer_env = dict(env, FRAMEWORK_TEST_EDITOR_URI=editor_uri)
psql = [os.environ["FRAMEWORK_TEST_PSQL"], "-XqAtw", "-v", "ON_ERROR_STOP=1", "-h", socket_dir,
        "-U", "framework_admin", "-d", "framework_test"]


def sql(query):
    return subprocess.check_output([*psql, "-c", query], env=env, text=True, timeout=5).strip()


def until(probe, expected, seconds=8):
    deadline = time.monotonic() + seconds
    while (observed := probe()) != expected:
        if time.monotonic() >= deadline:
            raise AssertionError((expected, observed))
        time.sleep(0.025)


def line(process):
    assert select.select([process.stdout], [], [], 12)[0], "child readiness timed out"
    return process.stdout.readline().strip()


def stop(process):
    if process.poll() is None:
        process.terminate()
        try:
            process.wait(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=3)


sql("""CREATE TABLE public.public_notes (id bigint PRIMARY KEY, body text NOT NULL);
INSERT INTO public.public_notes VALUES (1,'initial');
CREATE ROLE framework_note_editor LOGIN;
GRANT CONNECT ON DATABASE framework_test TO framework_note_editor;
GRANT USAGE ON SCHEMA public TO framework_note_editor;
GRANT SELECT (id, body) ON public.public_notes TO framework_app, framework_note_editor;
GRANT UPDATE (body) ON public.public_notes TO framework_note_editor""")
assert sql("SELECT has_column_privilege('framework_app','public.public_notes','body','UPDATE')") == "f"
readers = " FROM pg_stat_activity WHERE usename='framework_app'"
pending = """SELECT count(DISTINCT pid) FROM pg_stat_activity JOIN pg_locks USING (pid)
             WHERE relation='public.public_notes'::regclass AND NOT granted AND wait_event_type='Lock'"""
with subprocess.Popen([exe, "serve"], env=reader_env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, text=True) as server:
    try:
        ready = line(server)
        if not ready:
            stderr = server.communicate(timeout=2)[1]
            category = next((message for message in ("cannot load shared library", "unknown C primitive",
                "fixture setup failed", "unsupported", "not implemented", "not found") if message in stderr),
                "unexpected startup failure")
            raise AssertionError((server.returncode, category))
        prefix, port = ready.split()
        assert prefix == "READY"
        until(lambda: sql("SELECT count(*)" + readers), "2")

        def fetch(target="/notes/1"):
            conn = HTTPConnection("127.0.0.1", int(port), timeout=28)
            try:
                conn.request("GET", target)
                response = conn.getresponse()
                return response.status, response.read().decode("ascii")
            finally:
                conn.close()

        assert fetch("/notes/2") == (404, "Missing")
        assert fetch()[1].split()[1] == "initial"
        with subprocess.Popen(psql, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as locker:
            try:
                locker.stdin.write("BEGIN; LOCK public.public_notes IN ACCESS EXCLUSIVE MODE; SELECT 'locked';\n")
                locker.stdin.flush()
                assert line(locker) == "locked"
                with ThreadPoolExecutor(max_workers=8) as pool:
                    def request_until_admitted():
                        for _ in range(60):
                            result = fetch()
                            if result != (503, "Unavailable"):
                                return result
                            time.sleep(0.030)
                        return result
                    futures = [pool.submit(request_until_admitted) for _ in range(8)]
                    try:
                        until(lambda: sql(pending + " AND usename='framework_app' AND mode='AccessShareLock'"), "2")
                        writer = subprocess.Popen([exe, "publish"], env=writer_env, stdout=subprocess.PIPE, text=True)
                        try:
                            # All three pending locks must coexist in the same database snapshot.
                            until(lambda: sql("""SELECT count(DISTINCT pid) FILTER
                                (WHERE usename='framework_app' AND mode='AccessShareLock'),
                                count(DISTINCT pid) FILTER
                                (WHERE usename='framework_note_editor' AND mode='RowExclusiveLock')
                                FROM pg_stat_activity JOIN pg_locks USING (pid)
                                WHERE relation='public.public_notes'::regclass AND NOT granted"""), "2|1")
                            assert sql("SELECT count(*)" + readers) == "2"
                            locker.stdin.write("COMMIT;\n")
                            locker.stdin.flush()
                            assert writer.communicate(timeout=20)[0] == "published\n" and writer.returncode == 0
                        finally:
                            stop(writer)
                    finally:
                        stop(locker)
                    replies = [future.result() for future in futures]
                    admitted = [body.split() for status, body in replies if status == 200]
                    assert {worker for worker, _ in admitted} == {"first", "second"}, replies
                    assert all(body in ("initial", "published") for _, body in admitted)
                    assert all(status in (200, 503) for status, _ in replies)
            finally:
                stop(locker)
        assert fetch()[1].split()[1] == "published"
        server.stdin.write("stop\n")
        server.stdin.flush()
        assert server.wait(timeout=8) == 0 and not server.stderr.read()
        until(lambda: sql("SELECT count(*)" + readers), "0")
        assert sql("SELECT body FROM public.public_notes WHERE id=1") == "published"
    finally:
        stop(server)
print("Two local HTTP domains read from two PostgreSQL backends under contention with a separately authorized typed update; final value and pool drain verified.")
