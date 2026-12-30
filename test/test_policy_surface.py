"""Approved-facade surface sweep (policy-02 Decision 6, Stress Test Amendment 7).

The policy checker's declaration-UID fallback cannot see a restricted
declaration that a facade re-exports from a nested scope, a class alias or an
``inherit`` wrapper (the class gets a fresh UID). Ordinary code may name the
approved facades directly, so this test sweeps their compiled surface with
``policy_surface.exe`` (test/policy_surface.ml, compiler-libs):

- every exported value, type (constructors and labels included), extension,
  module, module type, class and class type, reached through module aliases,
  must not have a declaration UID in a restricted unit (the checker's own
  ``Policy.restricted_reference`` table), and none outside a private adapter
  may share a UID with an item inside one;
- module aliases and module-type paths must not name a restricted unit or a
  private adapter;
- every exported class and class type is walked through its ``Cty_constr``
  chain, so a class alias of a restricted class, also through a bridge class
  alias, is a violation; the facade units' typed trees are scanned for class
  references, so ``inherit`` wrappers of restricted classes are violations;
- a type equation whose head names a restricted unit is a violation unless it
  is in ``EQUATION_ALLOWLIST`` below; an unused allowlist entry fails too;
- class, class-type, module-type and type-equation targets are also matched
  by declaration UID against the private adapters (local paths in the
  adapter's own unit), and the typed tree of every unrestricted unit outside
  the facade that owns a reachable class is scanned for class references.

Arguments: the helper executable, then the approved facade CMIs.
"""
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

HELPER = str(pathlib.Path(sys.argv[1]).resolve())
FACADES = [str(pathlib.Path(value).resolve()) for value in sys.argv[2:]]
sys.argv[1:] = []

APPROVED = {"framework_core.cmi", "framework_view.cmi", "framework_http.cmi"}

# Reviewed type equations from an approved facade to a restricted unit. Each
# re-declares the type in the facade (fresh declaration UID, constructors and
# labels included), so ordinary code gains a type identity, not a value or a
# module: it still cannot name the restricted unit, and every value of these
# types is created and consumed only through the facade's own functions.
# Entries: (facade type, equation target, reason).
EQUATION_ALLOWLIST = [
    ("Framework_http.Http.endpoint", "Framework_http_internal.Contract.endpoint",
     "route declaration abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.numeric_endpoint", "Framework_http_internal.Contract.numeric_endpoint",
     "numeric route declaration abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.slug_endpoint", "Framework_http_internal.Contract.slug_endpoint",
     "slug route declaration abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.route", "Framework_http_internal.Contract.route",
     "bound route abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.t", "Framework_http_internal.Contract.t",
     "route table abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.response", "Framework_http_internal.Reply.t",
     "opaque prepared response abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.request_service", "Framework_http_internal.Scope.service",
     "request-scoped service handle abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions (call_request checks the live handler)"),
    ("Framework_http.Http.Numeric_id.t", "Framework_http_internal.Declaration.Numeric_id.t",
     "validated positive int64 abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.Slug.t", "Framework_http_internal.Declaration.Slug.t",
     "validated slug segment abstract in the restricted unit, so the equation exposes no representation; values exist only through Framework_http functions"),
    ("Framework_http.Http.request_service_error", "Framework_http_internal.Scope.service_error",
     "plain data variant (Closed) re-declared in the facade with its own constructor UID"),
    ("Framework_http.Http.rate_key", "Framework_http_internal.Declaration.rate_key",
     "plain data variant re-declared in the facade with its own constructor UIDs"),
    ("Framework_http.Http.integer_parameter", "Framework_http_internal.Declaration.integer_parameter",
     "private int record (read-only fields) re-declared in the facade"),
    ("Framework_http.Http.numbered_query", "Framework_http_internal.Declaration.numbered_query",
     "private record of integer_parameter (read-only) re-declared in the facade"),
    ("Framework_http.Http.rate_limit", "Framework_http_internal.Declaration.rate_limit",
     "private data record (read-only) re-declared in the facade"),
]


