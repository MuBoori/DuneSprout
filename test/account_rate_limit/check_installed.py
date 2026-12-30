"""Build the owner-notes rate limiter from installed framework packages."""

import argparse
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/application_skeleton"))
from test_generator import installed, run


def qualify(app, env, profile):
    consumer = app.parent / "consumer"
    consumer.mkdir()
    sources = {
        "fixture.ml": "test/account_rate_limit/fixture.ml",
        "setup.ml": "test/account_login_setup.ml",
        "account_setup_operator.ml": "examples/owner_notes/account_setup_operator.ml",
        "owner_notes.ml": "examples/owner_notes/owner_notes.ml",
        "owner_notes.mli": "examples/owner_notes/owner_notes.mli",
        "account_page.ml": "examples/owner_notes/account_page.ml",
        "owner_notes_browser.ml": "examples/owner_notes/owner_notes_browser.ml",
        "owner_notes_browser.mli": "examples/owner_notes/owner_notes_browser.mli",
        "m20261205020000_create_owner_notes.ml": "database/migrations/m20261205020000_create_owner_notes.ml",
        "cli_output.ml": "examples/demo/cli_output.ml",
        "route_report.ml": "examples/demo/route_report.ml",
    }
    for name, source in sources.items():
        shutil.copyfile(ROOT / source, consumer / name)
    (consumer / "dune-project").write_text("(lang dune 3.23)\n(implicit_transitive_deps false)\n")
    (consumer / "dune").write_text("""
(executable
 (name fixture)
 (modes exe byte_complete)
 (modules fixture owner_notes account_page owner_notes_browser m20261205020000_create_owner_notes cli_output route_report)
 (libraries framework-auth.bootstrap framework-auth.browser framework-auth.service framework-core framework-view
  framework-db framework-http framework-http.internal framework-http.bootstrap framework-rate-limit
  framework-kit.demo_data framework-migrate caqti-eio eio eio_main yojson))
(executable
 (name setup)
 (modules setup account_setup_operator)
 (libraries framework-auth.model framework-auth.credentials framework-db framework-crypto framework-crypto.bootstrap
  caqti-eio eio eio_main unix))
""")
    stage = Path(run(["ocamlfind", "query", "framework-rate-limit"], consumer, env).strip()).parents[1]
    grants = stage / "share/framework-rate-limit/account-rate-limit-grants.sql"
    assert grants.read_bytes() == (ROOT / "config/postgresql/account-rate-limit-grants.sql").read_bytes()
    run(["dune", "build", "--profile", profile, "-j", "1", "fixture.exe", "fixture.bc.exe", "setup.exe"], consumer, env)
    target = consumer / "_build/default"
    output = run([sys.executable, "-B", ROOT/"test/with_postgres.py", "--fsync",
                  sys.executable, "-B", ROOT/"test/account_rate_limit/check.py",
                  stage/"bin/framework-demo", target/"setup.exe", target/"fixture.exe", target/"fixture.bc.exe",
                  ROOT/"config/postgresql/owner-notes-grants.sql", grants,
                  ROOT/"docs/routes-output-v14.schema.json"], consumer, env)
    print(output.rstrip(), flush=True)

    ordinary = consumer / "ordinary.ml"
    ordinary.write_text("let _ = Framework_rate_limit.Account.admit\n"
                        "let _ = Account_service.Recipient.admit_read\n")
    run(["ocamlfind", "ocamlc", "-thread", "-bin-annot", "-package",
         "framework-rate-limit,framework-auth.service", "-c", ordinary], consumer, env)
    denied = subprocess.run([stage/"bin/framework-policy", consumer/"ordinary.cmt"],
                            env=env, cwd=consumer, text=True, capture_output=True, timeout=10)
    assert denied.returncode == 1, denied.stderr
    for module in ("Framework_rate_limit", "Account_service"):
        assert any(": restricted-module: " + module in line for line in denied.stderr.splitlines()), (
            module, denied.stderr)

    witness = consumer / "witness.ml"
    compile_witness = ["ocamlfind", "ocamlc", "-thread", "-package", "framework-db", "-c", witness]
    witness.write_text("let from_pool : Framework_db.Postgres.pool -> Framework_db.Postgres.database_authority =\n"
                       "  Framework_db.Postgres.database_authority\n")
    run(compile_witness, consumer, env)
    witness.write_text('let forged : Framework_db.Postgres.database_authority =\n'
                       '  { socket_directory = "/tmp/db"; port = "5432"; database = "framework_test" }\n')
    rejected = subprocess.run(compile_witness, cwd=consumer, env=env, capture_output=True, text=True, timeout=10)
    assert rejected.returncode != 0 and "Unbound record field" in rejected.stderr and "socket_directory" in rejected.stderr


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=["dev", "release"], default="release")
    options = parser.parse_args()
    installed(options.profile, qualify=qualify,
              extra_packages=["framework-auth", "framework-crypto", "framework-rate-limit"], jobs=1)
