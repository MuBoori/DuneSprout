"""Ordinary code cannot name a test double or its parts: not unlinked, not exposed, not through an alias or a functor.

    test_policy.py CHECKER CORE OUTBOUND PROCESS SCRIPTED OUTBOUND_FAKE PROCESS_FAKE OTHER...

Each argument after the checker is a compiled interface. Every text below compiles when the interfaces are visible,
so what refuses it is the policy and not a broken build. The same application code on the facades is accepted.

One way is open, and is known: a module that a reviewer approved with --allow-root is trusted, so it can hand on a value
of a double under a name of its own. The review of that module is the control. The last case shows it."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, core, outbound, process, scripted, outbound_fake, process_fake, *others = [
    Path(arg).resolve() for arg in sys.argv[1:]]
SCRIPTED = [
    "let exposed () = Framework_scripted.Clock.create ()",
    "let exposed = Framework_scripted.Process.number",
    "module Double = Framework_scripted.Process",
    "module type S = module type of Framework_scripted.Clock",
    "module F (X : module type of Framework_scripted.Process) = struct let exposed = X.manager end\n"
    "module Applied = F (Framework_scripted.Process)",
    "type kept = Framework_scripted.Process.t",
]
# MODULE is the double, VALUE and TYPE are its own. A functor or a packed module may keep the name out of
# every use: then only the application or the packing holds it.
FORMS = {
    "a value": "let exposed = MODULE.VALUE",
    "a type": "type kept = MODULE.TYPE",
    "an alias": "module Double = MODULE\nlet exposed = Double.VALUE",
    "an alias alone": "module Double = MODULE",
    "an alias of an alias": "module Inner = struct module Double = MODULE end\nlet exposed = Inner.Double.VALUE",
    "a local alias": "let exposed () = let module Double = MODULE in ignore Double.VALUE",
    "open": "open MODULE\nlet exposed = VALUE",
    "a local open": "let exposed () = MODULE.(ignore VALUE)",
    "include": "include MODULE",
    "its signature": "module type S = module type of MODULE",
    "a functor over its signature": "module F (X : module type of MODULE) = struct let exposed = X.VALUE end\n"
                                    "module Applied = F (MODULE)",
    "a functor that does not name it": "module F (X : sig type TYPE end) = struct type kept = X.TYPE end\n"
                                       "module Applied = F (MODULE)",
    "a functor and an alias": "module F (X : sig type TYPE end) = struct type kept = X.TYPE end\n"
                              "module Double = MODULE\nmodule Applied = F (Double)",
    "a packed module": "module type S = sig type TYPE end\nlet packed = (module MODULE : S)",
}
DOUBLES = {"Framework_scripted": ("Process.manager", "Process.t"),
           "Framework_outbound_fake": ("with_client", "client"), "Framework_process_fake": ("with_runner", "runner")}
CONSTRUCTORS = {"Framework_outbound_fake": "Connect_fails", "Framework_process_fake": "Start_fails"}
# What an application does with the clients that a double also gives.
APPLICATION = '''
let fetch (client : Framework_outbound.client) endpoint request =
  match Framework_outbound.call client Framework_outbound.Scope.ambient endpoint request with
  | Ok response -> response.Framework_outbound.Response.body
  | Error error -> Framework_outbound.Error.code error
let run (runner : Framework_process.runner) invocation =
  match Framework_process.run runner Framework_process.Scope.ambient invocation with
  | Ok result -> result.Framework_process.stdout
  | Error error -> Framework_process.Error.code error
'''
FACADES = ("--allow-root", "Framework_outbound", "--allow-root", "Framework_process")

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile(text, exposed, name="ordinary"):
        path = Path(directory) / f"{name}.ml"
        path.write_text(text + "\n")
        flag = "-I" if exposed else "-H"
        paths = [word for path in [scripted, outbound_fake, process_fake, *others] for word in (flag, path.parent)]
        visible = [word for path in (core, outbound, process) for word in ("-I", path.parent)]
        return subprocess.run(["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74",
                               *visible, *paths, *(("-I", directory) if name != "bridge" and exposed else ()),
                               "-c", path.name], cwd=directory, capture_output=True, text=True)

    def check(*roots):
        return subprocess.run([checker, *roots, source.with_suffix(".cmt")], capture_output=True, text=True)

    def refused(text, module, *roots):
        denied = check(*roots)
        assert denied.returncode == 1 and any(f"restricted-module: {name}" in denied.stderr
                                              for name in (module, "Bridge.Double")), (text, denied.stderr)

    # Positive controls: the facades stay usable, by the core package alone and by code that takes a client or runner.
    for text, roots in (("let decode = Framework_core.Validation.string ~min_length:1 ~max_length:4", ()),
                        (APPLICATION, FACADES)):
        for exposed in (False, True):
            allowed = compile(text, exposed)
            assert allowed.returncode == 0, allowed.stderr
            accepted = check(*roots)
            assert accepted.returncode == 0, accepted.stderr

    texts = [("Framework_scripted", text) for text in SCRIPTED]
    for module, (value, kind) in DOUBLES.items():
        for form in FORMS.values():
            if "sig type TYPE end" in form and "." in kind:
                inner, name = kind.split(".")
                form = form.replace("sig type TYPE end", f"sig module {inner} : sig type {name} end end")
            texts.append((module, form.replace("MODULE", module).replace("VALUE", value).replace("TYPE", kind)))
    for module, text in texts:
        hidden = compile(text, exposed=False)
        assert hidden.returncode and f"Unbound module {module}" in hidden.stderr, (text, hidden.stderr)
        visible = compile(text, exposed=True)
        assert visible.returncode == 0, (text, visible.stderr)
        refused(text, module, *FACADES)
        # No flag can approve it.
        approved = check("--allow-root", module)
        assert approved.returncode == 2 and approved.stderr.startswith("Usage:"), (text, approved.stderr)

    # Through a module of another file, also when a reviewer approved that file. The checker follows the alias of a
    # value or type, and knows a constructor by where it was declared.
    bridged = 0
    for module, (value, kind) in DOUBLES.items():
        bridge = compile(f"module Double = {module}", exposed=True, name="bridge")
        assert bridge.returncode == 0, bridge.stderr
        texts_through = [f"let exposed = Bridge.Double.{value}", f"type kept = Bridge.Double.{kind}"]
        if constructor := CONSTRUCTORS.get(module):
            texts_through += [f"let exposed = Bridge.Double.{constructor}",
                              f"let exposed = function Bridge.Double.{constructor} -> true | _ -> false",
                              f"open Bridge.Double\nlet exposed = {constructor}"]
        for text in texts_through:
            visible = compile(text, exposed=True)
            assert visible.returncode == 0, (text, visible.stderr)
            # An approval of the bridge alone; the message may name the double as the text does.
            refused(text, module, "--allow-root", "Bridge")
            bridged += 1
    # The known limit: the approved module names the double and is refused itself, but not the code that uses it.
    for module, (value, _) in DOUBLES.items():
        text = f"let handed = {module}.{value}"
        bridge = compile(text, exposed=True, name="bridge")
        assert bridge.returncode == 0, bridge.stderr
        denied = subprocess.run([checker, Path(directory) / "bridge.cmt"], capture_output=True, text=True)
        assert denied.returncode == 1 and f"restricted-module: {module}" in denied.stderr, denied.stderr
        user = compile("let exposed = Bridge.handed", exposed=True)
        assert user.returncode == 0, user.stderr
        # Without --sibling a module of the same directory counts as one that is checked too; it was just refused.
        alone = check("--sibling", "Ordinary")
        assert alone.returncode == 1 and "unapproved-module: Bridge" in alone.stderr, alone.stderr
        trusted = check("--sibling", "Ordinary", "--allow-root", "Bridge")
        assert trusted.returncode == 0, ("an approved module is no longer trusted: correct the documents", trusted.stderr)
print(f"Ordinary code cannot name a test double or its parts: {len(texts) + bridged} forms are refused, the facades are accepted.")
