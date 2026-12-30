"""Exercise the shared tenant repository through staged framework packages."""

import argparse
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/application_skeleton"))
from test_generator import installed, run


def qualify(app, env, profile):
    consumer = app.parent / "tenant-consumer"
    consumer.mkdir()
    for name, source in {
        "fixture.ml": "test/tenant_rate_limit/fixture.ml",
        "setup.ml": "test/account_login_setup.ml",
        "account_setup_operator.ml": "examples/owner_notes/account_setup_operator.ml",
        "cli_output.ml": "examples/demo/cli_output.ml",
        "route_report.ml": "examples/demo/route_report.ml",
    }.items():
        shutil.copyfile(ROOT / source, consumer / name)
    (consumer / "dune-project").write_text("(lang dune 3.23)\n(implicit_transitive_deps false)\n")
    (consumer / "dune").write_text("""
(executable
 (name fixture)
 (modules fixture cli_output route_report)
 (libraries framework-kit.shared_tenant_notes framework-kit.demo_data
  framework-auth.bootstrap framework-auth.browser framework-auth.service
  framework-core framework-db framework-http framework-http.internal framework-http.bootstrap
  framework-rate-limit framework-migrate caqti-eio eio eio_main yojson))
(executable
 (name setup)
 (modules setup account_setup_operator)
 (libraries framework-auth.model framework-auth.credentials framework-db framework-crypto framework-crypto.bootstrap
  caqti-eio eio eio_main unix))
""")
    stage = Path(run(["ocamlfind", "query", "framework-rate-limit"], consumer, env).strip()).parents[1]
    assert Path(run(["ocamlfind","query","framework-kit.shared_tenant_notes"], consumer, env).strip()).is_relative_to(stage)
    grants = stage / "share/framework-rate-limit/tenant-rate-limit-grants.sql"
    assert grants.read_bytes() == (ROOT / "config/postgresql/tenant-rate-limit-grants.sql").read_bytes()
    run(["dune","build","--profile",profile,"-j","1","fixture.exe","setup.exe"], consumer, env)
    target = consumer / "_build/default"
    print(run([sys.executable,"-B",ROOT/"test/with_postgres.py","--fsync",
               sys.executable,"-B",ROOT/"test/tenant_rate_limit/check.py",
               target/"setup.exe",target/"fixture.exe",grants,ROOT/"docs/routes-output-v15.schema.json"],
              consumer,env).rstrip(), flush=True)
    negative = consumer / "forged.ml"
    negative.write_text('let charge store policy = Framework_rate_limit.Tenant.admit store policy "tenant-1"\n')
    compiler = ["ocamlfind","ocamlc","-thread","-bin-annot","-package",
                "framework-rate-limit,framework-kit.shared_tenant_notes","-c"]
    rejected = subprocess.run([*compiler, negative], cwd=consumer, env=env, text=True,
                              capture_output=True, timeout=10)
    assert rejected.returncode != 0 and "quota_identity" in rejected.stderr
    ordinary = consumer / "ordinary.ml"
    ordinary.write_text("let _ = Framework_rate_limit.Tenant.admit\nlet _ = Shared_tenant_notes.routes\n")
    run([*compiler,ordinary],consumer,env)
    denied = subprocess.run([stage/"bin/framework-policy", consumer/"ordinary.cmt"],
                            cwd=consumer,env=env,text=True,capture_output=True,timeout=10)
    assert denied.returncode == 1 and "Framework_rate_limit" in denied.stderr and "Shared_tenant_notes" in denied.stderr


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile",choices=["dev","release"],default="release")
    args = parser.parse_args()
    installed(args.profile,qualify=qualify,extra_packages=["framework-auth","framework-crypto","framework-rate-limit"],jobs=1)
