"""Run commands against an owned, disposable Unix-socket PostgreSQL cluster.

No ambient database URL is consumed. Test roles exist only in this cluster.
"""
import os
import pathlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import urllib.parse


def run_owned_tree(command, env, root, cancelled, timeout, grace):
    # The unreaped runner pins its group ID until the last group signal. Chrome
    # and the listeners inherit that group, and profiles live under this root.
    env["FRAMEWORK_TEST_TREE_ROOT"] = str(root)
    child = subprocess.Popen(command, env=env, start_new_session=True)

    def exited():
        return os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is not None

    deadline = time.monotonic() + timeout
    try:
        while not exited():
            if cancelled():
                raise SystemExit(128 + cancelled())
            if time.monotonic() >= deadline:
                print("Owned fixture child timed out", file=sys.stderr, flush=True)
                raise SystemExit(124)
            time.sleep(0.025)
    finally:
        if not exited():
            os.kill(child.pid, signal.SIGTERM)
            deadline = time.monotonic() + grace
            while not exited() and time.monotonic() < deadline:
                time.sleep(0.025)
        # Also owns surviving descendants if the runner exited unexpectedly.
        try:
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        except PermissionError:
            # Darwin can report EPERM when only the unreaped, exited leader
            # remains. Confirm the group disappears after reaping below.
            if not exited():
                raise
        code = child.wait(timeout=5)
        deadline = time.monotonic() + 5
        while True:
            try:
                os.killpg(child.pid, 0)
            except ProcessLookupError:
                break
            except PermissionError:
                # Exited group members awaiting their own reaper can produce
                # EPERM on Darwin. Only an absent group completes this check.
                pass
            if time.monotonic() >= deadline:
                raise RuntimeError("Owned fixture group survived cleanup")
            time.sleep(0.025)
    if cancelled():
        raise SystemExit(128 + cancelled())
    return code


