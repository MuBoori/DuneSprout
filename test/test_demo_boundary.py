"""Reconcile independently compiled fixture units against the actual demo layout."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

CHECKER, ROOT = map(lambda item: Path(item).resolve(), sys.argv[1:])
sys.argv[1:] = []
DEMO = Path("examples/demo")
ORD = DEMO / "controllers"
OBJS = ORD / ".demo_controllers.objs/byte"
WRAPPER = ORD / "demo_controllers.ml-gen"
LAYOUT = Path("config/demo-boundary.json")


class Membership(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.inventory = json.loads((ROOT / LAYOUT).read_text())
        self.authored = [*self.inventory["privileged_sources"], str(DEMO / "dune"),
                         str(ORD / "dune")]
        for path in set(self.authored) | set(self.inventory["configuration"]) | {LAYOUT}:
            target = self.root / path
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / path, target)
        # This one-module compiler fixture owns App independently of the demo's sibling modules.
        app = ORD / "app.ml"
        (self.root / app).write_text('let report = Framework_http.Http.text "fixture"\n')
        self.authored.append(str(app))
        self.inventory["generated_ordinary"] = []
        self.inventory["external_migrations"] = []
        (self.root / LAYOUT).write_text(json.dumps(self.inventory))
        (self.root / OBJS).mkdir(parents=True)
        for path in self.inventory["direct_cmi_dirs"] + ["lib/http/.framework_http_internal.objs/byte"]:
            dest = self.root / path
            dest.mkdir(parents=True, exist_ok=True)
            for cmi in (ROOT / path).glob("*.cmi"):
                shutil.copyfile(cmi, dest / cmi.name)
        self.library_inputs = []
        for role, path in zip(("core", "http", "view", "owner"),
                self.inventory["direct_cmi_dirs"] + ["lib/http/.framework_http_internal.objs/byte"]):
            self.library_inputs.extend(["--" + role + "-cmis", *sorted(
                file.relative_to(self.root) for file in (self.root / path).glob("*.cmi"))])
        self.wrapper("(** @canonical Demo_controllers.App *)\nmodule App = Demo_controllers__App")
        self.compile(ORD / "app.ml", "demo_controllers__App", ["-open", "Demo_controllers"])
        self.extra = []
        self.extra_cmti = []

    def check(self, rule=None, omit=None, diagnostic_path=None):
        def paths(folder, pattern):
            return sorted(str(p.relative_to(self.root)) for p in (self.root / folder).glob(pattern)
                          if p.name != omit)
        args = [*self.library_inputs, "--compiler", shutil.which("ocamlc"), "--build-root", ".", "--layout", LAYOUT, "--demo", DEMO, "--project", "dune-project",
                "--wrapper", WRAPPER, "--authored", *self.authored,
                "--ordinary-ml", *paths(ORD, "*.ml"), "--ordinary-mli", *paths(ORD, "*.mli"),
                "--root-ml", *paths(DEMO, "*.ml"), "--ordinary-cmt", *paths(OBJS, "*.cmt"), *self.extra,
                "--ordinary-cmti", *paths(OBJS, "*.cmti"), *self.extra_cmti]
        result = subprocess.run([CHECKER, *args], cwd=self.root, text=True, capture_output=True)
        if rule is None:
            self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "ok\n", ""))
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stderr.split(" ", 1)[0], rule, result.stderr)
            if diagnostic_path is not None:
                self.assertEqual(result.stderr, f"{rule} {diagnostic_path}\n")

    def compile(self, source, unit, extra_flags=(), wrapper=False, hidden_owner=True,
                mode=None, cwd=None, should_compile=True):
        mode = mode or ("-intf" if source.suffix == ".mli" else "-impl")
        output = OBJS / (unit + (".cmi" if mode == "-intf" else ".cmo"))
        command = ["ocamlc", "-bin-annot", "-w", "+8+74", "-warn-error", "+8+74", "-I", OBJS]
        for visible in ([] if wrapper else self.inventory["direct_cmi_dirs"]):
            command.extend(["-I", visible])
        if hidden_owner:
            command.extend(["-H", "lib/http/.framework_http_internal.objs/byte"])
        result = subprocess.run([*command, *extra_flags, "-o", output, "-c", mode, source],
                                cwd=cwd or self.root, capture_output=True, text=True)
        self.assertEqual(result.returncode == 0, should_compile, result.stderr)

    def test_extra_root_and_stanza(self):
        source = DEMO / "other.ml"
        (self.root / source).write_text("let harmless = 1\n")
        self.authored.append(str(source))
        self.check("unclassified-source")
        self.authored.pop()
        self.check("root-membership")
        (self.root / source).unlink()
        for dep in ["framework_db", "eio"]:
            path = self.root / ORD / "dune"
            original = path.read_text()
            path.write_text(original.replace("framework_http", "framework_http " + dep))
            self.check("configuration-digest")
            path.write_text(original)
        (self.root / DEMO / "dune").write_text("(library (name other))\n")
        self.check("configuration-digest")

    def test_orphan_interface_and_current_directory(self):
        source = ORD / "orphan.mli"
        (self.root / source).write_text("val value : int\n")
        self.authored.append(str(source))
        self.check("ordinary-interface")
        self.authored.pop()
        (self.root / source).unlink()
        shutil.copyfile(self.root / OBJS / "demo_controllers.cmi", self.root / "unreviewed.cmi")
        self.check("visible-cmi")

    def test_cmt_membership_and_header(self):
        self.check()
        self.check("cmt-membership", omit="demo_controllers__App.cmt")
        self.extra.append(str(OBJS / "extra.cmt"))
        self.check("cmt-membership")
        self.extra.clear()
        app = self.root / ORD / "app.ml"
        original = app.read_bytes()
        app.write_bytes(original + b"\n")
        self.check("source-digest")
        app.write_bytes(original)
        shutil.copy(self.root / OBJS / "demo_controllers.cmt", self.root / OBJS / "demo_controllers__App.cmt")
        self.check("cmt-unit")

    def wrapper(self, text):
        (self.root / WRAPPER).write_text(text)
        self.compile(WRAPPER, "demo_controllers", ["-no-alias-deps"], wrapper=True)

    def test_missing_hidden_owner(self):
        self.compile(ORD / "app.ml", "demo_controllers__App", ["-open", "Demo_controllers"], hidden_owner=False)
        self.check("hidden-owner")

    def test_library_cmis_match_the_rule(self):
        directory = self.root / self.inventory["direct_cmi_dirs"][1]
        extra = directory / "extra.cmi"
        shutil.copyfile(directory / "framework_http.cmi", extra)
        self.check("library-cmi-membership")
        extra.unlink()
        shutil.copyfile(directory / "framework_http.cmi", directory / "framework_http__Http.cmi")
        self.check("library-cmi")

    def test_self_cmi_and_strict_source_interfaces(self):
        orphan = self.root / OBJS / "orphan.cmi"
        shutil.copyfile(self.root / OBJS / "demo_controllers.cmi", orphan)
        self.check("cmi-membership")
        orphan.unlink()
        interface = ORD / "app.mli"
        self.authored.append(str(interface))
        (self.root / interface).write_text("val report : Framework_http.Http.response\n")
        self.compile_app_pair()
        self.check()
        # The alias is deferred by Dune. Independent source verification must resolve it.
        (self.root / interface).write_text("module Hidden = Framework_http_internal\n"
                                           "val report : Hidden.Reply.t\n")
        (self.root / ORD / "app.ml").write_text('module Hidden = Framework_http_internal\n'
                                               'let report = Framework_http.Http.text "fixture"\n')
        self.compile_app_pair()
        self.check("ordinary-typecheck", diagnostic_path=interface)
        self.authored.remove(str(interface))
        self.inventory["generated_ordinary"] = [{"output": str(interface), "stanza": str(ORD / "dune")}]
        (self.root / LAYOUT).write_text(json.dumps(self.inventory))
        self.check("ordinary-typecheck", diagnostic_path=interface)
        (self.root / interface).write_text("val report : Framework_http.Http.response\n")
        (self.root / ORD / "app.ml").write_text('let report = Framework_http.Http.text "fixture"\n')
        self.compile_app_pair()
        self.check()

    def compile_app_pair(self):
        for name in ["app.mli", "app.ml"]:
            self.compile(ORD / name, "demo_controllers__App",
                         ["-no-alias-deps", "-open", "Demo_controllers"])

    def test_interface_evidence(self):
        src = ORD / "app.mli"
        impl = ORD / "app.ml"
        artifact = OBJS / "demo_controllers__App.cmti"
        unit = "demo_controllers__App"
        for source in [src, impl]:
            (self.root / source).write_text("type t = int\n")
        self.authored.append(str(src))
        self.compile_app_pair()
        self.check()
        self.check("cmti-membership", omit=artifact.name, diagnostic_path=artifact)
        for extra in [artifact, OBJS / "extra.cmti", OBJS / "demo_controllers.cmti"]:
            self.extra_cmti = [extra]
            self.check("cmti-membership", diagnostic_path=extra)
        self.extra_cmti.clear()
        target = self.root / artifact
        target.write_bytes(b"invalid")
        self.check("cmti-header", diagnostic_path=artifact)
        self.compile(src, "demo_controllers__Other")
        (self.root / OBJS / "demo_controllers__Other.cmti").replace(target)
        (self.root / OBJS / "demo_controllers__Other.cmi").unlink()
        self.check("cmti-unit", diagnostic_path=artifact)
        alternate = Path("same-source.mli")
        shutil.copy(self.root / src, self.root / alternate)
        self.compile(alternate, unit)
        self.check("cmti-source", diagnostic_path=artifact)
        # Relative source identity and bytes agree in this second compiler root.
        other_root = self.root / "other"
        for directory in [OBJS, ORD]:
            (other_root / directory).mkdir(parents=True, exist_ok=True)
        shutil.copy(self.root / src, other_root / src)
        self.compile(src, unit, cwd=other_root)
        shutil.copy(other_root / artifact, target)
        self.check("cmti-builddir", diagnostic_path=artifact)
        self.compile_app_pair()
        (self.root / src).write_text("type t = int\n\n")
        self.check("source-digest", diagnostic_path=src)
        # Give -impl the very same .mli path and bytes; only the annotation kind differs.
        self.compile(src, unit, mode="-impl")
        shutil.copy(self.root / artifact.with_suffix(".cmt"), target)
        self.compile(impl, unit)
        self.check("cmti-interface", diagnostic_path=artifact)
        self.compile_app_pair()
        self.compile(src, unit, ["-I", "other"])
        self.check("visible-cmi", diagnostic_path=artifact)
        self.compile(src, unit, hidden_owner=False)
        self.check("hidden-owner", diagnostic_path=artifact)
        target.unlink()
        (self.root / src).write_text("type t = int\nval bad : missing_type\n")
        self.compile(src, unit, should_compile=False)
        if target.exists():
            self.check("cmti-interface", diagnostic_path=artifact)

    def test_empty_wrapper(self):
        # The approved layout may contain no ordinary sources in a checker fixture.
        app = ORD / "app.ml"
        self.authored.remove(str(app))
        (self.root / app).unlink()
        for suffix in [".cmi", ".cmt", ".cmo"]:
            (self.root / OBJS / ("demo_controllers__App" + suffix)).unlink()
        self.wrapper("")
        self.check()

    def test_wrapper(self):
        for text in ["module Renamed = Demo_controllers__App", "module App = Stdlib",
                     "module App = Demo_controllers__App\nlet extra = 1",
                     "module App = Demo_controllers__App\nmodule Extra = Stdlib"]:
            self.wrapper(text)
            self.check("wrapper-shape")
        other = ORD / "another.ml-gen"
        shutil.copy(self.root / WRAPPER, self.root / other)
        self.compile(other, "demo_controllers", ["-no-alias-deps"], wrapper=True)
        self.check("cmt-source")

    def test_ordinary_and_generated_helper(self):
        helper = ORD / "helper.ml"
        path = self.root / helper
        path.write_text("module Text = String\nlet size = Text.length\n")
        self.compile(helper, "demo_controllers__Helper")
        self.wrapper("module App = Demo_controllers__App\nmodule Helper = Demo_controllers__Helper")
        self.compile(ORD / "app.ml", "demo_controllers__App", ["-open", "Demo_controllers"])
        self.authored.append(str(helper))
        self.check()
        path.write_text("let forwarded () = Sys.word_size\n")
        self.compile(helper, "demo_controllers__Helper")
        self.check("restricted-module")
        self.authored.pop()
        self.check("generated-membership")
        stanza = self.root / ORD / "dune"
        stanza.write_text(stanza.read_text() + '\n(rule (target helper.ml) (action (echo "let value = 1")))\n')
        self.inventory["configuration"][str(ORD / "dune")] = hashlib.sha256(stanza.read_bytes()).hexdigest()
        self.inventory["generated_ordinary"] = [{"output": str(helper), "stanza": str(ORD / "dune")}]
        (self.root / LAYOUT).write_text(json.dumps(self.inventory))
        self.check("restricted-module")
        path.write_text("let value = 1\n")
        self.compile(helper, "demo_controllers__Helper")
        self.check()
        owner = subprocess.check_output(["ocamlfind", "query", "eio"], text=True).strip()
        self.compile(helper, "demo_controllers__Helper", ["-I", owner])
        self.check("visible-cmi")

if __name__ == "__main__":
    unittest.main()
