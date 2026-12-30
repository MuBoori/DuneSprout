"""Check compiler visibility and typed policy on real facade and owner CMIs."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, facade, internal, bootstrap, testing, plan, later, db, boundary = [Path(arg).resolve() for arg in sys.argv[1:]]
public = ["-I", str(facade.parent), "-H", str(internal.parent)]
# The events facade is the reviewed root ordinary listeners name directly.
ROOTS = ["--allow-root", "Framework_events"]
all_paths = [flag for cmi in (facade, internal, bootstrap, testing, plan, later, db, boundary) for flag in ("-I", str(cmi.parent))]
with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile_case(body, paths, error=None):
        source.write_text(body)
        result = subprocess.run(["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74", *paths, "-c", source.name],
                                cwd=directory, capture_output=True, text=True)
        if error:
            assert result.returncode != 0 and error in result.stderr, result.stderr
        else:
            assert result.returncode == 0, result.stderr

    compile_case("let handle x : Framework_events.decision = if x then Accept else Refuse\n"
                 "let issue p value = Framework_events.publish p value\n"
                 "let stage p value = Framework_events.defer p value", public)
    subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], check=True)
    for body, diagnostic in [
        ("let forged : int Framework_events.deferred_publisher = fun _ -> Ok ()", "deferred_publisher"),
        ("let wrong (p : int Framework_events.publisher) = Framework_events.defer p 1", "deferred_publisher"),
        ("let wrong (p : int Framework_events.deferred_publisher) = Framework_events.defer p true", "int"),
        ("let run = Event_after_commit.run", "Unbound module Event_after_commit"),
        ("let forged : int Framework_events.publisher = fun _ -> Ok []", "publisher"),
        ("let wrong (p : int Framework_events.publisher) = Framework_events.publish p true", "int"),
        ("module Alias = Event_capability\nlet forge = Alias.issue", "Unbound module Event_capability"),
        ("let assemble = Event_bootstrap.registry", "Unbound module Event_bootstrap"),
        ("let assemble = Event_plan.make", "Unbound module Event_plan"),
        ("let fake = Event_testing.with_fake", "Unbound module Event_testing"),
        ("let open_pool = Framework_db.Postgres.with_pool", "Unbound module Framework_db"),
        ("let mask = Framework_request_context.for_listener", "Unbound module Framework_request_context"),
        ("let request = Framework_http_internal.Ingress.urlencoded", "Unbound module Framework_http_internal"),
        ("let claim = Queue_worker.claim_one", "Unbound module Queue_worker"),
    ]:
        compile_case(body, public, diagnostic)
    compile_case("let bind (s : int Event_bootstrap.listener) = "
                 "Event_bootstrap.bind s (fun (v:bool) -> if v then Accept else Refuse)", all_paths, "int")
    for body in [
        "module Boundary = Framework_request_context\nlet mask = Boundary.for_listener",
        "module B = Event_bootstrap\nlet assemble = B.registry",
        "module P = Event_plan\nlet assemble = P.make",
        "module C = Event_capability\nlet mint = C.issue",
        "module Later = Event_after_commit\nlet run = Later.run",
        "module C = Event_capability\nlet mint = C.issue_deferred",
        "module Fake = Event_testing\nlet fake = Fake.with_fake",
    ]:
        compile_case(body, all_paths)
        result = subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert result.returncode != 0 and "restricted-module" in result.stderr, body
print("Publish-only CMI and reviewed registration, fake and issuance boundaries verified")
