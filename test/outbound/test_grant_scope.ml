(* The restricted scope constructors for reviewed registries (outbound-01
   Task 9; D7, S3): class-exact selection, and a production scope bounded by
   the verified grant's own expiry and class. *)
module O = Framework_outbound
module E = O.Endpoint
module G = Framework_outbound_grant
module A = Framework_audit
module C = Framework_core.Configuration

let get = function Ok value -> value | Error _ -> Alcotest.fail "expected Ok"
let some = function Some value -> value | None -> Alcotest.fail "expected Some"

let endpoint ?(endpoint_class = E.External) name =
  get (E.declare ~name ~endpoint_class ~host:"localhost" ~port:443 ~methods:[E.Get] ~path_prefix:"/"
         ~limits:{ max_request_body = 0; max_response_head = 4096; max_response_headers = 8; max_response_body = 4096 }
         ~timeouts:{ resolve_ms = 100; connect_ms = 100; handshake_ms = 100; idle_ms = 100; total_ms = 1000 }
         ~max_concurrent:1 ())

let ranges = [some (E.range "10.0.0.0/8")]
let api = endpoint "api" and mail = endpoint "mail"
let inner = endpoint ~endpoint_class:(E.Internal ranges) "inner"
let declared = [api; inner; mail]

let select () =
  let check label expected external_endpoints internal_endpoints =
    Alcotest.(check bool) label true (G.select ~declared { external_endpoints; internal_endpoints } = expected) in
  check "each class by its own list" (Ok ["api"; "inner"; "mail"]) ["mail"; "api"] ["inner"];
  check "repeats" (Ok ["api"]) ["api"; "api"] [];
  check "nothing" (Ok []) [] [];
  check "not declared" (Error G.Endpoint_not_declared) ["api"; "other"] [];
  check "not declared (internal)" (Error G.Endpoint_not_declared) [] ["other"];
  check "case" (Error G.Endpoint_not_declared) ["API"] [];
  check "prefix" (Error G.Endpoint_not_declared) ["ap"] [];
  check "internal named as external" (Error G.Endpoint_class_mismatch) ["inner"] [];
  check "external named as internal" (Error G.Endpoint_class_mismatch) [] ["api"]

let unsigned ?(uses = 1) grant_class =
  get (Framework_grant.unsigned ~unattended:false
         ~issuer:(get (Framework_crypto.Key_id.make Framework_grant.key_id_text)) ~grant:(String.make 32 'a')
         ~application:(some (A.application "fixture")) ~version:(some (A.version "1"))
         ~operation:(some (A.operation "call")) ~grant_class ~installation:(Some (String.make 32 'b'))
         ~not_before_ms:1000L ~expires_ms:2000L ~uses ~arguments:[])

let code scope environment now_ms endpoint =
  match Framework_outbound_internal.Scope.admits scope ~environment ~now_ms endpoint with
  | Ok () -> "ok" | Error error -> O.Error.code error

let check = Alcotest.(check string)

let production () =
  let scope = G.production (unsigned Framework_grant.External) ~endpoints:["api"] in
  check "before expiry" "ok" (code scope C.Production 1999L api);
  check "at expiry" "grant_refused" (code scope C.Production 2000L api);
  check "unlisted" "grant_refused" (code scope C.Production 1500L mail);
  check "no endpoint" "grant_refused"
    (code (G.production (unsigned Framework_grant.External) ~endpoints:[]) C.Production 1500L api);
  List.iter (fun grant_class ->
    check "another class admits nothing" "grant_refused"
      (code (G.production (unsigned grant_class) ~endpoints:["api"]) C.Production 1500L api))
    Framework_grant.[Read; Write; Migration]

let development () =
  let scope = G.development ~endpoints:["api"] in
  check "development" "ok" (code scope C.Development 0L api);
  check "test" "ok" (code scope C.Test 0L api);
  check "unlisted" "grant_refused" (code scope C.Test 0L mail);
  check "production" "grant_required" (code scope C.Production 0L api)

let () = Alcotest.run "outbound-grant-scope"
  ["scope", [Alcotest.test_case "selection" `Quick select; Alcotest.test_case "production" `Quick production;
             Alcotest.test_case "development" `Quick development]]