def allowance(display, target):
    return f"{display}={target}"


def sweep(*cmis, allow=()):
    arguments = [item for display, target in allow for item in ["--allow-equation", allowance(display, target)]]
    return subprocess.run([HELPER, *arguments, *cmis], capture_output=True, text=True)


FLAG_ENGINE = ("flag_engine.ml",
               'let secret () = "s"\n'
               "type t = int\n"
               "module type S = sig val run : unit -> unit end\n"
               "class conn = object method exec (s : string) = s end\n"
               "class type ct = object method exec : string -> string end\n")


def compile_facade(directory, sources, unit="facade"):
    """Compile support units and the facade with -bin-annot, as Dune does."""
    root = pathlib.Path(directory)
    names = []
    for filename, text in sources:
        (root / filename).write_text(text)
        names.append(filename)
    compiled = subprocess.run(["ocamlfind", "ocamlc", "-I", directory, "-bin-annot", "-c", *names],
                              cwd=directory, capture_output=True, text=True)
    if compiled.returncode != 0:
        raise AssertionError(f"fixture failed to compile:\n{compiled.stderr}")
    return str(root / (unit + ".cmi"))


def compile_with(directory, include, sources):
    """Compile sources in DIRECTORY with -I INCLUDE (relative or absolute)."""
    names = []
    for filename, text in sources:
        (pathlib.Path(directory) / filename).write_text(text)
        names.append(filename)
    compiled = subprocess.run(["ocamlfind", "ocamlc", "-I", include, "-bin-annot", "-c", *names],
                              cwd=directory, capture_output=True, text=True)
    if compiled.returncode != 0:
        raise AssertionError(f"fixture failed to compile:\n{compiled.stderr}")


STALE_BRIDGE = ("bridge.ml", "class mid = object inherit Flag_engine.conn end\n")
HARMLESS_BRIDGE = ("bridge.ml", "class mid = object method exec (s : string) = s end\n")
STALE_FACADE = ("facade.ml", "class wrap = object inherit Bridge.mid end\n")


