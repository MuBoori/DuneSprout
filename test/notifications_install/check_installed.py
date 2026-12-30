"""Install the notification facade independently and compile external OCaml consumers."""
import argparse
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile


HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
NAME = "framework-notifications"
PROJECT = "(lang dune 3.20)\n(implicit_transitive_deps false)\n"
CONSUMER_DUNE = """(env (_ (flags (:standard -w +8+49+74 -warn-error +8+49+74))))
(library
 (name ordinary)
 (modules ordinary)
 (libraries framework-notifications))
(executable
 (name consumer)
 (modules consumer)
 (modes native byte)
 (libraries ordinary))
(executable
 (name issuer)
 (modules issuer)
 (modes native byte)
 (libraries ordinary framework-notifications.internal eio_main))
"""


def run(args, cwd, env, *, diagnostic=None):
    result = subprocess.run(args, cwd=cwd, env=env, capture_output=True, text=True, timeout=240)
    if diagnostic is None and result.returncode == 0:
        return result.stdout
    if diagnostic is not None and result.returncode != 0 and diagnostic in result.stderr:
        return result.stderr
    raise RuntimeError(f"{args} returned {result.returncode}, expected diagnostic {diagnostic!r}\n"
                       f"{result.stdout}{result.stderr}")


def paths(info, label):
    line = next(line for line in info.splitlines() if line.startswith(f"  {label}:"))
    return {Path(p).resolve() for p in line.split()[1:]}


def check_consumer(app, env, checker, facade, owner, build):
    cmt = app / "_build/default/.ordinary.objs/byte/ordinary.cmt"
    # The notifications facade is the reviewed root ordinary code names directly.
    run([checker, "--allow-root", "Framework_notifications", cmt], app, env)
    info = run(["ocamlobjinfo", cmt], app, env)
    visible = paths(info, "Visible")
    assert facade in visible and owner not in visible and owner in paths(info, "Hidden"), info
    for p in visible:
        assert not (p / "notice_capability.cmi").exists(), p
        assert not (p / "framework_crypto_bootstrap.cmi").exists(), p

    # Exercise the installed owner's explicit alias rejection by the application policy.
    # The existing probes also check direct CMI hiding and handle type mismatches.
    run([sys.executable, "-B", ROOT / "test/notifications/test_policy.py", checker,
         facade / "framework_notifications.cmi", owner / "notice_capability.cmi"], app, env)

    # Compile under the ordinary project's actual Dune load path. The diagnostics
    # distinguish the intended boundary from incidental typechecking or link failures.
    ordinary = app / "ordinary.ml"
    for expression, diagnostic in [
        ("module Mint = Notice_capability\nlet mint = Mint.with_inbox", "module Notice_capability"),
        ("let mint = Framework_notifications.with_marker", "Unbound value Framework_notifications.with_marker"),
        ("let start = Framework_crypto_bootstrap.with_runtime", "Unbound module Framework_crypto_bootstrap"),
        ("let account = Account_bootstrap.with_live", "Unbound module Account_bootstrap"),
        ("let worker = Notice_effects.bindings", "Unbound module Notice_effects"),
        ("let forge : N.request_id = String.make 32 'a'", "request_id"),
        ("let mix inbox (key : N.request_id) = N.get inbox key", "N.id"),
        ("let mix sender (id : N.id) = N.publish sender id", "N.request_id"),
        ("let forge id : N.item = {id; content = Summary_ready; state = Unread}", "private type"),
    ]:
        ordinary.write_text("module N = Framework_notifications\n" + expression + "\n")
        run([*build, "ordinary.cma"], app, env, diagnostic=diagnostic)


def qualify(profile):
    env = dict(os.environ)
    for name in ["DUNE_BUILD_DIR", "OCAMLPATH"]:
        env.pop(name, None)
    for name, directory in [("FRAMEWORK_OPENSSL_PREFIX", "openssl"), ("FRAMEWORK_ARGON2_PREFIX", "argon2")]:
        if (ROOT / ".postgres" / directory).is_dir():
            env.setdefault(name, str(ROOT / ".postgres" / directory))
    with tempfile.TemporaryDirectory(prefix="fw-notifications-install-") as tmp:
        base = Path(tmp).resolve()
        prefix, kit, app = (base / name for name in ("prefix", "package", "consumer"))
        kit.mkdir()
        app.mkdir()
        build = ["dune", "build", "--root", ".", "-j", "2", "--profile", profile]
        install = ["dune", "install", "--root", ".", "--profile", profile, "--prefix", prefix]
        run([*build, "framework-crypto.install", "bin/policy_main.exe"], ROOT, env)
        run([*install, "framework-crypto"], ROOT, env)
        env["OCAMLPATH"] = str(prefix / "lib")
        for name in ("dune-project", "dune", NAME + ".opam"):
            shutil.copyfile(ROOT / name, kit / name)
        shutil.copytree(ROOT / "lib/notifications", kit / "lib/notifications")
        depends = run(["opam", "show", "--just-file", "--field=depends", "--raw",
                       "./" + NAME + ".opam"], kit, env)
        assert set(re.findall(r'"(framework-[^"]+)"', depends)) == {"framework-crypto"}, depends
        run([*build, NAME + ".install"], kit, env)
        run([*install, NAME], kit, env)
        dirs = [Path(run(["ocamlfind", "query", pkg], app, env).strip()).resolve()
                for pkg in (NAME, NAME + ".internal")]
        facade, owner = dirs
        assert facade == prefix / "lib" / NAME and owner == facade / "internal", dirs
        interfaces = {p.relative_to(facade).as_posix() for p in facade.rglob("*.cmi")}
        assert interfaces == {"framework_notifications.cmi", "internal/notice_capability.cmi"}, interfaces
        for mode in ("byte", "native"):
            packages = run(["ocamlfind", "query", "-predicates", mode, "-recursive",
                            "-format", "%p %d", NAME], app, env).splitlines()
            framework = {name: Path(path).resolve() for name, path in
                         (line.split(" ", 1) for line in packages) if name.startswith("framework-")}
            assert framework == {NAME: facade, NAME + ".internal": owner,
                                 "framework-crypto": prefix / "lib/framework-crypto",
                                 "framework-crypto.internal": prefix / "lib/framework-crypto/internal"}, framework
        (app / "dune-project").write_text(PROJECT)
        (app / "dune").write_text(CONSUMER_DUNE)
        for file in ("consumer.ml", "ordinary.ml", "issuer.ml"):
            shutil.copyfile(HERE / file, app / file)
        targets = [name + suffix for name in ("consumer", "issuer") for suffix in (".exe", ".bc")]
        run([*build, *targets], app, env)
        stubs = [str(prefix / "lib/stublibs")]
        if switch := env.get("OPAM_SWITCH_PREFIX"):
            stubs.append(str(Path(switch) / "lib/stublibs"))
        if inherited := env.get("CAML_LD_LIBRARY_PATH"):
            stubs.append(inherited)
        env["CAML_LD_LIBRARY_PATH"] = os.pathsep.join(stubs)
        for target in targets:
            path = app / "_build/default" / target
            run(["ocamlrun", path] if target.endswith(".bc") else [path], app, env)
        check_consumer(app, env, ROOT / "_build/default/bin/policy_main.exe", facade, owner, build)
        print(f"{profile} standalone notification package, native and bytecode consumers, "
              "installed type boundaries, restricted issuance and dependency closure passed")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--profile", choices=("dev", "release"), required=True)
    qualify(parser.parse_args().profile)
