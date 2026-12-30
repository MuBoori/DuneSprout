"""Ordinary code names only the process facade, and a call is typed by its program."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, facade, internal, startup, bootstrap, testing, fake, grant, eio, eio_unix, eio_posix, eio_main, unix = [
    Path(arg).resolve() for arg in sys.argv[1:]]
ROOTS = ["--allow-root", "Framework_process"]
PUBLIC = '''
module P = Framework_process
type format = Png | Jpeg
let limits = P.Program.{ max_stdin = 1024; max_stdout = 65536; max_stderr = 1024; cpu_seconds = 5; file_bytes = 0;
                         open_files = 16; address_space = 268435456 }
let timeouts = P.Program.{ idle_ms = 1000; total_ms = 5000 }
let declare name args = P.Program.declare ~name ~args ~environment:["LC_ALL", "C"] ~effect_kind:P.Program.Read_only
    ~limits ~timeouts ~max_concurrent:1 ()
let thumbnail = declare "thumbnail" P.Args.(option "--width" (int ~min:1 ~max:4096) @@ flag "--strip"
    @@ option_pair "-f" (choice [Png, "png"; Jpeg, "jpeg"]) @@ terminator
    @@ positional (text Word ~max_bytes:20) empty)
let version = declare "version" P.Args.(literal "--version" empty)
let registry = match thumbnail, version with
  | Ok a, Ok b -> Result.to_option (P.Registry.make [P.Program.Program a; P.Program.Program b])
  | _ -> None
let call program : P.invocation = P.invoke ~stdin:"image" program 640 true Png "a.png"
let plain program : P.invocation = let invocation = P.invoke program in invocation
let calls = Result.map call thumbnail, Result.map plain version
let shown = P.Error.(code Argument_refused ^ code (Program_disabled Changed) ^ code (Timeout Idle))
let run runner invocation = match P.run runner P.Scope.ambient invocation with
  | Ok { P.exit_status = _; stdout; stderr = _; duration_ms = _; cleanup = P.(Tree_clean | Group_clean) } -> stdout
  | Error error -> P.Error.code error
let told (e : P.run_end) = e.program, e.outcome, e.cleanup
'''
CALL = "\nlet called = match thumbnail with Ok p -> Some (%s : P.invocation) | Error _ -> None"
# (what is wrong, the call, a part of the compiler's message)
MISTYPED = [
    ("text for an int", 'P.invoke p "640" true Png "a"', "has type string but an expression was expected of type int"),
    ("int for a flag", 'P.invoke p 640 1 Png "a"', "has type int but an expression was expected of type bool"),
    ("text for a choice", 'P.invoke p 640 true "png" "a"',
     "has type string but an expression was expected of type format"),
    ("int for text", "P.invoke p 640 true Png 1", "has type int but an expression was expected of type string"),
    ("another order", 'P.invoke p true 640 Png "a"', "should not be a boolean literal, the expected type is int"),
    ("a missing value", "P.invoke p 640 true Png", "has type string -> Framework_process.invocation but"),
    ("no value", "P.invoke p", "has type int -> bool -> format -> string -> Framework_process.invocation but"),
    ("an extra value", 'P.invoke p 640 true Png "a" "b"', "is not compatible with type 'a -> 'b"),
    ("an argv list", 'P.invoke p ["--width=640"; "a"]', "should not be a list literal, the expected type is int"),
    ("an argv array", 'P.invoke p [|"--width=640"|]', "has type 'a array but an expression was expected of type int"),
    ("input that is not text", 'P.invoke ~stdin:["a"] p 640 true Png "a"',
     "should not be a list literal, the expected type is string"),
]
# What would let ordinary code start a program or bypass the typed template.
MISSING = ["exec", "spawn", "command", "shell", "Args.apply", "Args.raw", "Args.valid", "Args.plain", "Args.hide", "Args.shape",
           "Program.shape", "Manifest", "Manifest.registry", "Installation.only_dots",
           "Program.admit", "Program.declaration", "Program.invoked", "Program.invoke", "Registry.programs",
           "Registry.registered", "Runner.with_runner", "Runner.installation", "Installation.admit", "with_runner", "Scope.Privileged",
           "Scope.Privileged.granted", "Scope.admits", "Scope.Granted", "Scope.production",
           "Scope.development", "select", "production", "development", "Frame.encode"]
FORGED = [
    ("a program", 'let _ : (int -> P.invocation) P.Program.t = { declaration = "sh"; args = P.Args.empty }'),
    ("an invocation", 'let _ : P.invocation = { arguments = Some ["-c"]; input = "" }'),
    ("a scope", 'let _ : P.Scope.t = Granted { programs = ["a"]; expires_ms = 0L }'),
    ("a runner", 'let read (r : P.runner) = r.installation'),
    ("a template", 'let _ : (P.invocation, P.invocation) P.Args.t = Literal ("--", P.Args.empty)'),
]
INTERNAL = ["Args.apply", "Args.valid", "Program.admit", "Program.declare", "Program.declaration", "Registry.registered",
            "Registry.programs", "Error.code", "Installation.admit", "Runner.with_runner", "Runner.run", "Runner.installation",
            "Scope.Privileged.granted", "Frame.encode"]
# (restricted module, a value of it, its compiled interface).
RESERVED = [("Framework_process_internal", None, internal), ("Framework_process_grant", "production", grant),
            ("Framework_process_grant", "development", grant), ("Framework_process_grant", "select", grant),
            ("Framework_process_testing", "with_runner", testing),
            ("Framework_process_fake", "with_runner", fake), ("Framework_process_fake", "finish", fake),
            ("Framework_process_fake", "fail", fake), ("Framework_process_fake", "input", fake),
            ("Framework_process_startup", "with_started", startup),
            ("Framework_process_bootstrap", "with_runner", bootstrap)]
# Every function of these libraries that starts a program, or a process that could become one.
LAUNCHERS = [("Eio", f"Process.{value}", eio) for value in ("spawn", "run", "parse_out", "Pi.mgr")] + [
    ("Eio_unix", f"Process.{value}", eio_unix) for value in ("spawn_unix", "Make_mgr")] + [("Eio_unix", "Private.Fork_action.execve", eio_unix)] + [
    ("Eio_posix", "Low_level.Process.spawn", eio_posix), ("Eio_main", "run", eio_main)] + [
    (module, value, unix) for module in ("Unix", "UnixLabels") for value in (
        "fork", "execv", "execve", "execvp", "execvpe", "system", "create_process", "create_process_env",
        "open_process", "open_process_in", "open_process_out", "open_process_full", "open_process_args",
        "open_process_args_in", "open_process_args_out", "open_process_args_full")] + [
    ("Sys", "command", None), ("Stdlib.Sys", "command", None)]

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def ocamlc(name, *arguments):
        return subprocess.run(["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74",
                               *arguments, "-c", name], cwd=directory, capture_output=True, text=True)

    def compile(text, diagnostic=None, extra=(), exposed=False):
        source.write_text(text)
        includes = [flag for path in [facade.parent, *extra] for flag in ("-I", path)]
        result = ocamlc(source.name, *includes, "-I" if exposed else "-H", internal.parent)
        if diagnostic:
            message = " ".join(result.stderr.split())
            assert result.returncode and diagnostic in message, (text, result.stderr)
        else:
            assert result.returncode == 0, result.stderr

    def refused(symbol):
        denied = subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert denied.returncode and "restricted-module" in denied.stderr and symbol in denied.stderr, \
            (symbol, denied.stderr)

    compile(PUBLIC)
    subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], check=True)
    compile(PUBLIC + CALL % 'P.invoke p 640 true Png "a"')
    for _, call, diagnostic in MISTYPED:
        compile(PUBLIC + CALL % call, diagnostic=diagnostic)
    for value in MISSING:
        compile(PUBLIC + f"\nlet _ = P.{value}", diagnostic="Unbound")
    for _, text in FORGED:
        compile(PUBLIC + "\n" + text, diagnostic="Unbound")

    for value in INTERNAL:
        direct = f"let exposed = Framework_process_internal.{value}"
        alias = f"module Owner = Framework_process_internal\nlet exposed = Owner.{value}"
        for text in (direct, alias):
            compile(text, diagnostic="Unbound module Framework_process_internal")
            compile(PUBLIC + "\n" + text, exposed=True)
            refused("Framework_process_internal")

    for module, value, interface in RESERVED:
        # As ROOTS above, but no flag can approve a restricted root.
        allowed = subprocess.run([checker, "--allow-root", module, source.with_suffix(".cmt")],
                                 capture_output=True, text=True)
        assert allowed.returncode and "Usage:" in allowed.stderr, (module, allowed.stderr)
        if module == "Framework_process_internal":
            continue
        directories = (interface.parent, eio.parent, eio_unix.parent)
        for text in (f"let exposed = {module}.{value}", f"module Owner = {module}\nlet exposed = Owner.{value}"):
            compile(PUBLIC + "\n" + text, extra=directories)
            refused(module)

    for module, value, library in LAUNCHERS:
        name, functor = value.rsplit(".", 1)[-1], value.rsplit(".", 1)[-1][0].isupper()
        use = "module Exposed = " if functor else "let exposed = "
        inner = ".".join([module, *value.split(".")[:-1]])
        for text in (f"{use}{module}.{value}", f"module Owner = {module}\n{use}Owner.{value}", f"open {inner}\n{use}{name}"):
            compile(PUBLIC + "\n" + text, extra=(library.parent, eio.parent, eio_unix.parent, unix.parent) if library else ())
            refused(module.removeprefix("Stdlib."))
print("The process facade is allowed; mistyped calls, restricted roots and launchers are refused.")