# (name, sources, facade unit, expected "rule: path" line)
NEGATIVE = [
    ("value-reexport-nested-include",
     [FLAG_ENGINE, ("facade.ml", "module Nested = struct include Flag_engine end\n")],
     "facade", "declaration-uid: Facade.Nested.secret"),
    ("value-reexport-include",
     [FLAG_ENGINE, ("facade.ml", "include Flag_engine\n")],
     "facade", "declaration-uid: Facade.secret"),
    ("value-reexport-through-bridge",
     [FLAG_ENGINE, ("bridge.ml", "module Inner = struct include Flag_engine end\n"),
      ("facade.ml", "module Nested = Bridge.Inner\n")],
     "facade", "declaration-uid: Facade.Nested.secret"),
    ("module-alias",
     [FLAG_ENGINE, ("facade.ml", "module Engine = Flag_engine\n")],
     "facade", "module-alias: Facade.Engine"),
    ("module-type-path",
     [FLAG_ENGINE, ("facade.ml", "module type S = Flag_engine.S\n")],
     "facade", "module-type: Facade.S"),
    ("stdlib-restricted-value-reexport",
     [("facade.ml", "module Errors = struct include Printexc end\n")],
     "facade", "declaration-uid: Facade.Errors.catch"),
    ("class-alias",
     [FLAG_ENGINE, ("facade.ml", "class alias = Flag_engine.conn\n")],
     "facade", "class-path: Facade.alias"),
    ("class-alias-through-bridge-class",
     [FLAG_ENGINE, ("bridge.ml", "class conn = Flag_engine.conn\n"),
      ("facade.ml", "class alias = Bridge.conn\n")],
     "facade", "class-path: Facade.alias"),
    # The interface hides the alias; the typed tree's reference to the bridge
    # class is walked down its abbreviation chain.
    ("class-alias-through-bridge-behind-interface",
     [FLAG_ENGINE, ("bridge.ml", "class conn = Flag_engine.conn\n"),
      ("facade.mli", "class alias : object method exec : string -> string end\n"),
      ("facade.ml", "class alias = Bridge.conn\n")],
     "facade", "class-reference: facade.ml:1"),
    ("class-type-alias",
     [FLAG_ENGINE, ("facade.ml", "class type alias = Flag_engine.ct\n")],
     "facade", "class-path: Facade.alias"),
    ("inherit-wrapper",
     [FLAG_ENGINE, ("facade.ml", "class wrap = object inherit Flag_engine.conn method extra = 1 end\n")],
     "facade", "class-reference: facade.ml:1"),
    ("inherit-wrapper-behind-interface",
     [FLAG_ENGINE,
      ("facade.mli", "class wrap : object method exec : string -> string end\n"),
      ("facade.ml", "class wrap = object inherit Flag_engine.conn end\n")],
     "facade", "class-reference: facade.ml:1"),
    ("class-type-inherit-wrapper",
     [FLAG_ENGINE, ("facade.ml", "class type wrap = object inherit Flag_engine.ct method extra : int end\n")],
     "facade", "class-reference: facade.ml:1"),
    ("type-equation-not-allowlisted",
     [FLAG_ENGINE, ("facade.ml", "type t = Flag_engine.t\n")],
     "facade", "type-equation: Facade.t"),
    # A private adapter's members re-exported outside it share its UIDs.
    ("adapter-alias",
     [("framework_core.ml",
       "module Trace_id = struct module Adapter = struct let mint () = 1 end end\n"
       "module Leak = Trace_id.Adapter\n")],
     "framework_core", "adapter-uid: Framework_core.Leak.mint"),
    ("adapter-include",
     [("framework_core.ml",
       "module Scoped_log = struct module Adapter = struct let bind () = 1 end end\n"
       "include Scoped_log.Adapter\n")],
     "framework_core", "adapter-uid: Framework_core.bind"),
    # References to a private adapter written as local paths in the
    # adapter's own unit are matched by the target's declaration UID.
    ("adapter-local-class-alias",
     [("framework_core.ml",
       "module Trace_id = struct module Adapter = struct class c = object method m = 1 end end end\n"
       "class leak = Trace_id.Adapter.c\n")],
     "framework_core", "class-path: Framework_core.leak"),
    ("adapter-local-inherit",
     [("framework_core.ml",
       "module Trace_id = struct module Adapter = struct class c = object method m = 1 end end end\n"
       "class leak = object inherit Trace_id.Adapter.c method extra = 1 end\n")],
     "framework_core", "class-reference: framework_core.ml:2"),
    ("adapter-local-type-equation",
     [("framework_core.ml",
       "module Trace_id = struct module Adapter = struct type t = A | B let mint () = A end end\n"
       "type leak = Trace_id.Adapter.t\n")],
     "framework_core", "type-equation: Framework_core.leak"),
    ("adapter-local-module-type",
     [("framework_core.ml",
       "module Scoped_log = struct module Adapter = struct module type S = sig val bind : unit -> int end end end\n"
       "module type Leak = Scoped_log.Adapter.S\n")],
     "framework_core", "module-type: Framework_core.Leak"),
    ("adapter-local-functor-parameter",
     [("framework_core.ml",
       "module Scoped_log = struct module Adapter = struct module type S = sig val bind : unit -> int end end end\n"
       "module Make (X : Scoped_log.Adapter.S) = struct let run = X.bind end\n")],
     "framework_core", "module-type: Framework_core.Make(_)"),
    # A class of an unswept, unrestricted dependency whose class type is a
    # plain signature (the inherit leaves no abbreviation): the owner unit's
    # typed tree is scanned too.
    ("class-alias-of-dependency-inherit",
     [FLAG_ENGINE, ("dep.ml", "class c = object inherit Flag_engine.conn end\n"),
      ("facade.ml", "class alias = Dep.c\n")],
     "facade", "class-reference: dep.ml:1"),
    ("inherit-of-dependency-inherit",
     [FLAG_ENGINE, ("dep.ml", "class c = object inherit Flag_engine.conn end\n"),
      ("facade.ml", "class wrap = object inherit Dep.c method extra = 1 end\n")],
     "facade", "class-reference: dep.ml:1"),
    ("module-alias-of-dependency-inherit",
     [FLAG_ENGINE, ("dep.ml", "class c = object inherit Flag_engine.conn end\n"),
      ("facade.ml", "module D = Dep\n")],
     "facade", "class-reference: dep.ml:1"),
]

