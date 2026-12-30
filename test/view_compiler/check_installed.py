"""Build handwritten templates in an ordinary installed generated starter."""

import argparse
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "test/application_skeleton"))
from test_generator import installed, repin, run, serve
from test_inspection import verify as verify_inspection


TEMPLATE = r'''{% model Template_model.t %}
<h1>Escaped "source" \ & {{model.name}}!</h1>
{% if model.visible %}
<div>
{% for item in model.items %}
<p><a href="{{item.destination}}">Read {{ item.label }}!</a></p>
{% endfor %}
</div>
{% else %}
<p>Not visible</p>
{% endif %}
<p>{{ model.perform }}</p>
'''

MODEL = """type entry = { label : string; destination : Framework_core.Safe_url.t }

type t = { name : string; visible : bool; items : entry list; perform : string }
"""

HOME = """let render assets title =
  let module V = Framework_view.View in
  let destination = Result.get_ok (Framework_core.Safe_url.of_string "/guide") in
  let first : Template_model.entry = {label = "<first>"; destination} in
  let second : Template_model.entry = {label = "second & last"; destination} in
  let model : Template_model.t =
    {name = "<img onerror=alert(1)>"; visible = true; items = [first; second; first];
     perform = "Perform & verify"} in
  V.page ~title ?assets
    (Template_body.render ~model @
     Template_body.render ~model:{model with items=[]} @
     Template_body.render ~model:{model with visible=false})
"""

RULE = """
(rule
 (target template_body.ml)
 (action
  (with-stdout-to %{target}
   (run %{bin:framework-view-compile} %{dep:home.fwt}))))
"""


def qualify(app, env, profile):
    compiler = Path(shutil.which("framework-view-compile", path=env["PATH"]))
    assert compiler == app.parent / "stage/bin/framework-view-compile"
    verify_inspection(compiler, app.parent / "stage/share/framework-view-compiler/template-inspect-v1.schema.json")
    assert "framework-view-compiler" not in (app / "app-sample-notes.opam").read_text()
    for name in ("app-sample-notes.opam", "app-sample-notes.opam.locked"):
        package = app / name
        package.write_text(package.read_text().replace('depends: [', 'depends: [\n  "framework-view-compiler" {= "0.1.0~dev"}', 1))
    views = app / "resources/views"
    dune = views / "dune"
    dune.write_text(dune.read_text()
        .replace("(modules home_page)", "(modules home_page template_model template_body)")
        .replace("(libraries framework-view)", "(libraries framework-view framework-core)")
        .replace("%{lib:framework-view:framework_view.cmi}",
                 "%{lib:framework-view:framework_view.cmi} %{lib:framework-core:framework_core.cmi}")
        + RULE)
    # The reviewed registration edits a pinned Dune file; record its digest.
    repin(app)
    template = views / "home.fwt"
    template.write_text(TEMPLATE)
    model = views / "template_model.ml"
    model.write_text(MODEL)
    (views / "home_page.ml").write_text(HOME)
    options = ["--profile", profile, "-j", "1"]
    build = ["dune", "build", *options, "app-sample-notes.install"]
    run(build, app, env)
    generated = app / "_build/default/resources/views/template_body.ml"
    first_source = generated.read_bytes()
    assert b"Template_model.t" in first_source
    run(["dune", "clean"], app, env)
    run(build, app, env)
    assert generated.read_bytes() == first_source

    # A build of the normal executable must use the verifier for the expanded library.
    assert (generated.parent / "policy.checked").is_file()
    deployment = app.parent / "deployment"
    run(["dune", "install", "--profile", profile, "--prefix", deployment, "app-sample-notes"], app, env)
    assets = deployment / "share/app-sample-notes/public"
    name = "&lt;img onerror=alert(1)&gt;"
    heading = '<h1>Escaped &quot;source&quot; \\ &amp; ' + name + '!</h1>'
    first = '<li><p><a href="/guide">Read &lt;first&gt;!</a></p></li>'
    second = '<li><p><a href="/guide">Read second &amp; last!</a></p></li>'
    perform = '<p>Perform &amp; verify</p>'
    expected = (heading + '<div><ul>' + first + second + first + '</ul></div>' + perform +
                heading + '<div><ul></ul></div>' + perform + heading + '<p>Not visible</p>' + perform)
    serve(env, deployment / "bin/app-sample-notes", deployment, "/", expected, assets=assets)

    def reject(source, location, message):
        template.write_text(source)
        refused = subprocess.run(build, cwd=app, env=env, capture_output=True, text=True, timeout=90)
        assert refused.returncode != 0, message
        assert location in refused.stderr, refused.stderr
        assert message in refused.stderr, refused.stderr

    reject(TEMPLATE.replace("model.name", "model.visible"), '"home.fwt", line 2, characters 27-40', "string")
    reject(TEMPLATE.replace("model.visible", "model.name"), '"home.fwt", line 3, characters 6-16', "bool")
    reject(TEMPLATE.replace("item.destination", "item.label"), '"home.fwt", line 6, characters 14-24', "Safe_url.t")
    reject(TEMPLATE.replace("model.items", "model.name"), '"home.fwt", line 5, characters 15-25', "list")
    reject(TEMPLATE.replace("item.label", "item.missing"), '"home.fwt", line 6, characters 47-54', "missing")
    reject(TEMPLATE.replace("Template_model.t", "Template_model.other"), '"home.fwt", line 1, characters 9-29',
           "Unbound type constructor")
    reject(TEMPLATE.replace("model.name", "item.label"), "home.fwt:2:28:", "expected a field path")


if __name__ == "__main__":
    args = argparse.ArgumentParser()
    args.add_argument("--profile", choices=["dev", "release"], default="release")
    selected = args.parse_args()
    installed(selected.profile, qualify=qualify, extra_packages=("framework-view-compiler",), jobs=1)
