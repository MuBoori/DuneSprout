"""The grant issuer is restricted and unlinked from applications; the verifier needs no database.

Every case runs and is reported:
- ordinary code naming Framework_grant_issuer is refused by both compiler gates;
- the verifier (Framework_grant) stays usable by ordinary code;
- the demo, framework-scheduler and generated starters do not link the issuer
  (defined compilation-unit entry symbols of the real executables, with
  framework-grant itself as the positive control; generated starter sources);
- neither the verifier nor the issuer imports a database or driver unit.
"""
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile

(checker, verifier_cmi, issuer_cmi, audit_cmi, verifier_cma, issuer_cma, demo, scheduler, grant_exe,
 generator) = (Path(arg).resolve() for arg in sys.argv[1:])
failures = []


def case(name):
    def register(function):
        try:
            function()
            print(f"PASS {name}", flush=True)
        except Exception as error:  # noqa: BLE001 - every case is reported
            failures.append(name)
            print(f"FAIL {name}: {type(error).__name__}: {str(error)[:800]}", flush=True)
        return function
    return register


ENTRY = re.compile(r"(?:^|\s)_?caml([A-Za-z0-9_]+?)(?:\$entry|__entry|\.entry)$")


def units(path):
    listing = subprocess.check_output(["nm", "-g", path], text=True, timeout=30)
    return {match.group(1) for line in listing.splitlines()
            if not re.search(r"\sU\s", line) if (match := ENTRY.search(line))}


with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile(text, exposed):
        source.write_text(text)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74"]
        for path in (verifier_cmi, issuer_cmi, audit_cmi):
            args += ["-I" if exposed else "-H", path.parent]
        return subprocess.run([*args, "-c", source.name], cwd=directory, capture_output=True, text=True)

    def check(*extra):
        return subprocess.run([checker, *extra, source.with_suffix(".cmt")], capture_output=True, text=True)

    @case("ordinary code naming Framework_grant_issuer is refused")
    def _():
        for value in ("issue", "preview", "key_init", "sign", "key_file_setting"):
            text = f"module Issuer = Framework_grant_issuer\nlet exposed = Issuer.{value}\n"
            hidden = compile(text, exposed=False)
            assert hidden.returncode and "Unbound module Framework_grant_issuer" in hidden.stderr, hidden.stderr
            visible = compile(text, exposed=True)
            assert visible.returncode == 0, visible.stderr
            denied = check()
            assert denied.returncode and "restricted-module" in denied.stderr, (value, denied.stderr)
            assert "Framework_grant_issuer" in denied.stderr, denied.stderr
            approved = check("--allow-root", "Framework_grant_issuer")
            assert approved.returncode == 2 and approved.stderr.startswith("Usage:"), approved.stderr
        visible = compile("module Issuer = Framework_grant_issuer\n", exposed=True)
        assert visible.returncode == 0, visible.stderr
        denied = check()
        assert denied.returncode and "restricted-module" in denied.stderr, denied.stderr

    @case("ordinary code may name the verifier once its root is approved")
    def _():
        text = "let decode = Framework_grant.decode\nlet label = Framework_grant.class_label Framework_grant.Read\n"
        visible = compile(text, exposed=True)
        assert visible.returncode == 0, visible.stderr
        unapproved = check()
        assert unapproved.returncode and "unapproved-module" in unapproved.stderr, unapproved.stderr
        assert "restricted-module" not in unapproved.stderr, unapproved.stderr
        accepted = check("--allow-root", "Framework_grant")
        assert accepted.returncode == 0, accepted.stderr


@case("the demo and framework-scheduler do not link the issuer")
def _():
    issued = units(grant_exe)
    assert "Framework_grant_issuer" in issued, sorted(u for u in issued if u.startswith("Framework_grant"))
    for executable in (demo, scheduler):
        linked = units(executable)
        assert "Framework_audit" in linked, executable  # control: the symbol listing works
        assert not {u for u in linked if u.startswith("Framework_grant_issuer")}, executable


@case("only the demo links the external scope constructors")
def _():
    # U5 (outbound-01) and P8 (outbound-02): the scheduler shares the demo's
    # registry source but not the constructors, nor any module of either package.
    assert {"Framework_outbound_grant", "Framework_process_grant"} <= units(demo)
    assert not {u for u in units(scheduler) if u.startswith(("Framework_outbound", "Framework_process"))}


@case("generated starters do not depend on the issuer")
def _():
    profiles = [[], ["--online-indexes"], ["--authenticated"], ["--authenticated", "--registration", "--recovery"],
                ["--templates", "--online-indexes", "--authenticated", "--registration", "--recovery", "--frontend",
                 "--feature-flags"]]
    with tempfile.TemporaryDirectory() as work:
        for flags in profiles:
            preview = subprocess.check_output([generator, "starter", *flags, "--preview", "--json"], cwd=work,
                                              timeout=60)
            files = json.loads(preview)["data"]["files"]
            assert files, flags
            for entry in files:
                content = entry["content"]
                assert "framework-grant" not in content and "Framework_grant_issuer" not in content, (
                    flags, entry["path"])
                for package in ("framework-outbound", "Framework_outbound", "framework-process", "Framework_process",
                                "framework-core.scripted", "Framework_scripted"):
                    assert package not in content, (flags, entry["path"], package)


@case("the verifier and the issuer import no database or driver unit")
def _():
    for archive in (verifier_cma, issuer_cma):
        info = subprocess.check_output(["ocamlobjinfo", archive], text=True, timeout=30)
        imports = set(re.findall(r"^\t[0-9a-f-]{32}\t([A-Za-z0-9_]+)$", info, re.M))
        assert imports, archive
        database = {u for u in imports if u.startswith(("Framework_db", "Framework_audit_postgres", "Caqti",
                                                       "Postgres", "Framework_pg", "Framework_migrate",
                                                       "Framework_audit_command", "Framework_http"))}
        assert not database, (archive.name, sorted(database))


if failures:
    print(f"{len(failures)} grant policy case(s) failed", flush=True)
    sys.exit(1)
print("Ordinary code cannot name the grant issuer; the demo, scheduler and starters do not link it; "
      "the verifier and issuer import no database unit.")
