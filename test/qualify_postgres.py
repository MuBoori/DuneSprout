"""Run the database compatibility gates against a selected PostgreSQL installation."""
import argparse
import os
from pathlib import Path
import subprocess
import sys

test = Path(__file__).resolve().parent
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--bindir", type=Path, required=True, help="directory containing the server binaries")
parser.add_argument("--version", required=True, help="exact server version, such as 16.16")
parser.add_argument("--build", type=Path, default=Path("_build/default"), help="built Dune context")
args = parser.parse_args()
build = args.build.resolve()
env = dict(os.environ, PG_BINDIR=str(args.bindir.resolve()))
harness = [sys.executable, "-B", test / "with_postgres.py", "--expect-server", args.version]
python = [sys.executable, "-B"]

def run(*command):
    subprocess.run(harness + list(command), check=True, env=env)

for name in ("test_native_endpoint", "test_legacy_scalars", "test_postgres", "test_migrations", "test_repository"):
    run(build / "test" / (name + ".exe"))
run(*python, test / "test_database_cli.py", build / "examples/demo/main.exe")
run(*python, test / "pq_postgres/test_observer_identifier.py", test / "pq_postgres/wal_receiver_observer.sql")
run(*python, test / "transaction_retry/test_retry.py", build / "test/transaction_retry/retry_fixture.exe")
run("--fsync", "--owned-tree", *python, test / "flags/test_postgres.py",
    build / "test/flags/pg_fixture.exe", test.parent / "lib/flags/postgres/grants.sql")
run("--fsync", "--owned-tree", *python, test / "replica/test_routing.py", build / "test/replica/routing_fixture.exe",
    test.parent / "config/postgresql/read-fence-observer.sql", build / "test/replica/repository_fence_fixture.exe",
    "--tenant-fixture", build / "test/replica/tenant_fence_fixture.exe")
print(f"PostgreSQL {args.version} passed all database compatibility gates.", flush=True)
