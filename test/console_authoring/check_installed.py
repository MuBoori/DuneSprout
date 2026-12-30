"""Stage framework-console and run a typed command in an actual generated starter."""
import argparse
import json
import os
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "application_skeleton"))
from test_generator import installed, repin, run
from test_cli import qualify, run_process


def generate(generator, work, env):
    run([generator, "console-fixture"], work, env)
    return work / "console-fixture"


def check(app, env, profile):
    assert Path(run(["ocamlfind", "query", "framework-console"], app, env).strip()).is_relative_to(app.parent / "stage")
    build = ["dune", "build", "--profile", profile, "-j", "2"]
    run([*build, "bootstrap/main.exe"], app, env)
    native = app / "_build/default/bootstrap/main.exe"
    baseline = json.loads(run([native, "inspect", "--json"], app, env))
    parent = app / "bootstrap"
    (parent / "console_example.ml").write_bytes((HERE / "fixture.ml").read_bytes())
    main = parent / "main.ml"
    source = main.read_text()
    marker = "let commands = ["
    assert source.count(marker) == 1
    main.write_text(source.replace(marker, marker + """
  command "fixture:console" "Run an offline typed fixture." "offline_read"
    ~json:true Console_example.term;"""))
    dune = parent / "dune"
    config = dune.read_text()
    assert config.count("(modules main ") == 1 and config.count("(libraries app_config ") == 1
    dune.write_text(config.replace("(modules main ", "(modules main console_example ")
                    .replace("(libraries app_config ", "(modes native byte)\n (libraries framework-console app_config "))
    for opam in app.glob("app-*.opam*"):
        source = opam.read_text()
        assert source.count("depends: [") == 1
        opam.write_text(source.replace("depends: [", 'depends: [\n  "framework-console" {= "0.1.0~dev"}'))
    # bootstrap/dune and the root .opam file are pinned: record the reviewed edits.
    repin(app)
    run([*build, "bootstrap/main.exe", "bootstrap/main.bc", "app-console-fixture.install"], app, env)
    installed_prefix = app.parent / "consumer"
    run(["dune", "install", "--profile", profile, "--prefix", installed_prefix, "app-console-fixture"], app, env)
    byte = app / "_build/default/bootstrap/main.bc"
    staged_bin = installed_prefix / "bin/app-console-fixture"
    assert staged_bin.is_file() and byte.is_file()

    def launch(exe, args, data=b""):
        hostile = dict(env, FRAMEWORK_ENV="production", FRAMEWORK_DATABASE_URL="offline-canary")
        stage = app.parent / "stage/lib/stublibs"
        paths = [str(stage)]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            paths.append(str(Path(switch) / "lib/stublibs"))
        if existing := env.get("CAML_LD_LIBRARY_PATH"):
            paths.append(existing)
        hostile["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(paths)
        return run_process(exe, args, data, cwd=app, env=hostile)

    for executable in (staged_bin, byte):
        qualify(executable, invoke=launch)
        status, out, err = launch(executable, ["inspect", "--json"])
        assert (status, err) == (0, "")
        observed = json.loads(out)
        commands = observed["data"]["commands"]
        [command] = [value for value in commands if value["name"] == "fixture:console"]
        assert command == {"name":"fixture:console", "effect":"offline_read", "json_output":True, "variants":[]}
        commands.remove(command)
        assert observed == baseline
        print(f"{profile}: {executable.name} command results, lifecycle, streams and unchanged prior manifest verified")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, choices=["dev", "release"])
    profile = parser.parse_args().profile
    installed(profile, generate_project=generate, qualify=check, extra_packages=["framework-console"])
