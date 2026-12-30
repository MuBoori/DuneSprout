"""Generate, register, build, inspect and verify a migration in an owned disposable app."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile


def tracked_source(source, target):
    names = subprocess.check_output(["git", "ls-files", "-z", "--cached"], cwd=source).split(b"\0")
    for raw in names:
        if not raw:
            continue
        name = Path(os.fsdecode(raw))
        assert not name.is_absolute() and ".." not in name.parts
        path = target / name
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy(source / name, path, follow_symlinks=False)
    qualified = source / ".postgres"
    if qualified.is_dir():
        (target / ".postgres").symlink_to(qualified.resolve(), target_is_directory=True)


def replace_once(path, needle, replacement):
    original = path.read_text()
    assert original.count(needle) == 1, path
    path.write_text(original.replace(needle, replacement))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=["dev", "release"], default="dev")
    args = parser.parse_args()
    source = Path(__file__).resolve().parents[2]
    build_env = dict(os.environ)
    run_env = {key: value for key, value in build_env.items()
               if not key.startswith(("FRAMEWORK_", "CAQTI_", "PG"))}
    run_env["FRAMEWORK_ENV"] = "test"
    name = "discovery_workflow_items"
    version = "20981231000001"

    with tempfile.TemporaryDirectory(prefix="framework-agent-workflow-") as temporary:
        temporary = Path(temporary)
        project = temporary / "app"
        project.mkdir()
        tracked_source(source, project)
        unrelated = temporary / "unrelated"
        unrelated.mkdir(mode=0o555)
        demo = project / "examples/demo"
        replace_once(demo / "main.ml", '~name:"framework-demo"', '~name:"agent-disposable-app"')
        executable = project / "_build/default/examples/demo/main.exe"

        def build():
            subprocess.run(["dune", "build", "--root", ".", "-j2", "--profile", args.profile,
                            "examples/demo/main.exe"], cwd=project, env=build_env, check=True, timeout=240)

        def invoke(operation, *flags, cwd=unrelated, expected=0):
            result = subprocess.run([executable, operation, "--json", *flags],
                                    cwd=cwd, env=run_env, text=True, capture_output=True, timeout=10)
            assert result.returncode == expected, (operation, result.stdout, result.stderr)
            assert not result.stderr and result.stdout.count("\n") == 1
            envelope = json.loads(result.stdout)
            assert envelope["schema_version"] == 1 and envelope["operation"] == operation
            assert envelope["ok"] == (expected == 0)
            return envelope["data" if expected == 0 else "error"]

        try:
            build()
            first = invoke("inspect")
            assert first["application"]["name"] == "agent-disposable-app"
            assert {c["name"]: c["effect"] for c in first["commands"]}["make:migration"] == "workspace_write"
            documentation = invoke("docs", "--app-version", first["application"]["version"])
            assert documentation["application"] == first["application"]
            assert invoke("verify")["examples"] == [example["id"] for example in documentation["examples"]]
            preview = invoke("make:migration:preview", name, "--migration-version", version, cwd=project)
            actions = "\n".join(preview["next_actions"])
            for inventory in ("config/demo-boundary.json", "config/trusted-modules.md"):
                assert inventory in actions, f"missing demo registration guidance for {inventory}"
            generated = project / preview["path"]
            assert generated.parent == project / "database/migrations" and not generated.exists()
            assert invoke("make:migration", name, "--migration-version", version, cwd=project)["path"] == preview["path"]
            assert generated.read_text() == preview["source"]
            assert invoke("make:migration", name, "--migration-version", version, cwd=project,
                          expected=5)["code"] == "operation_failed"
            assert generated.read_text() == preview["source"]
            assert invoke("verify", "--expect-migration-version", version, expected=2)["code"] == "migration_not_compiled"

            # Review the known generated template, add a typed column and register the source explicitly.
            replace_once(generated, '[Schema.id "id"]',
                         '[Schema.id "id"; Schema.column "label" (Sql_type.text ~max_bytes:120 ())]')
            module = generated.stem
            dune = demo / "dune"
            previous = first["migrations"][-1]
            previous_module = f'm{previous["version"]}_{previous["name"]}'
            # The audit manifest shares this library's module list.
            replace_once(dune, f" {previous_module}", f" {previous_module} {module}")
            with dune.open("a") as declarations:
                declarations.write(f"\n(copy_files ../../database/migrations/{generated.name})\n")
            previous_entry = f"  {previous_module.capitalize()}.migration;\n"
            replace_once(demo / "app_migrations.ml", previous_entry,
                         previous_entry + f"  {module.capitalize()}.migration;\n")
            replace_once(project / "config/trusted-modules.md",
                         "`examples/demo/app_migrations.ml` | Compiled schema",
                         f"`{preview['path']}`, `examples/demo/app_migrations.ml` | Compiled schema")
            boundary = project / "config/demo-boundary.json"
            inventory = json.loads(boundary.read_text())
            inventory["configuration"]["examples/demo/dune"] = hashlib.sha256(dune.read_bytes()).hexdigest()
            inventory["external_migrations"].append({"source":preview["path"],"destination":generated.name})
            boundary.write_text(json.dumps(inventory, indent=2) + "\n")

            build()
            after = invoke("inspect")
            assert {key:value for key,value in after.items() if key != "migrations"} == {
                key:value for key,value in first.items() if key != "migrations"}
            assert after["migrations"][:-1] == first["migrations"]
            compiled = after["migrations"][-1]
            assert compiled["version"] == version and compiled["name"] == name and compiled["reversible"]
            expectation = ["--expect-migration-version", version, "--expect-checksum"]
            assert invoke("verify", *expectation, compiled["checksum"])["migration"] == compiled
            assert invoke("verify", *expectation, "f" * 64, expected=2)["code"] == "migration_checksum_mismatch"
            subprocess.run([
                sys.executable, "-B", source / "test/with_postgres.py", "--owned-tree",
                sys.executable, "-B", source / "test/agent_workflow/check_live_migration.py",
                executable, version, compiled["checksum"],
            ], cwd=project, env=build_env, check=True, timeout=120)
            example_source = project / "examples/developer_examples/public_route.ml"
            replace_once(example_source, "actual_reason = reason", 'actual_reason = "changed fixture expectation"')
            build()
            assert invoke("verify", expected=2)["code"] == "example_verification_failed"
            assert list(unrelated.iterdir()) == []
        finally:
            unrelated.chmod(0o700)
    print(f"Disposable {args.profile} app generated, registered, built and verified one typed migration, then applied and rolled it back on owned PostgreSQL.")


if __name__ == "__main__":
    main()
