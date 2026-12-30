"""Ordinary code cannot name the privileged audit store or command composition in either compiler gate."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, audit, store, command, demo_command, scheduler_command, cmdliner = [
    Path(arg).resolve() for arg in sys.argv[1:]]

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile(text, exposed):
        source.write_text(text)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for path in (audit, store, command):
            args += ["-I" if exposed else "-H", path.parent]
        return subprocess.run([*args, "-c", source.name], cwd=directory, capture_output=True, text=True)

    cases = [("Framework_audit_postgres", value) for value in
             ("append", "read", "verify", "writer", "reader", "provision", "writer_binding")]
    # The shared gate, seed custody and install composition (framework-audit.command).
    cases += [("Framework_audit_command", value) for value in ("gate", "install", "key_init", "eval", "scope")]
    for unit, value in cases:
        text = f"module Store = {unit}\nlet exposed = Store.{value}\n"
        hidden = compile(text, exposed=False)
        assert hidden.returncode and f"Unbound module {unit}" in hidden.stderr, hidden.stderr
        visible = compile(text, exposed=True)
        assert visible.returncode == 0, visible.stderr
        denied = subprocess.run([checker, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert denied.returncode and "restricted-module" in denied.stderr, (unit, denied.stderr)
        assert unit in denied.stderr, denied.stderr
        # A reviewer cannot approve the unit as an ordinary root: it is a restricted unit.
        approved = subprocess.run([checker, "--allow-root", unit, source.with_suffix(".cmt")],
                                  capture_output=True, text=True)
        assert approved.returncode == 2 and approved.stderr.startswith("Usage:"), approved.stderr
        # Control: an unrestricted root is accepted as an option and does not lift the denial.
        control = subprocess.run([checker, "--allow-root", "Fmt", source.with_suffix(".cmt")],
                                 capture_output=True, text=True)
        assert control.returncode not in (0, 2) and "restricted-module" in control.stderr, control.stderr
        assert not control.stderr.startswith("Usage:"), control.stderr
    # A deferred alias is refused as well.
    for unit in ("Framework_audit_postgres", "Framework_audit_command"):
        visible = compile(f"module Store = {unit}\n", exposed=True)
        assert visible.returncode == 0, visible.stderr
        denied = subprocess.run([checker, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert denied.returncode and "restricted-module" in denied.stderr, (unit, denied.stderr)

    # The demo and framework-scheduler registry (Cli_command, compiled into
    # each) builds a write's audit scope only from its own selector and its own
    # --force and --pretend terms: no scope can be built from booleans or
    # named, and no environment is exposed to build one from.
    def registry(text):
        source.write_text(text)
        args = ["ocamlc", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for path in (demo_command, scheduler_command, cmdliner, audit):
            args += ["-I", path.parent]
        return subprocess.run([*args, "-c", source.name], cwd=directory, capture_output=True, text=True)

    for unit in ("Demo_cli.Cli_command", "Dune__exe__Cli_command"):
        control = registry(f"let control = {unit}.make_write\n")
        assert control.returncode == 0, (unit, control.stderr)
        for value in ("scope ~mutation:true ~production:true", "scope ~mutation:false ~production:false",
                      "audited", "Production"):
            forged = registry(f"let forged = {unit}.{value}\n")
            name = value.split()[0]
            unbound = "constructor" if name[0].isupper() else "value"
            assert forged.returncode and f"Unbound {unbound} {unit}.{name}" in forged.stderr, (
                unit, value, forged.returncode, forged.stderr)
print("Hidden and compiler-policy gates reject ordinary access to the audit store and command composition;"
      " the demo and scheduler registries expose no audit scope to build from booleans.")