POSITIVE = [
    ("own-declarations",
     [("facade.ml",
       "type t = int list\n"
       "type r = { name : string }\n"
       "let make () = [1]\n"
       "module Nested = struct include Stdlib.List end\n"
       "class base = object method name = \"b\" end\n"
       "class alias = base\n"
       "class wrap = object inherit base method extra = 1 end\n"
       "class type ct = object method name : string end\n"
       "class type ct_alias = ct\n"
       "module type S = sig val run : unit -> unit end\n")],
     "facade"),
    # The checker's private adapters stay inside their reviewed location.
    ("adapter-in-place",
     [("framework_core.ml",
       "module Trace_id = struct type t = int module Adapter = struct let mint () = 1 end end\n")],
     "framework_core"),
    # Local class, type and module-type references outside any adapter, and
    # a dependency class without a restricted reference, stay accepted.
    ("adapter-unit-local-references",
     [("framework_core.ml",
       "module Trace_id = struct\n"
       "  type t = int\n"
       "  class c = object method m = 1 end\n"
       "  module type S = sig val run : unit -> unit end\n"
       "  module Adapter = struct\n"
       "    class inner = object inherit c end type u = t\n"
       "    class a = object method x = 1 end class b = object inherit a end class d = a\n"
       "    type v = u module type T = sig val x : int end module F (X : T) = struct end\n"
       "  end\n"
       "end\n"
       "class alias = Trace_id.c\n"
       "class wrap = object inherit Trace_id.c end\n"
       "type local = Trace_id.t\n"
       "module type Local = Trace_id.S\n")],
     "framework_core"),
    ("dependency-class",
     [("dep.ml", "class c = object method m = 1 end\nclass d = object inherit c end\n"),
      ("facade.ml", "class alias = Dep.d\nclass wrap = object inherit Dep.c end\nmodule D = Dep\n")],
     "facade"),
]


