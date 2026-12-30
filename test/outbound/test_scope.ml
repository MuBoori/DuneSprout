(* Run scopes (outbound-01 Task 7, spec S3): every environment against every
   scope constructor, by endpoint name and expiry. *)
module I = Framework_outbound_internal
module E = I.Endpoint
module S = I.Scope
module C = Framework_core.Configuration

let endpoint name =
  match E.declare ~name ~endpoint_class:E.External ~host:"api.example.test" ~port:443 ~methods:[E.Get]
          ~path_prefix:"/" ~limits:E.{ max_request_body = 0; max_response_head = 4096; max_response_headers = 8;
                                       max_response_body = 4096 }
          ~timeouts:E.{ resolve_ms = 100; connect_ms = 100; handshake_ms = 100; idle_ms = 100; total_ms = 1000 }
          ~max_concurrent:1 () with Ok e -> e | Error _ -> assert false

let api = endpoint "api" and other = endpoint "other"
let code = function Ok () -> "ok" | Error e -> I.Error.code e
let check label expected scope environment ?(now_ms = 1000L) e =
  Alcotest.(check string) label expected (code (S.admits scope ~environment ~now_ms e))

let ambient () =
  check "development" "ok" S.ambient C.Development api;
  check "test" "ok" S.ambient C.Test api;
  check "production" "grant_required" S.ambient C.Production api

let declared () =
  let scope = S.Privileged.declared ["api"] in
  check "listed" "ok" scope C.Test api;
  check "listed (development)" "ok" scope C.Development api;
  check "unlisted" "grant_refused" scope C.Test other;
  check "production" "grant_required" scope C.Production api;
  check "empty" "grant_refused" (S.Privileged.declared []) C.Development api

let granted () =
  let scope = S.Privileged.granted ~endpoints:["api"] ~expires_ms:2000L in
  List.iter (fun environment ->
      check "listed, before expiry" "ok" scope environment ~now_ms:1999L api;
      check "listed, at expiry" "grant_refused" scope environment ~now_ms:2000L api;
      check "listed, after expiry" "grant_refused" scope environment ~now_ms:5000L api;
      check "unlisted" "grant_refused" scope environment ~now_ms:1000L other)
    [C.Production; C.Test; C.Development];
  check "no endpoints" "grant_refused" (S.Privileged.granted ~endpoints:[] ~expires_ms:2000L) C.Production api

let () = Alcotest.run "outbound-scope"
  [ "scope", [ Alcotest.test_case "ambient" `Quick ambient; Alcotest.test_case "declared" `Quick declared;
               Alcotest.test_case "granted" `Quick granted ] ]
