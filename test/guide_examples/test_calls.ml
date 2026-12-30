(* The examples of docs/test-clients.md for outbound calls. test_guide.py finds each
   of them here, word for word; what is around them makes them run. *)
module E = Framework_outbound.Endpoint

let billing = Result.get_ok
  (E.declare ~name:"billing" ~endpoint_class:E.External ~host:"api.billing.test" ~port:443
    ~methods:[E.Get; E.Post] ~path_prefix:"/v1/"
    ~limits:{ max_request_body = 4096; max_response_head = 4096; max_response_headers = 32; max_response_body = 65536 }
    ~timeouts:{ resolve_ms = 2000; connect_ms = 2000; handshake_ms = 2000; idle_ms = 5000; total_ms = 20_000 }
    ~retries:(E.Retry { attempts = 3; base_backoff_ms = 200; max_backoff_ms = 1000; retry_statuses = [503] })
    ~max_concurrent:4 ())
let registry = Result.get_ok (Framework_outbound.Registry.make [billing])
let token = Option.get (Framework_outbound.Request.secret "fixture-token")

module O = Framework_outbound
module Fake = Framework_outbound_fake

let test_retry env =
  let outcome, calls = Result.get_ok
    (Fake.with_client env registry
       [ Fake.fail Fake.Connect_fails billing;
         Fake.respond ~status:201 ~body:"{}" billing ]
       (fun client -> Billing.charge client billing ~token ~order:"order-1" "{\"cents\":500}")) in
  assert (outcome = `Charged);
  match calls with
  | [_; second] ->
      assert (Fake.target second = "/v1/charges" && Fake.keyed second);
      assert (Fake.body second = "{\"cents\":500}");
      assert (List.assoc "authorization" (Fake.headers second) = Fake.Redacted)
  | _ -> assert false

let test_silence env =
  let run call = fst (Result.get_ok
    (Fake.with_client env registry [Fake.fail Fake.Silent_before_response billing] call)) in
  assert (run (fun client -> Billing.charge client billing ~token ~order:"order-1" "{}") = `Unknown);
  assert (run (fun client -> Billing.notify client billing "{}") = `Unknown);
  let code ?idempotency_key client =
    let request = O.Request.make ~meth:O.Endpoint.Post ~path:"charges" ?idempotency_key () in
    Result.map_error O.Error.code (O.call client O.Scope.ambient billing request) in
  assert (run (code ~idempotency_key:"order-1") = Error "timeout:idle");
  assert (run (fun client -> code client) = Error "outcome_unknown")

let test_lookup env =
  let outcome, calls = Result.get_ok
    (Fake.with_client env registry ~lookups:[billing, Fake.Addresses ["10.0.0.7"]] []
       (fun client -> Billing.notify client billing "{}")) in
  assert (outcome = `Not_sent && calls = [])

let test_script env =
  let run steps = Fake.with_client env registry steps (fun client -> Billing.notify client billing "{}") in
  assert (run [Fake.respond ~status:200 billing; Fake.respond ~status:200 billing]
          = Error (Fake.Steps_left ["billing"]));
  assert (run [] = Error (Fake.Unexpected_call "billing"))

let () =
  Eio_main.run @@ fun env ->
  List.iter (fun test -> test env) [test_retry; test_silence; test_lookup; test_script];
  print_endline "guide: 4 examples of outbound calls ran"
