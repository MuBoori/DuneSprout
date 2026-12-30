"""Provision a fixture-owned account, then exercise it only through the OCaml HTTP client."""
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import test_account_wire as wire


def run():
    cli, setup, client = [str(Path(arg).resolve()) for arg in sys.argv[1:]]
    env, email, password = wire.owned_setup(cli, setup, "test-client@example.test")
    with wire.server("--accounts", "--port", "0", env=env, exe=cli) as port:
        data = (email + "\n" + password + "\n").encode()
        result = subprocess.run([client, "account", str(port)], input=data, env=env,
                                capture_output=True, timeout=35)
        assert result.returncode == 0, ("account test client failed", result.returncode,
                                       len(result.stdout), len(result.stderr))
        assert result.stdout == b"account client verified\n" and not result.stderr
        print("Owned account HTTP client verified denied access, paired CSRF login and logout")


if __name__ == "__main__":
    run()