def main(*, child_timeout=180, cleanup_grace=20):
    if len(sys.argv) < 2:
        raise SystemExit("Usage: with_postgres.py COMMAND [ARG ...]")
    command = sys.argv[1:]
    expected_server = None
    if command[:1] == ["--expect-server"]:
        if len(command) < 3 or not re.fullmatch(r"[1-9][0-9]?\.(?:0|[1-9][0-9]{0,2})", command[1]):
            raise SystemExit("--expect-server requires MAJOR.MINOR and a test command")
        major, minor = map(int, command[1].split("."))
        expected_server = str(major * 10000 + minor)
        command = command[2:]
    durable = command[:1] == ["--fsync"]
    if durable:
        command = command[1:]
        if not command:
            raise SystemExit("Benchmark fixture command required")
    if command[:1] == ["--suite-timeout"]:
        if len(command) < 3 or not re.fullmatch(r"[1-9][0-9]{0,2}", command[1]) or int(command[1]) > 600:
            raise SystemExit("--suite-timeout requires 1..600 seconds and a test command")
        child_timeout = int(command[1])
        command = command[2:]
    tree = command[:1] == ["--owned-tree"]
    if tree:
        command = command[1:]
        if not command:
            raise SystemExit("Owned fixture command required")
    framework_settings = {
        "FRAMEWORK_DATABASE_URL", "FRAMEWORK_MIGRATION_DATABASE_URL",
        "FRAMEWORK_FIXTURE_DATABASE_URL", "FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL",
        "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL", "FRAMEWORK_QUEUE_MAINTENANCE_DATABASE_URL", "FRAMEWORK_QUEUE_WORKER_DATABASE_URL",
        "FRAMEWORK_ACCOUNTS_DATABASE_URL", "FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL", "FRAMEWORK_NOTICE_DATABASE_URL", "FRAMEWORK_ENV",
        "FRAMEWORK_AUDIT_WRITER_DATABASE_URL", "FRAMEWORK_AUDIT_READER_DATABASE_URL", "FRAMEWORK_AUDIT_KEY_FILE",
        "FRAMEWORK_AUDIT_PUBLIC_KEY_FILE",
    }
    env = {key: value for key, value in os.environ.items()
           if not key.startswith(("PG", "FRAMEWORK_TEST_")) and key not in framework_settings}
    env["LC_ALL"] = "C"
    env["FRAMEWORK_ENV"] = "test"
    bindir = os.environ.get("PG_BINDIR")
    if not bindir:
        for parent in pathlib.Path(__file__).resolve().parents:
            local = parent / ".postgres/install/bin"
            if (local / "initdb").is_file():
                bindir = str(local)
                break
    if not bindir:
        pg_config = shutil.which("pg_config")
        if pg_config:
            bindir = subprocess.check_output([pg_config, "--bindir"], env=env, text=True).strip()
    if not bindir or not (pathlib.Path(bindir) / "initdb").is_file():
        raise SystemExit("PostgreSQL server binaries required: install PostgreSQL 15+ and set PG_BINDIR; integration tests are not skipped.")
    tools = {name: str(pathlib.Path(bindir) / name) for name in ["initdb", "pg_ctl", "psql", "createdb", "postgres"]}
    def run(args, **kwargs):
        result = subprocess.run(args, env=env, capture_output=True, text=True, timeout=30, **kwargs)
        if result.returncode:
            raise RuntimeError(f"PostgreSQL test setup failed: {pathlib.Path(args[0]).name}\n{result.stderr}")
        return result

    def interrupted(signum, _frame):
        nonlocal cancelled
        if tree:
            cancelled = signum
        else:
            raise KeyboardInterrupt(f"signal {signum}")

    cancelled = 0
    if tree:
        signal.signal(signal.SIGINT, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    with tempfile.TemporaryDirectory(prefix="fwpg-", dir="/tmp") as directory:
        root = pathlib.Path(directory)
        socket_dir = root / "socket"
        socket_dir.mkdir(mode=0o700)
        for name, role in [
            ("APP", "framework_app"), ("MIGRATION", "framework_migrator"), ("ADMIN", "framework_admin"),
            ("ACCOUNT", "framework_account"), ("SETUP", "framework_account_setup"),
        ]:
            env[f"FRAMEWORK_TEST_{name}_URI"] = "postgresql:///?" + urllib.parse.urlencode(
                {"host": str(socket_dir), "dbname": "framework_test", "user": role})
        env["FRAMEWORK_DATABASE_URL"] = env["FRAMEWORK_TEST_APP_URI"]
        env["FRAMEWORK_MIGRATION_DATABASE_URL"] = env["FRAMEWORK_TEST_MIGRATION_URI"]
        env["FRAMEWORK_TEST_PSQL"] = tools["psql"]
        env["FRAMEWORK_TEST_SOCKET"] = str(socket_dir)
        data = root / "data"
        started = False
        child = None
        try:
            # Short-lived clusters already run with fsync off. Avoid flushing a
            # fresh copy of every catalog file unless durability was requested.
            sync_options = [] if durable else ["--no-sync"]
            run([tools["initdb"], *sync_options, "-D", str(data), "--username=framework_admin", "--auth-local=trust",
                 "--auth-host=reject", "--no-locale", "--encoding=UTF8"])
            run([tools["pg_ctl"], "-D", str(data), "-l", str(root / "server.log"), "-w", "start", "-o",
                 f"-c fsync={'on' if durable else 'off'} -k {socket_dir} -h '' -p 5432 -c unix_socket_permissions=0700"])
            started = True
            base = ["-h", str(socket_dir), "-U", "framework_admin", "-p", "5432"]
            if expected_server is not None:
                actual = run([tools["psql"], *base, "-XAtw", "-d", "postgres", "-c",
                              "SHOW server_version_num"]).stdout.strip()
                if actual != expected_server:
                    raise RuntimeError(f"Expected server_version_num {expected_server}, received {actual}")
            run([tools["psql"], *base, "-X", "-v", "ON_ERROR_STOP=1", "-d", "postgres", "-c",
                 "CREATE ROLE framework_migrator LOGIN; CREATE ROLE framework_app LOGIN; "
                 "CREATE ROLE framework_account LOGIN; CREATE ROLE framework_account_setup LOGIN;"])
            run([tools["createdb"], *base, "--owner=framework_migrator", "framework_test"])
            run([tools["psql"], *base, "-X", "-v", "ON_ERROR_STOP=1", "-d", "framework_test", "-c", """
                REVOKE ALL ON DATABASE framework_test FROM PUBLIC;
                GRANT CONNECT ON DATABASE framework_test
                  TO framework_app, framework_account, framework_account_setup;
                REVOKE ALL ON SCHEMA public FROM PUBLIC;
                ALTER SCHEMA public OWNER TO framework_migrator;
                GRANT USAGE ON SCHEMA public TO framework_app, framework_account, framework_account_setup;
            """])
            print(run([tools["postgres"], "--version"]).stdout.strip() + " — isolated test cluster", flush=True)
            if tree:
                if cancelled:
                    raise SystemExit(128 + cancelled)
                code = run_owned_tree(command, env, root, lambda: cancelled, child_timeout, cleanup_grace)
            else:
                child = subprocess.Popen(command, env=env)
                code = child.wait(timeout=child_timeout)
            if code:
                raise SystemExit(code)
        finally:
            if child is not None and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=5)
            # pg_ctl may time out after starting the postmaster. Only this
            # harness's private data directory is ever eligible for cleanup.
            if started or (data / "postmaster.pid").exists():
                subprocess.run([tools["pg_ctl"], "-D", str(data), "-m", "immediate", "-w", "stop"],
                               env=env, capture_output=True, timeout=30)


if __name__ == "__main__":
    main()
