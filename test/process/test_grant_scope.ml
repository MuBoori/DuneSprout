(* The restricted scope constructors for reviewed registries (outbound-02
   Task 6; P8): exact selection, and a production scope bounded by the verified
   grant's own expiry and class. The end to end proof with a signed and consumed
   grant is in test/grant/test_production.py. *)
module I = Framework_process_internal
module P = Framework_process
module G = Framework_process_grant
module A = Framework_audit
module C = Framework_core.Configuration

let get = function Ok value -> value | Error _ -> Alcotest.fail "expected Ok"
let some = function Some value -> value | None -> Alcotest.fail "expected Some"

let program name =
  P.Program.Program (get (P.Program.declare ~name ~args:P.Args.empty ~effect_kind:P.Program.Read_only
    ~limits:{ max_stdin = 0; max_stdout = 0; max_stderr = 0; cpu_seconds = 1; file_bytes = 0; open_files = 8;
              address_space = 64 * 1024 * 1024 }
    ~timeouts:{ idle_ms = 1000; total_ms = 1000 } ~max_concurrent:1 ()))

let declared = get (P.Registry.make [program "thumbnail"; program "convert"; program "scan"])

let select () =
  let check label expected names =
    Alcotest.(check bool) label true (G.select ~declared names = expected) in
  check "sorted" (Ok ["convert"; "thumbnail"]) ["thumbnail"; "convert"];
  check "repeats" (Ok ["scan"]) ["scan"; "scan"];
  check "nothing" (Ok []) [];
  List.iter (fun name -> check ("not declared: " ^ name) (Error G.Program_not_declared) ["scan"; name])
    ["other"; "SCAN"; "sca"; "scan "; "scann"; ""; "*"; "/usr/bin/scan"; "scan,convert"];
  check "an unknown name first" (Error G.Program_not_declared) ["other"; "scan"]

let unsigned ?(uses = 1) grant_class =
  match Framework_grant.unsigned ~unattended:false
          ~issuer:(get (Framework_crypto.Key_id.make Framework_grant.key_id_text)) ~grant:(String.make 32 'a')
          ~application:(some (A.application "app")) ~version:(some (A.version "1")) ~operation:(some (A.operation "run"))
          ~grant_class ~installation:(Some (String.make 32 'b')) ~not_before_ms:1000L ~expires_ms:2000L ~uses
          ~arguments:[] with
  | Ok unsigned -> unsigned
  | Error _ -> Alcotest.fail "expected an unsigned grant"

let code scope environment now_ms name =
  match I.Scope.admits scope ~environment ~now_ms name with
  | Ok () -> "ok" | Error error -> P.Error.code error

let check = Alcotest.(check string)

let production () =
  let scope = G.production (unsigned Framework_grant.External) ~programs:["scan"] in
  check "before expiry" "ok" (code scope C.Production 1999L "scan");
  check "at expiry" "grant_refused" (code scope C.Production 2000L "scan");
  check "after expiry" "grant_refused" (code scope C.Production 2001L "scan");
  check "another program" "grant_refused" (code scope C.Production 1500L "convert");
  check "no program" "grant_refused"
    (code (G.production (unsigned Framework_grant.External) ~programs:[]) C.Production 1500L "scan");
  List.iter (fun grant_class ->
    check "another class admits nothing" "grant_refused"
      (code (G.production (unsigned grant_class) ~programs:["scan"]) C.Production 1500L "scan"))
    Framework_grant.[Read; Write; Migration]

let development () =
  let scope = G.development ~programs:["scan"] in
  check "development" "ok" (code scope C.Development 0L "scan");
  check "test" "ok" (code scope C.Test 0L "scan");
  check "another program" "grant_refused" (code scope C.Test 0L "convert");
  check "production" "grant_required" (code scope C.Production 0L "scan")

let () = Alcotest.run "process-grant-scope"
  ["scope", [Alcotest.test_case "selection" `Quick select; Alcotest.test_case "production" `Quick production;
             Alcotest.test_case "development" `Quick development]]
