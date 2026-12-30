"""Select the acceptor in a disposable copy of the generated owner-notes executable."""
from pathlib import Path
import shutil
import tempfile

from test_generator import ROOT, repin, run


PREFIX = """
module Turn = struct
  let turns = Http_worker_turns.create 4
  let () = Http_worker_turns.allow turns 0
  let register = Http_worker_turns.register
  let accepted () =
    let index = Option.get (Domain.DLS.get Http_worker_turns.index) in
    let path = Sys.getenv "FRAMEWORK_TEST_ACCEPT_EVENTS" in
    Out_channel.with_open_gen [Open_wronly; Open_append; Open_text] 0o600 path
      (fun out -> Printf.fprintf out "%d\\n" index);
    Http_worker_turns.allow turns ((index + 1) mod 4)
end

module Eio = struct
  include Eio
  module Net = struct
    include Eio.Net
    let accept ~sw socket =
      Http_worker_turns.await_turn Turn.turns ();
      let accepted = accept ~sw socket in
      Turn.accepted ();
      accepted
  end
end
"""


def build_observer(app, env, profile):
    # Keep the staged product independent of the selected-accept transport.
    # Copy the generated project after its pristine install and compile against
    # the very same installed HTTP, crypto, DB and Auth dependencies.
    observed = app.parent / "selected-accept"
    shutil.copytree(app, observed, ignore=shutil.ignore_patterns("_build"))
    bootstrap = observed / "bootstrap"
    shutil.copyfile(ROOT / "test/http_multicore/http_worker_turns.ml", bootstrap / "http_worker_turns.ml")
    source = (ROOT / "lib/http/framework_http_bootstrap.ml").read_text()
    (bootstrap / "observed_bootstrap.ml").write_text(PREFIX + source)
    interface = (ROOT / "lib/http/framework_http_bootstrap.mli").read_text()
    (bootstrap / "observed_bootstrap.mli").write_text("module Turn : sig val register : int -> unit end\n" + interface)
    main = bootstrap / "main.ml"
    generated = main.read_text()
    header = "module Bootstrap = Framework_http_bootstrap"
    factory = "let with_worker worker serve ="
    assert generated.count(header) == generated.count(factory) == 1
    main.write_text(generated.replace(header, "module Bootstrap = Observed_bootstrap").replace(
        factory, factory + "\n                          Bootstrap.Turn.register (Bootstrap.Worker.index worker);"))
    dune = bootstrap / "dune"
    recipe = dune.read_text()
    libraries = "app_audit_store\n    cmdliner"
    assert recipe.count("(modules main ") == recipe.count(libraries) == 1
    dune.write_text(recipe.replace("(modules main ", "(modules main observed_bootstrap http_worker_turns ").replace(
        libraries, "app_audit_store\n    eio.unix mtime cstruct digestif cmdliner"))
    # bootstrap/dune is a pinned build input: record the reviewed edit.
    repin(observed)
    run(["dune", "build", "--profile", profile, "./bootstrap/main.exe"], observed, env)
    return observed / "_build/default/bootstrap/main.exe"


def exercise(executable, env, alice, bob, wire, catalog):
    with tempfile.TemporaryDirectory(prefix="fw-generated-turns-") as root:
        events = Path(root) / "accepted"
        events.touch(mode=0o600)
        with wire.server("--port=0", "--http-domains=4", exe=executable,
                         env=dict(env, FRAMEWORK_TEST_ACCEPT_EVENTS=str(events))) as port:
            accepted = []

            def request(index, method, path, **kwargs):
                reply = wire.request(port, method, path, **kwargs)
                accepted.append(str(index))
                assert events.read_text().splitlines() == accepted, "request reached the wrong worker"
                return reply

            def signin(index, address, password):
                anon = wire.pair_redirect(request(index, "GET", "/login"), "/login")
                reply = request(index + 1, "POST", "/login", pair=anon,
                                form={"email": address, "password": password, "_token": anon["csrf"]})
                return wire.pair_redirect(reply, "/account")

            first = signin(0, *alice)
            second = signin(2, *bob)
            page = "/account/notes"

            def post(index, operation, pair, **fields):
                return request(index, "POST", page + "/" + operation, pair=pair,
                               form={"_token": pair["csrf"], **fields})[0]

            assert post(0, "create", first, body="selected first") == 303
            assert post(1, "create", second, body="selected second") == 303
            for index, pair, own, other in ((2, first, b"selected first", b"selected second"),
                                            (3, second, b"selected second", b"selected first")):
                status, _, body = request(index, "GET", page, pair=pair)
                assert status == 200 and own in body and other not in body
            aid, bid = catalog.psql("MIGRATION", "SELECT id FROM fw_owner_notes ORDER BY id").splitlines()
            assert post(0, "update", first, id=bid, revision="1", body="foreign") == 403
            assert post(1, "delete", second, id=aid, revision="1") == 403
            assert post(2, "update", first, id=aid, revision="1", body="edited", _token=second["csrf"]) == 403
            assert post(3, "update", first, id=aid, revision="1", body="edited") == 303
            assert post(0, "delete", second, id=bid, revision="1") == 303
            assert post(1, "delete", first, id=aid, revision="2") == 303
            wire.pair_redirect(request(2, "POST", "/logout", pair=first, form={"_token": first["csrf"]}),
                               "/login", clear=True)
            assert request(3, "GET", page, pair=first)[0] == 403
            assert catalog.psql("MIGRATION", "SELECT count(*) FROM fw_owner_notes") == "0"
    print("Copied generated composition passed two-owner CRUD, CSRF and logout across 16 selected accepts at 0,1,2,3.")