class FacadeSurface(unittest.TestCase):
    def test_arguments_are_the_approved_facades(self):
        self.assertEqual({pathlib.Path(path).name for path in FACADES}, APPROVED)

    def test_approved_facades_have_no_restricted_declarations(self):
        result = sweep(*FACADES, allow=[(display, target) for display, target, _ in EQUATION_ALLOWLIST])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.splitlines()[-1:], ["ok"], result.stdout + result.stderr)
        allowed = sorted(line for line in result.stdout.splitlines() if line.startswith("allowed-equation: "))
        self.assertEqual(allowed, sorted(f"allowed-equation: {display}: {target}"
                                         for display, target, _ in EQUATION_ALLOWLIST), result.stdout)

    def test_allowlist_entries_are_documented(self):
        for display, target, reason in EQUATION_ALLOWLIST:
            self.assertTrue(display and target and len(reason) > 20, (display, target, reason))

    def test_unused_allowance_is_refused(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            cmi = compile_facade(directory, [FLAG_ENGINE, ("facade.ml", "type t = Flag_engine.t\n")])
            allowed = sweep(cmi, allow=[("Facade.t", "Flag_engine.t")])
            self.assertEqual(allowed.returncode, 0, allowed.stdout + allowed.stderr)
            self.assertIn("allowed-equation: Facade.t: Flag_engine.t", allowed.stdout.splitlines())
            unused = sweep(cmi, allow=[("Facade.t", "Flag_engine.t"), ("Facade.u", "Flag_engine.t")])
            self.assertEqual(unused.returncode, 1, unused.stdout + unused.stderr)
            self.assertIn("unused-allowance: Facade.u=Flag_engine.t", unused.stdout.splitlines())

    def test_unreadable_facade_fails_closed(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            missing = str(pathlib.Path(directory) / "facade.cmi")
            result = sweep(missing)
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    # Stale or mismatched artifacts: a scanned typed tree must belong to the
    # interface the facade was compiled against, and the load path must be
    # recovered from the artifact's own location, never the recorded build
    # directory. Each fixture hides an inherit of a restricted class in a
    # bridge (or the facade) whose typed tree is replaced by a harmless one.
    def _stale_copy(self, include):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            first, second = pathlib.Path(directory) / "a", pathlib.Path(directory) / "b"
            first.mkdir()
            include = "." if include == "relative" else str(first)
            compile_with(first, include, [FLAG_ENGINE, STALE_BRIDGE, STALE_FACADE])
            shutil.copytree(first, second)
            (second / "bridge.cmt").unlink()
            compile_with(first, include, [HARMLESS_BRIDGE])
            result = sweep(str(second / "facade.cmi"))
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("Bridge", result.stderr, result.stdout + result.stderr)

    def test_stale_copy_relative_load_path_fails_closed(self):
        self._stale_copy("relative")

    def test_stale_copy_absolute_load_path_fails_closed(self):
        self._stale_copy("absolute")

    def test_class_owner_digest_mismatch_fails_closed(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            root = pathlib.Path(directory)
            compile_with(root, ".", [FLAG_ENGINE, STALE_BRIDGE, STALE_FACADE])
            compiled = (root / "bridge.cmi").read_bytes()
            compile_with(root, ".", [HARMLESS_BRIDGE])
            (root / "bridge.cmi").write_bytes(compiled)
            result = sweep(str(root / "facade.cmi"))
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("Bridge", result.stderr, result.stdout + result.stderr)

    def test_facade_member_digest_mismatch_fails_closed(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            root = pathlib.Path(directory)
            compile_with(root, ".", [FLAG_ENGINE,
                                     ("facade.ml", "class wrap = object inherit Flag_engine.conn end\n")])
            compiled = (root / "facade.cmi").read_bytes()
            compile_with(root, ".", [("facade.ml", "class wrap = object method exec (s : string) = s ^ \"\" end\n")])
            (root / "facade.cmi").write_bytes(compiled)
            result = sweep(str(root / "facade.cmi"))
            self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
            self.assertIn("Facade", result.stderr, result.stdout + result.stderr)


def _negative(name, sources, unit, expected):
    def test(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            result = sweep(compile_facade(directory, sources, unit))
            self.assertEqual(result.returncode, 1, f"{name}: expected {expected}:\n{result.stdout}{result.stderr}")
            lines = result.stdout.splitlines()
            self.assertTrue(any(line == expected or line.startswith(expected + ":") for line in lines),
                            f"{name}: expected {expected} in:\n{result.stdout}{result.stderr}")
    return test


def _positive(name, sources, unit):
    def test(self):
        with tempfile.TemporaryDirectory(prefix="framework-policy-surface-") as directory:
            result = sweep(compile_facade(directory, sources, unit))
            self.assertEqual(result.returncode, 0, f"{name}: positive control refused:\n{result.stdout}{result.stderr}")
    return test


_seen = set()
for _name, _sources, _unit, _expected in NEGATIVE:
    assert _name not in _seen, _name
    _seen.add(_name)
    setattr(FacadeSurface, "test_negative_" + _name.replace("-", "_"), _negative(_name, _sources, _unit, _expected))
for _name, _sources, _unit in POSITIVE:
    assert _name not in _seen, _name
    _seen.add(_name)
    setattr(FacadeSurface, "test_positive_" + _name.replace("-", "_"), _positive(_name, _sources, _unit))


if __name__ == "__main__":
    unittest.main(verbosity=1)
