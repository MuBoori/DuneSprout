"""Install the generated extension and link it explicitly into a generated starter."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent / "application_skeleton"))
from test_generator import PINS, generate, installed, qualify_catalog, repin, run, serve

NAME = "greeting-card"
PACKAGE = "fw-ext-greeting-card"
MODULE = "Fw_ext_greeting_card"
MARKER = ".framework-package-generated"


def validate_incomplete(plan, incomplete, env, profile):
    incomplete.mkdir()
    for entry in plan["files"]:
        if entry["path"] != MARKER:
            output = incomplete / entry["path"]
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_bytes(entry["content"].encode())
    result = subprocess.run(["dune", "build", "--profile", profile, "-p", PACKAGE, PACKAGE + ".install"],
                            cwd=incomplete, env=env, capture_output=True, text=True, timeout=40)
    assert result.returncode and MARKER in result.stderr, ("missing completion marker", result.returncode)
    prefix = incomplete.parent / "incomplete-deployment"
    attempt = subprocess.run(["dune", "install", "--profile", profile, "--prefix", prefix, PACKAGE],
                             cwd=incomplete, env=env, capture_output=True, text=True, timeout=40)
    assert attempt.returncode and not prefix.exists(), ("incomplete package installed", attempt.returncode)


def qualify(app, env, profile):
    work = app.parent
    starter = app / "_build/default/bootstrap/main.exe"
    demo = Path(env["PATH"].split(os.pathsep)[0]) / "framework-demo"
    offline = dict(env, FRAMEWORK_ENV="invalid", FRAMEWORK_DATABASE_URL="invalid",
                   FRAMEWORK_MIGRATION_DATABASE_URL="invalid")
    run(["dune", "build", "--profile", profile, "@all", "@runtest"], app, env)
    qualify_catalog(starter, env)
    manifest = run([starter, "inspect", "--json"], app, offline)
    effects = {entry["name"]: entry["effect"] for entry in json.loads(manifest)["data"]["commands"]}
    assert effects["make:package:preview"] == "offline_read"
    assert effects["make:package"] == "workspace_write"
    preview = run([starter, "make:package:preview", NAME, "--json"], work, offline)
    assert preview == run([demo, "make:package:preview", NAME, "--json"], work, offline)
    plan = json.loads(preview)["data"]
    extension = work / PACKAGE
    assert not extension.exists()
    assert plan["module"] == MODULE
    finished = json.loads(run([starter, "make:package", NAME, "--json"], work, offline))["data"]
    assert finished == {key: value for key, value in plan.items() if key != "files"} | {"complete": True}
    for entry in plan["files"]:
        assert (extension / entry["path"]).read_bytes() == entry["content"].encode()
    assert run([starter, "inspect", "--json"], app, offline) == manifest

    validate_incomplete(plan, work / "incomplete", env, profile)
    qualify_registered(app, env, profile, extension, manifest, offline,
                       expected_title=f"{app.name} &lt;external&gt; &amp;")


def qualify_registered(app, env, profile, extension, manifest, offline, *, expected_title, jobs=None, pinned=True):
    work = app.parent
    starter = app / "_build/default/bootstrap/main.exe"
    build = ["dune", "build", "--profile", profile]
    if jobs is not None:
        build += ["-j", str(jobs)]
    run([*build, "-p", PACKAGE, PACKAGE + ".install"], extension, env)
    extension_prefix = work / "extension-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", extension_prefix, PACKAGE], extension, env)
    env = dict(env, OCAMLPATH=str(extension_prefix / "lib") + os.pathsep + env["OCAMLPATH"])
    assert Path(run(["ocamlfind", "query", PACKAGE], work, env).strip()).is_relative_to(extension_prefix)
    serve(env, starter, app, "/", "A typed OCaml application")

    # Only reviewed application composition can link and use the extension.
    view = app / "resources/views/home_page.ml"
    original = view.read_text()
    assert 'h1 [text title];' in original
    view.write_text(original.replace('h1 [text title];', f'{MODULE}.heading (title ^ " <external> &");'))
    command = [*build, "bootstrap/main.exe"]
    denied = subprocess.run(command, cwd=app, env=env, capture_output=True, text=True, timeout=40)
    assert denied.returncode and f"Unbound module {MODULE}" in denied.stderr

    view_dune = app / "resources/views/dune"
    content = view_dune.read_text()
    view_dune.write_text(content.replace("(libraries framework-view)", f"(libraries framework-view {PACKAGE})"))
    # Starters from revisions before build-input pins (the compatibility
    # baseline, pinned=False) have no pin manifest; every current starter
    # must have one.
    assert (app / PINS).exists() == pinned, (app / PINS, pinned)
    if pinned:
        unpinned = subprocess.run(command, cwd=app, env=env, capture_output=True, text=True, timeout=40)
        assert unpinned.returncode and "build-input-pin: " in unpinned.stderr, unpinned.stderr
        repin(app)
    unchecked = subprocess.run(command, cwd=app, env=env, capture_output=True, text=True, timeout=40)
    assert unchecked.returncode and "ordinary-dependency: home_page.ml" in unchecked.stderr

    allow = f"%{{lib:{PACKAGE}:{MODULE.lower()}.cmi}} %{{lib:{PACKAGE}:{MODULE.lower()}.cmx}}"
    public = "%{lib:framework-view:framework_view.cmi}"
    view_dune.write_text(view_dune.read_text().replace(public, public + " " + allow))
    if pinned:
        repin(app)
    starter_pkg = "app-" + app.name
    for suffix in (".opam", ".opam.locked"):
        manifest_file = app / (starter_pkg + suffix)
        metadata = manifest_file.read_text()
        assert "depends: [" in metadata
        manifest_file.write_text(metadata.replace("depends: [", f'depends: [\n  "{PACKAGE}" {{= "0.1.0"}}', 1))
    if pinned:
        # The root .opam file is a pinned build input: record the reviewed edit.
        unpinned = subprocess.run(command, cwd=app, env=env, capture_output=True, text=True, timeout=40)
        assert unpinned.returncode and "build-input-pin: " in unpinned.stderr, unpinned.stderr
        repin(app)
    run([*build, starter_pkg + ".install", "@runtest"], app, env)
    deploy = work / "app-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deploy, starter_pkg], app, env)
    launcher = deploy / "bin" / starter_pkg
    assert run([launcher, "inspect", "--json"], app, offline) == manifest
    serve(env, launcher, app, "/", f"<h1>{expected_title}</h1>")
    print("Installed pure view extension required explicit dependency and policy registration and rendered safely over HTTP.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=("dev", "release"), required=True)
    config = parser.parse_args()
    installed(config.profile, generate_project=generate, qualify=qualify)
