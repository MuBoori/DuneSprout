"""Ordinary code names only the outbound facade; every privileged root is refused."""
from pathlib import Path
import subprocess
import sys
import tempfile

checker, facade, eio, unix, *restricted = [Path(arg).resolve() for arg in sys.argv[1:]]
ROOTS = ["--allow-root", "Framework_outbound"]
PUBLIC = '''
module O = Framework_outbound
let limits = O.Endpoint.{ max_request_body = 1024; max_response_head = 4096; max_response_headers = 32;
                          max_response_body = 65536 }
let timeouts = O.Endpoint.{ resolve_ms = 1000; connect_ms = 1000; handshake_ms = 1000; idle_ms = 1000; total_ms = 5000 }
let endpoint = O.Endpoint.declare ~name:"status" ~endpoint_class:O.Endpoint.External ~host:"api.example.test"
  ~port:443 ~methods:[O.Endpoint.Get] ~path_prefix:"/" ~limits ~timeouts ~max_concurrent:1 ()
let request = match O.Request.secret "token" with
  | Some token -> O.Request.make ~meth:O.Endpoint.Get ~path:"items" ~query:["q", "1"]
                    ~headers:["authorization", O.Request.Secret token; "x-trace", O.Request.Plain "t"] ()
  | None -> O.Request.make ~meth:O.Endpoint.Get ~path:"" ()
let shown token = Format.asprintf "%a" O.Request.pp_secret token
(* Ordinary use of the client facade (Task 7): a call in the ambient scope,
   its response and its fixed error code. *)
let fetch (client : O.client) e = match O.call client O.Scope.ambient e request with
  | Ok (r : O.Response.t) -> r.status + String.length r.body + r.profile.handshake_ms
  | Error (O.Error.Timeout O.Error.Idle) -> -1
  | Error (O.Error.Connect_failed | O.Error.Helper_broken) -> -2
  | Error (O.Error.Redirect_refused O.Error.Hop_limit | O.Error.Retry_exhausted O.Error.Connect_failed) -> -3
  | Error error -> String.length (O.Error.code error)
'''
# (module, value) pairs; Task 6 adds the startup, bootstrap and testing roots, Task 7
# the call engine, scope constructors and with_client, Task 9 the grant root.
OWNERS = [("Framework_outbound_internal", "Endpoint.declare"), ("Framework_outbound_internal", "Request.wire"),
          ("Framework_outbound_internal", "Request.admit"), ("Framework_outbound_internal", "Response_parser.read"),
          ("Framework_outbound_internal", "Status_record.parse"), ("Framework_outbound_internal", "Error.code"),
          ("Framework_outbound_internal", "Material.frame"), ("Framework_outbound_internal", "Client.call"),
          ("Framework_outbound_internal", "Client.create"), ("Framework_outbound_internal", "Scope.Privileged.granted"),
          ("Framework_outbound_internal", "Scope.Privileged.declared"),
          ("Framework_outbound_internal", "Registry.match_target"), ("Framework_outbound_internal", "Request.redirect"),
          ("Framework_outbound_internal", "Policy.location"), ("Framework_outbound_internal", "Policy.retry"),
          ("Framework_outbound_internal", "Request.redirect_has_body"),
          ("Framework_outbound_internal", "Policy.may_send_body"),
          ("Framework_outbound_startup", "with_started"), ("Framework_outbound_startup", "settings"),
          ("Framework_outbound_bootstrap", "with_started"), ("Framework_outbound_bootstrap", "with_client"),
          ("Framework_outbound_testing", "static_resolver"), ("Framework_outbound_testing", "with_started"),
          ("Framework_outbound_testing", "with_client"),
          ("Framework_outbound_fake", "with_client"), ("Framework_outbound_fake", "respond"),
          ("Framework_outbound_fake", "fail"), ("Framework_outbound_fake", "body"),
          ("Framework_outbound_grant", "production"), ("Framework_outbound_grant", "development"),
          ("Framework_outbound_grant", "select")]

with tempfile.TemporaryDirectory() as directory:
    source = Path(directory) / "ordinary.ml"

    def compile(text, exposed=False, diagnostic=None, extra=()):
        source.write_text(text)
        args = ["ocamlc", "-bin-annot", "-alias-deps", "-nocwd", "-w", "+8+74", "-warn-error", "+8+74",
                "-I", facade.parent]
        for path in extra:
            args += ["-I", path.parent]
        for path in restricted:
            args += ["-I" if exposed else "-H", path.parent]
        result = subprocess.run([*args, "-c", source.name], cwd=directory, capture_output=True, text=True)
        if diagnostic:
            assert result.returncode and diagnostic in result.stderr, result.stderr
        else:
            assert result.returncode == 0, result.stderr

    compile(PUBLIC)
    subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], check=True)
    for missing in ("get", "fetch", "request_url", "of_url"):
        compile(PUBLIC + f"\nlet _ = O.{missing} \"https://api.example.test/\"", diagnostic=f"Unbound value O.{missing}")
    # The facade exposes request values only: admission, the wire writer and
    # the response parser stay in the restricted engine.
    # Nor does it offer a client constructor or a privileged scope (Task 7).
    for missing in ("Request.admit", "Request.wire", "Request.retry_eligible", "Response_parser.read",
                    "Status_record.parse", "Status_record.profile_line", "Scope.Privileged.granted",
                    "Scope.Privileged.declared", "Client.create", "create", "with_client", "Scope.granted",
                    "production", "development", "select", "Scope.production", "Scope.development",
                    "Registry.match_target", "Request.redirect", "Policy.location", "Policy.retry"):
        compile(PUBLIC + f"\nlet _ = O.{missing}", diagnostic=f"Unbound")
    for module, value in OWNERS:
        text = f"module Owner = {module}\nlet exposed = Owner.{value}"
        compile(text, diagnostic=f"Unbound module {module}")
        compile(PUBLIC + "\n" + text, exposed=True)
        denied = subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert denied.returncode and "restricted-module" in denied.stderr and module in denied.stderr, denied.stderr
    # Raw network, DNS and process spawning (so the helper cannot be launched
    # directly) stay out of reach even with both libraries on the include
    # path: the facade root does not admit Eio or Unix.
    for module, value, library in [("Eio.Net", "getaddrinfo", eio), ("Eio.Net", "connect", eio),
                                   ("Unix", "socket", unix), ("Unix", "getaddrinfo", unix),
                                   ("Eio.Process", "spawn", eio), ("Eio.Process", "run", eio),
                                   ("Unix", "create_process", unix), ("Unix", "execve", unix)]:
        compile(PUBLIC + f"\nlet exposed = {module}.{value}", extra=(library,))
        root = module.split(".")[0]
        denied = subprocess.run([checker, *ROOTS, source.with_suffix(".cmt")], capture_output=True, text=True)
        assert denied.returncode and "restricted-module" in denied.stderr and root in denied.stderr, denied.stderr
print("Outbound facade is allowed; privileged outbound roots are refused.")
