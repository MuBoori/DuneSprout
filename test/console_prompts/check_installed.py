"""Exercise native/bytecode PTY prompts through a genuinely installed generated CLI."""
import argparse
import faulthandler
import json
import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "application_skeleton"))
from test_generator import installed, repin, run
from test_cli import qualify

PACKAGES = ("framework-console", "framework-console-eio", "framework-console-terminal")


def generate(generator, work, env):
    run([generator, "console-prompt"], work, env)
    return work / "console-prompt"


def check(app, env, profile):
    stage = app.parent / "stage"
    for package in PACKAGES:
        target = Path(run(["ocamlfind", "query", package], app, env).strip()).resolve()
        assert target.is_relative_to(stage)
    build = ["dune", "build", "--profile", profile, "-j", "2"]
    run([*build, "bootstrap/main.exe"], app, env)
    native = app / "_build/default/bootstrap/main.exe"
    baseline = json.loads(run([native, "inspect", "--json"], app, env))
    parent = app / "bootstrap"
    (parent / "prompt_fixture.ml").write_bytes((HERE / "prompt_fixture.ml").read_bytes())
    main = parent / "main.ml"
    source = main.read_text()
    marker = "let commands = ["
    assert source.count(marker) == 1
    main.write_text(source.replace(marker, marker + """
  listener ~json:true "fixture:prompt" "Run a typed preview fixture."
    Prompt_fixture.term;"""))
    dune = parent / "dune"
    config = dune.read_text()
    assert config.count("(modules main ") == 1 and config.count("(libraries app_config ") == 1
    dune.write_text(config.replace("(modules main ", "(modules main prompt_fixture ")
                    .replace("(libraries app_config ",
                             "(modes native byte)\n (libraries " + " ".join(PACKAGES) + " app_config "))
    for opam in app.glob("app-*.opam*"):
        source = opam.read_text()
        assert source.count("depends: [") == 1
        pins = "".join(f'\n  "{package}" {{= "0.1.0~dev"}}' for package in PACKAGES)
        opam.write_text(source.replace("depends: [", "depends: [" + pins))
    # Record the reviewed bootstrap rule and console dependencies.
    repin(app)
    run([*build, "bootstrap/main.exe", "bootstrap/main.bc", "app-console-prompt.install"], app, env)
    prefix = app.parent / "prompt-consumer"
    run(["dune", "install", "--profile", profile, "--prefix", prefix, "app-console-prompt"], app, env)
    library_paths = [str(stage / "lib/stublibs")]
    if switch := env.get("OPAM_SWITCH_PREFIX"):
        library_paths.append(str(Path(switch) / "lib/stublibs"))
    if existing := env.get("CAML_LD_LIBRARY_PATH"):
        library_paths.append(existing)
    isolated = dict(env, FRAMEWORK_ENV="production", FRAMEWORK_DATABASE_URL="offline-canary",
                    CAML_LD_LIBRARY_PATH=os.pathsep.join(library_paths))
    for executable in (prefix / "bin/app-console-prompt", app / "_build/default/bootstrap/main.bc"):
        print(f"{profile}: checking {executable.name} prompt controls", flush=True)
        refused = subprocess.run([executable, "fixture:prompt", "--progress-only"],
                                 cwd=app, env=isolated, capture_output=True, timeout=8)
        assert (refused.returncode, refused.stdout, refused.stderr) == (
            3, b"", b"Production listener disabled.\n")
        qualify(executable, dict(isolated, FRAMEWORK_ENV="test"))
        result = subprocess.run([executable, "inspect", "--json"], cwd=app, env=isolated,
                                capture_output=True, timeout=8)
        assert result.returncode == 0 and result.stderr == b""
        observed = json.loads(result.stdout)
        commands = observed["data"]["commands"]
        [command] = [value for value in commands if value["name"] == "fixture:prompt"]
        assert command == {"name":"fixture:prompt","effect":"listener","json_output":True,"variants":[]}
        commands.remove(command)
        assert observed == baseline
        print(f"{profile}: {executable.name} completed real PTY and pipe controls with unchanged prior manifest")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", required=True, choices=["dev", "release"])
    profile = parser.parse_args().profile
    # Capture file and line information without logging any prompt input.
    faulthandler.dump_traceback_later(180, repeat=True)
    try:
        installed(profile, generate_project=generate, qualify=check, extra_packages=PACKAGES)
    finally:
        faulthandler.cancel_dump_traceback_later()
