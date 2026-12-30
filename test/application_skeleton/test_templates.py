"""Exercise the opt-in compiled template starter through its installed generator."""
import argparse
import json
from pathlib import Path
import shutil
import sys

from test_generator import files_by_path, installed, qualify_docs, run, serve


sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from discovery_schema import DiscoverySchema


def generate(generator, work, env):
    plain = files_by_path(run([generator, "plain", "--preview", "--json"], work, env))
    assert "resources/views/home.fwt" not in plain
    for flags in ([], ["--authenticated"], ["--authenticated", "--recovery", "--registration", "--frontend"]):
        name = "sample-notes" if not flags else ("recovery-notes" if "--recovery" in flags else "auth-notes")
        args = [generator, name, "--templates", *flags]
        plan = files_by_path(run([*args, "--preview", "--json"], work, env))
        template = plan["resources/views/home.fwt"]
        assert "{% model Home_model.t %}" in template and "{{model.title}}" in template
        assert ("Sign in" in template) == bool(flags)
        assert ("Forgot password" in template) == ("--recovery" in flags)
        assert plan["resources/views/dune"].count("framework-view-compile}") == 1
        for suffix in (".opam", ".opam.locked"):
            assert '"framework-view-compiler" {build & = "0.1.0~dev"}' in plan["app-" + name + suffix]
        assert not (work / name).exists()
        assert json.loads(run([*args, "--json"], work, env))["ok"]
        for path, content in plan.items():
            assert (work / name / path).read_text() == content
    return work / "sample-notes"


def qualify(app, env, profile):
    options = ["--profile", profile, "-j", "1"]
    stage = app.parent / "stage"
    schema = DiscoverySchema(json.loads(
        (stage / "share/framework-view-compiler/template-inspect-v1.schema.json").read_text()))
    for name in ("sample-notes", "auth-notes", "recovery-notes"):
        project = app.parent / name
        template = "resources/views/home.fwt"
        assert f"framework-view-compile --inspect --json {template}" in (project / "README.md").read_text()
        inspection = json.loads(run([stage / "bin/framework-view-compile", "--inspect", "--json", template], project, env))
        assert schema.accepts(inspection), inspection
        data = inspection["data"]
        assert data["model"]["name"] == "Home_model.t" and data["type_check"] == "deferred_to_ocaml"
        fields = [("model.title", "text")]
        if name != "sample-notes":
            fields.extend([("model.login", "safe_url"), ("model.notes", "safe_url")])
        if name == "recovery-notes":
            fields.extend([("model.forgot", "safe_url"), ("model.reset", "safe_url")])
        assert [(use["path"], use["context"]) for use in data["uses"]] == fields
        lines = (project / template).read_bytes().splitlines()
        for use in data["uses"]:
            assert lines[use["line"] - 1][use["column"] - 1:].startswith(use["path"].encode())
        # Normal build of the declared, policy-checked view for each profile.
        run(["dune", "build", *options, "resources/views/policy.checked"], project, env)
        probe = project / "template_probe"
        probe.mkdir()
        (probe / "dune").write_text("(executable (name render) (libraries app_views framework-view))\n")
        (probe / "render.ml").write_text(
            'let () = print_string (Framework_view.View.render (Home_page.render None "<Title>"))\n')
        page = run(["dune", "exec", *options, "./template_probe/render.exe"], project, env)
        assert "<h1>&lt;Title&gt;</h1>" in page
        links = [] if name == "sample-notes" else [("/login", "Sign in"), ("/account/notes", "Private notes")]
        if name == "recovery-notes":
            links += [("/forgot-password", "Forgot password"), ("/reset-password", "Enter reset code")]
        body = " · ".join(f'<a href="{url}">{label}</a>' for url, label in links) or "A typed OCaml application"
        assert f"<p>{body}</p>" in page
        # The probe is not part of the application: its unpinned dune file
        # would be refused by the gates (every build file is pinned).
        shutil.rmtree(probe)
    template = app / "resources/views/home.fwt"
    template.write_text(template.read_text().replace("A typed OCaml application", "Edited & compiled"))
    package = "app-sample-notes"
    run(["dune", "build", *options, package + ".install"], app, env)
    deployment = app.parent / "template-deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deployment, package], app, env)
    assets = deployment / "share" / package / "public"
    executable = deployment / "bin" / package
    qualify_docs(executable, app, env)
    serve(env, executable, deployment, "/", "<p>Edited &amp; compiled</p>", assets=assets)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", choices=("dev", "release"), default="release")
    installed(parser.parse_args().profile, generate_project=generate, qualify=qualify,
              extra_packages=("framework-view-compiler",), jobs=1)
