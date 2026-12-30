(* Sentinel sweep over every framework test fake. The driver supplies unique
   sentinels in the environment. Each mode places them into every value its
   fake can see, drives the failure paths and prints every diagnostic value,
   exception text and recording through a generic structural dump. The
   driver checks that no sentinel reaches stdout or stderr in any encoding.
   Raw captures are never printed; positive controls check them in process
   and print only a fixed label. Every mode ends with an uncaught assertion
   raised inside the fake's scope. *)

module D = Queue_declaration
module B = Queue_bootstrap
module S = Queue_submission
module Batch = Queue_batch_submission
module Chain = Queue_chain_submission
module E = Event_bootstrap
module P = Framework_events
module M = Framework_mail
module V = Framework_view.View
module H = Framework_test_http
module C = Framework_test_console
module App = Framework_http.Http
module Log = Framework_core.Scoped_log

(* Child for the console fake: echo stdin and arguments, then fail. *)
let child args =
  let input = In_channel.input_all stdin in
  print_string input;
  List.iter print_endline args;
  prerr_string input;
  exit 3

let flood () =
  let input = In_channel.input_all stdin in
  for _ = 1 to 65536 / String.length input + 1 do print_string input done;
  exit 0

(* The console child runs with an empty environment, before sentinels load. *)
let () = match Array.to_list Sys.argv with
  | _ :: "child" :: args -> child args
  | [_; "flood"] -> flood ()
  | _ -> ()

let sentinel name = match Sys.getenv_opt ("SWEEP_" ^ name) with
  | Some value when value <> "" -> value
  | _ -> failwith "sweep sentinel missing"
let token = sentinel "TOKEN" and password = sentinel "PASSWORD" and url = sentinel "URL"
let hex32 = sentinel "HEX32" and hex24 = sentinel "HEX24" and chain24 = sentinel "CHAIN24"

(* Structural dump of any value: integers, floats and strings are printed
   raw, so a sentinel inside a diagnostic value reaches the output. Closures
   and custom blocks are opaque. *)
let rec dump depth (value : Obj.t) =
  if depth > 64 then "..."
  else if Obj.is_int value then string_of_int (Obj.obj value : int)
  else
    let tag = Obj.tag value in
    if tag = Obj.string_tag then "\"" ^ (Obj.obj value : string) ^ "\""
    else if tag = Obj.double_tag then string_of_float (Obj.obj value : float)
    else if tag < Obj.no_scan_tag && tag <> Obj.closure_tag && tag <> Obj.infix_tag &&
            tag <> Obj.lazy_tag && tag <> Obj.forward_tag && tag <> Obj.object_tag then
      Printf.sprintf "%d(%s)" tag
        (String.concat " " (List.init (Obj.size value) (fun i -> dump (depth + 1) (Obj.field value i))))
    else "<opaque>"

let show label value = Printf.printf "DIAG %s %s\n%!" label (dump 0 (Obj.repr value))

(* Run one operation. A raised exception is shown through Printexc. [attempt]
   returns a raw capture without printing it; [observe] also dumps the value,
   for diagnostics only; [scope] dumps an error or the recordings. *)
let attempt label f =
  match f () with
  | value -> Some value
  | exception (Eio.Cancel.Cancelled _ as exn) -> raise exn
  | exception exn -> Printf.printf "EXN %s %s\n%!" label (Printexc.to_string exn); None
let observe label f =
  let result = attempt label f in
  Option.iter (show label) result; result
let failure label = function
  | Ok _ -> show label "ok"
  | Error error -> show label error
let scope label f =
  match attempt label f with
  | Some (Ok (handle, recordings)) -> show label recordings; Some handle
  | Some (Error error) -> show label error; None
  | None -> None

let control label ok =
  if not ok then failwith "sweep positive control failed";
  Printf.printf "CONTROL %s\n%!" label

let reached mode = Printf.printf "SWEEP %s complete\n%!" mode
let ok = function Ok value -> value | Error _ -> failwith "sweep fixture setup"

let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'd'))

(* Queue, batch and chain fakes. Values, operation IDs and keys are sentinels. *)
let queue () =
  let codec = ok (D.Codec.enum [password, "ready"; token, "other"] ~equal:String.equal) in
  let job = ok (D.declare ~name:"sweep.run" ~version:1 ~codec) in
  let batch_job = ok (D.declare_batch_job ~name:"sweep.batch" ~version:1 ~codec) in
  let chain_job = ok (D.declare_chain_job ~name:"sweep.chain" ~version:1 ~codec) in
  let jobs = [job] and batch_jobs = [batch_job] and chain_jobs = [chain_job] in
  let registry declare bind = ok (B.registry declare bind) in
  let handler _ _ = failwith token in
  let standalone = registry (List.map (fun j -> B.Declare j) jobs) (List.map (fun j -> B.bind j handler) jobs) in
  let batches = registry (List.map (fun j -> B.Declare j) batch_jobs)
      (List.map (fun j -> B.bind j handler) batch_jobs) in
  let chains = registry (List.map (fun j -> B.Declare j) chain_jobs)
      (List.map (fun j -> B.bind j handler) chain_jobs) in
  let lookalike = ok (D.declare ~name:"sweep.run" ~version:1 ~codec) in
  ignore (observe "queue.invalid_capacity" (fun () -> Queue_testing.with_fake ~capacity:0 standalone job ignore));
  ignore (observe "queue.invalid_declaration" (fun () ->
    Queue_testing.with_fake ~capacity:1 standalone lookalike ignore));
  let escaped = scope "queue.scope" (fun () -> Queue_testing.with_fake ~capacity:1 standalone job (fun cap ->
    ignore (observe "queue.accepted" (fun () -> S.submit cap ~operation_id:hex32 password ~delay_ms:0L));
    ignore (observe "queue.full" (fun () -> S.submit cap ~operation_id:hex32 token ~delay_ms:0L));
    ignore (observe "queue.invalid_id" (fun () -> S.submit cap ~operation_id:token password ~delay_ms:0L));
    ignore (observe "queue.invalid_value" (fun () -> S.submit cap ~operation_id:hex32 url ~delay_ms:0L));
    cap)) in
  (match escaped with
   | Some cap ->
       ignore (observe "queue.closed" (fun () -> S.submit cap ~operation_id:hex32 password ~delay_ms:0L))
   | None -> failwith "queue scope");
  ignore (attempt "queue.raised" (fun () ->
    Queue_testing.with_fake ~capacity:1 standalone job (fun cap ->
      ignore (S.submit cap ~operation_id:hex32 password ~delay_ms:0L); raise Exit)));
  let id = ok (D.Batch_key.id hex24) in
  ignore (observe "batch.invalid_capacity" (fun () -> Queue_testing.Job_batch.with_fake ~capacity:257 batches ignore));
  let escaped = scope "batch.scope" (fun () -> Queue_testing.Job_batch.with_fake ~capacity:1 batches (fun cap ->
    let members = [Batch.step batch_job password; Batch.step batch_job token] in
    ignore (observe "batch.recorded" (fun () ->
      Batch.submit ~trace cap id ~members ~on_failure:(Batch.step batch_job token) ()));
    ignore (observe "batch.full" (fun () -> Batch.submit cap id ~members ()));
    ignore (observe "batch.invalid" (fun () ->
      Batch.submit cap id ~members:[Batch.step batch_job url; Batch.step batch_job password] ()));
    cap)) in
  (match escaped with
   | Some cap ->
       ignore (observe "batch.closed" (fun () ->
         Batch.submit cap id ~members:[Batch.step batch_job password; Batch.step batch_job token] ()))
   | None -> failwith "batch scope");
  let id = ok (D.Chain_key.id chain24) in
  ignore (observe "chain.invalid_capacity" (fun () -> Queue_testing.Chain.with_fake ~capacity:0 chains ignore));
  let escaped = scope "chain.scope" (fun () -> Queue_testing.Chain.with_fake ~capacity:1 chains (fun cap ->
    let steps = [Chain.step chain_job password; Chain.step chain_job token] in
    ignore (observe "chain.recorded" (fun () ->
      Chain.submit ~trace cap id ~steps ~on_success:(Chain.step chain_job token) ()));
    ignore (observe "chain.full" (fun () -> Chain.submit cap id ~steps ()));
    ignore (observe "chain.invalid" (fun () ->
      Chain.submit cap id ~steps:[Chain.step chain_job url; Chain.step chain_job password] ()));
    cap)) in
  (match escaped with
   | Some cap ->
       ignore (observe "chain.closed" (fun () ->
         Chain.submit cap id ~steps:[Chain.step chain_job password; Chain.step chain_job token] ()))
   | None -> failwith "chain scope");
  reached "queue";
  ignore (Queue_testing.with_fake ~capacity:1 standalone job (fun cap ->
    assert (S.submit cap ~operation_id:hex32 password ~delay_ms:0L = S.Full)))

let event () =
  let declared = ok (E.enum ~name:"sweep.event" ~version:1 [password, "one"; token, "two"] ~equal:String.equal) in
  ignore (observe "event.invalid_capacity" (fun () -> Event_testing.with_fake ~capacity:257 declared ignore));
  let escaped = scope "event.scope" (fun () -> Event_testing.with_fake ~capacity:1 declared (fun publisher ->
    ignore (observe "event.recorded" (fun () -> P.publish publisher password));
    ignore (observe "event.full" (fun () -> P.publish publisher token));
    ignore (observe "event.invalid" (fun () -> P.publish publisher url));
    publisher)) in
  (match escaped with
   | Some publisher -> ignore (observe "event.closed" (fun () -> P.publish publisher password))
   | None -> failwith "event scope");
  ignore (attempt "event.raised" (fun () ->
    Event_testing.with_fake ~capacity:1 declared (fun publisher -> ignore (P.publish publisher token); raise Exit)));
  reached "event";
  ignore (Event_testing.with_fake ~capacity:1 declared (fun publisher ->
    assert (P.publish publisher password = Error P.Full)))

let mailbox value = Option.get (M.mailbox value)
let message () =
  let link = ok (Framework_core.Safe_url.of_string ("/reset?token=" ^ token)) in
  ok (M.compose ~from:(mailbox "no-reply@example.test") ~to_:[mailbox "owner@example.test"]
    ~date:(Option.get (M.date ~unix_seconds:1700000000L))
    ~subject:(Option.get (M.subject ("Reset " ^ password)))
    ~text:("Open " ^ url ^ "\n\nCode " ^ token ^ "\nPassword " ^ password ^ "\n")
    ~html:(M.html ~title:"Reset" [V.p [V.a link ~label:"Reset"; V.text (" " ^ password)]]) ())

let contains text part =
  let n = String.length part in
  let rec at i = i + n <= String.length text && (String.sub text i n = part || at (i + 1)) in
  at 0

(* Decode the base64 body lines of every part, for the positive control. *)
let decoded_parts mime =
  let lines = String.split_on_char '\n' mime |> List.map String.trim in
  let rec parts acc current = function
    | [] -> List.rev (current :: acc)
    | line :: rest when String.starts_with ~prefix:"--" line || String.contains line ':' ->
        parts (current :: acc) "" rest
    | line :: rest -> parts acc (current ^ line) rest in
  List.filter_map (fun part -> Result.to_option (Base64.decode part)) (parts [] "" lines)

let mail () =
  let composed = message () in
  ignore (observe "mail.invalid_capacity" (fun () -> Mail_testing.with_capture ~capacity:9 ignore));
  (match attempt "mail.scope" (fun () -> Mail_testing.with_capture ~capacity:1 (fun sender ->
      ignore (observe "mail.sent" (fun () -> M.send sender composed));
      ignore (observe "mail.full" (fun () -> M.send sender composed));
      sender)) with
   | Some (Ok (sender, captured)) ->
       show "mail.count" (List.length captured);
       ignore (observe "mail.closed" (fun () -> M.send sender composed));
       let bodies = List.concat_map decoded_parts captured in
       control "mail" (List.exists (fun body -> contains body token && contains body url) bodies);
       List.iter (fun message ->
         ignore (observe "mail.subject" (fun () -> Mail_testing.expect_subject message token));
         ignore (observe "mail.subject_ok" (fun () -> Mail_testing.expect_subject message ("Reset " ^ password)));
         ignore (observe "mail.recipient" (fun () -> Mail_testing.expect_recipient message (token ^ "@example.test")));
         ignore (observe "mail.recipient_ok" (fun () -> Mail_testing.expect_recipient message "owner@example.test"));
         ignore (observe "mail.link" (fun () -> Mail_testing.expect_link_path message ("/" ^ token)));
         ignore (observe "mail.link_ok" (fun () -> Mail_testing.expect_link_path message "/reset"));
         let truncated = String.sub message 0 (String.length message / 2) in
         ignore (observe "mail.malformed" (fun () -> Mail_testing.expect_subject truncated password));
         ignore (observe "mail.malformed_link" (fun () -> Mail_testing.expect_link_path truncated "/reset")))
         captured;
       ignore (observe "mail.raw_text" (fun () -> Mail_testing.expect_subject (token ^ "\r\n\r\n" ^ url) password))
   | Some (Error error) -> show "mail.scope" error; failwith "mail scope"
   | None -> failwith "mail scope");
  ignore (attempt "mail.raised" (fun () ->
    Mail_testing.with_capture ~capacity:1 (fun sender -> ignore (M.send sender composed); raise Exit)));
  reached "mail";
  match Mail_testing.with_capture ~capacity:1 (fun sender -> M.send sender composed) with
  | Ok (_, [message]) -> assert (Mail_testing.expect_subject message password = Ok ())
  | Ok _ | Error _ -> failwith "mail capture"

(* Log capture: a handler with the sentinels in scope emits records; the
   capture retains only fixed fields. *)
let log () =
  let module T = Framework_test_log in
  ignore (observe "log.invalid_capacity" (fun () -> T.with_capture ~capacity:0 ignore));
  ignore (observe "log.invalid_capacity_high" (fun () -> T.with_capture ~capacity:4097 ignore));
  let handler sink secret =
    let logger = Log.Adapter.logger sink ~source:Log.Adapter.Queue ~trace:(Some trace)
        ~allow:(fun () -> String.length secret > 0) in
    List.map (fun marker -> Log.emit logger Log.Error marker) Log.[Checkpoint; Refused; Deferred] in
  (match attempt "log.scope" (fun () -> T.with_capture ~capacity:2 (fun sink ->
      show "log.emitted" (handler sink token);
      Log.Adapter.queue_lifecycle sink ~job:9L ~trace:(Some trace) Log.Adapter.Failed;
      sink)) with
   | Some (Ok (sink, (records, dropped))) ->
       show "log.records" records; show "log.dropped" dropped;
       show "log.revoked" (handler sink password);
       ignore (observe "log.event" (fun () ->
         T.expect_event records ~at:0 ~source:Log.Adapter.Http (T.Lifecycle Log.Adapter.Failed)));
       ignore (observe "log.missing" (fun () ->
         T.expect_event records ~at:5 ~source:Log.Adapter.Queue (T.Lifecycle Log.Adapter.Failed)));
       ignore (observe "log.count" (fun () ->
         T.expect_count records ~source:Log.Adapter.Queue (T.Application (Log.Error, Log.Refused)) 3))
   | Some (Error error) -> show "log.scope" error; failwith "log scope"
   | None -> failwith "log scope");
  ignore (attempt "log.raised" (fun () -> T.with_capture ~capacity:1 (fun sink ->
    ignore (handler sink url); raise Exit)));
  reached "log";
  ignore (T.with_capture ~capacity:1 (fun sink ->
    assert (handler sink token = [Log.Recorded; Log.Recorded; Log.Recorded])))

let path value = ok (Framework_core.Safe_url.of_string value)

let http env =
  let net = Eio.Stdenv.net env and clock = Eio.Stdenv.mono_clock env in
  let route name target handler =
    App.route (ok (App.public_get ~name ~path:(path target) ~reason:"sweep fixture")) handler in
  let app = ok (App.create [
    route "sweep.echo" "/echo" (fun () () -> App.text (token ^ " " ^ password ^ " " ^ url));
    route "sweep.raise" "/raise" (fun () () ->
      Option.iter (fun logger -> ignore (Log.emit logger Log.Error Log.Refused)) (App.request_logger ());
      failwith token)]) in
  ignore (observe "http.route" (fun () -> H.expect_route app ~name:token ~meth:App.Get (path "/echo")));
  let expect_all label response =
    ignore (observe (label ^ ".status") (fun () -> H.expect_status response 299));
    ignore (observe (label ^ ".text") (fun () -> H.expect_text response "different"));
    ignore (observe (label ^ ".json") (fun () -> H.expect_json response (`String token)));
    ignore (observe (label ^ ".media") (fun () -> H.expect_media_type response "application/json"));
    ignore (observe (label ^ ".redirect") (fun () -> H.expect_redirect response ~status:302 (path "/")));
    ignore (observe (label ^ ".cookie") (fun () ->
      H.expect_cookie response ~name:"fw-session"
        (Some {H.http_only=true; secure=true; same_site=Some H.Strict; cleared=false}))) in
  let serve f =
    let result, (records, dropped) = ok (Framework_test_log.with_capture ~capacity:64 (fun log_sink ->
      Eio.Switch.run (fun sw ->
        let startup, ready = Eio.Promise.create () in
        Eio.Fiber.fork_daemon ~sw (fun () ->
          ignore (Framework_http_bootstrap.run ~sw ~net ~clock ~port:0 ~log_sink
            ~on_listening:(Eio.Promise.resolve ready) app);
          `Stop_daemon);
        let port = Eio.Promise.await startup in
        ok (H.with_loopback ~net ~clock ~port f)))) in
    show "http.log" records; show "http.log_dropped" dropped;
    ignore (observe "http.log_failed" (fun () ->
      Framework_test_log.expect_count records ~source:Log.Adapter.Http (Framework_test_log.Lifecycle Log.Adapter.Failed) 1));
    ignore (observe "http.log_refused" (fun () ->
      Framework_test_log.expect_count records ~source:Log.Adapter.Http
        (Framework_test_log.Application (Log.Error, Log.Refused)) 1));
    result in
  let escaped = serve (fun client ->
    let session = H.session client in
    (match attempt "http.echo" (fun () -> H.get session (path ("/echo?token=" ^ token))) with
     | Some (Ok response) -> expect_all "http.echo" response
     | Some (Error _ as error) -> failure "http.echo" error
     | None -> ());
    (match H.get session (path "/echo") with
     | Ok response ->
         expect_all "http.body" response;
         control "http" (H.expect_text response (token ^ " " ^ password ^ " " ^ url) = Ok ())
     | Error _ -> failwith "http echo");
    (match attempt "http.raise" (fun () -> H.get session (path "/raise")) with
     | Some (Ok response) -> expect_all "http.raise" response
     | Some (Error _ as error) -> failure "http.raise" error
     | None -> ());
    let fields = ["password", password; "token", token; "url", url; token, password] in
    (match attempt "http.form" (fun () -> H.post_form session (path "/echo") fields) with
     | Some (Ok response) -> expect_all "http.form" response
     | Some (Error _ as error) -> failure "http.form" error
     | None -> ());
    Option.iter (failure "http.missing_cookie")
      (attempt "http.missing_cookie" (fun () -> H.post_form ~csrf_cookie:token session (path "/echo") fields));
    ignore (observe "http.has_cookie" (fun () -> H.has_cookie session token));
    session) in
  Option.iter (failure "http.closed")
    (attempt "http.closed" (fun () -> H.post_form escaped (path "/echo") ["password", password]));
  reached "http";
  serve (fun client ->
    let response = ok (H.get (H.session client) (path "/echo")) in
    assert (H.expect_text response password = Ok ()))

let console env =
  let clock = Eio.Stdenv.mono_clock env in
  let create executable = C.program ~mgr:(Eio.Stdenv.process_mgr env) ~clock
      ~cwd:(Eio.Stdenv.cwd env) ~executable in
  Option.iter (failure "console.relative") (attempt "console.relative" (fun () -> create token));
  let program = ok (create (Unix.realpath Sys.executable_name)) in
  let stdin = token ^ "\n" ^ password ^ "\n" ^ url ^ "\n" in
  (match attempt "console.run" (fun () -> C.run ~stdin program ["child"; token; password]) with
   | Some (Ok response) ->
       ignore (observe "console.exit" (fun () -> C.expect_exit response 0));
       ignore (observe "console.stdout" (fun () -> C.expect_stdout response "different"));
       ignore (observe "console.stderr" (fun () -> C.expect_stderr response "different"));
       ignore (observe "console.json" (fun () -> C.expect_json response (`String token)));
       ignore (observe "console.error" (fun () -> C.expect_error response ~operation:token ~code:"failed"));
       control "console" (C.expect_stdout response (stdin ^ token ^ "\n" ^ password ^ "\n") = Ok ())
   | Some (Error _) | None -> failwith "console run");
  Option.iter (failure "console.arguments")
    (attempt "console.arguments" (fun () -> C.run ~stdin program (List.init 33 (fun _ -> token))));
  Option.iter (failure "console.too_large") (attempt "console.too_large" (fun () -> C.run ~stdin program ["flood"]));
  reached "console";
  let response = ok (C.run ~stdin program ["child"]) in
  assert (C.expect_stdout response password = Ok ())

(* The doubles of outbound calls and program runs (outbound-03). A record is dumped, compared and printed; what
   only its accessors return is checked in process. The value of a secret header and the idempotency key are
   behind no accessor. Both modes run with few descriptors, so that they can use up the last one. *)
let must label = function true -> () | false -> failwith ("sweep did not reach " ^ label)
let raises label f = match f () with
  | _ -> failwith ("sweep did not reach " ^ label)
  | exception exn -> Printf.printf "EXN %s %s\n%!" label (Printexc.to_string exn); exn
let outside_test label f =
  Unix.putenv "FRAMEWORK_ENV" "production";
  Fun.protect ~finally:(fun () -> Unix.putenv "FRAMEWORK_ENV" "test") f |> failure label
(* [work] is cancelled from outside while it runs. *)
let cancelled label work =
  let exn = raises label (fun () -> Eio.Cancel.sub (fun context ->
    Eio.Fiber.both work (fun () -> Eio.Fiber.yield (); Eio.Cancel.cancel context Exit); Eio.Fiber.check ())) in
  must label (match exn with Eio.Cancel.Cancelled _ -> true | _ -> false)
(* All descriptors but [free] are used up while [work] runs. *)
let starved free work =
  let rec take taken = match Unix.openfile "/dev/null" [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 with
    | fd -> take (fd :: taken) | exception Unix.Unix_error (Unix.EMFILE, _, _) -> taken in
  let given, kept = List.partition (let left = ref free in fun _ -> decr left; !left >= 0) (take []) in
  List.iter Unix.close given;
  Fun.protect ~finally:(fun () -> List.iter Unix.close kept) work

let outbound env =
  let module O = Framework_outbound in
  let module F = Framework_outbound_fake in
  let endpoint name host = ok (O.Endpoint.declare ~name ~endpoint_class:O.Endpoint.External ~host ~port:443
    ~methods:[O.Endpoint.Get; O.Endpoint.Post] ~path_prefix:"/" ~credential_headers:["x-credential"]
    ~limits:{ max_request_body = 4096; max_response_head = 4096; max_response_headers = 16; max_response_body = 4096 }
    ~timeouts:{ resolve_ms = 1000; connect_ms = 1000; handshake_ms = 1000; idle_ms = 1000; total_ms = 9000 }
    ~retries:(O.Endpoint.Retry { attempts = 2; base_backoff_ms = 1; max_backoff_ms = 1; retry_statuses = [] })
    ~max_concurrent:2 ()) in
  let api = endpoint "api" "api.sweep.test" and other = endpoint "other" "other.sweep.test" in
  let registry = ok (O.Registry.make [api; other]) in
  let secret value = O.Request.Secret (Option.get (O.Request.secret value)) in
  let body = password ^ " " ^ url in
  let request ?(headers = []) ?idempotency_key ?(body = body) () =
    O.Request.make ~meth:O.Endpoint.Post ~path:"items" ~query:["token", token; "url", url]
      ~headers:(["authorization", secret ("Bearer " ^ hex32); "x-credential", secret hex24;
                 "x-trace", O.Request.Plain url] @ headers) ~body ?idempotency_key () in
  let call client request = O.call client O.Scope.ambient api request in
  let keyed = request ~idempotency_key:chain24 () in
  let answer = F.respond ~headers:["X-Echo", token] ~body ~status:200 in
  let dumped label calls =
    show label calls;
    List.iter (fun call -> Format.printf "DIAG %s.printed %a@." label F.pp_call call) calls;
    show (label ^ ".hash") (Hashtbl.hash calls) in
  (* Every fault, with a request that may be repeated and one that may not; the bytes of a server are sentinels too. *)
  let part = "HTTP/1.1 200 OK\r\nX-Echo: " ^ token ^ "\r\nContent-Length: 4000\r\n\r\n" ^ body in
  let faults = F.[ Connect_fails; Connect_times_out; Handshake_times_out;
    Helper_breaks_before_request; Helper_breaks_after_request; Ends_before_response;
    Silent_before_response; Silent_after part; Ends_uncleanly_after part; Drips ]
    @ List.map (fun reason -> F.Tls_refuses reason) O.Error.[ Wrong_name; Untrusted_root; Issuer_algorithm;
        Rsa_or_classical; Version; Group; Cipher; Resumption; Early_data; Helper_failed; Revoked; Alpn; Peer_aborted;
        Root_validity; Crl_stale ] in
  List.iteri (fun at fault -> List.iter (fun (kind, request) ->
    let label = Printf.sprintf "outbound.fault%d.%s" at kind in
    match attempt label (fun () -> F.with_client env registry [F.fail fault api; F.fail fault api]
        (fun client -> show label (call client request); ignore (call client request))) with
    | Some (Ok ((), calls)) -> dumped label calls
    | Some (Error error) -> show label error
    | None -> ()) ["keyed", keyed; "unkeyed", request ()]) faults;
  let scoped label ?lookups ?disabled steps run =
    match attempt label (fun () -> F.with_client env ?lookups ?disabled registry steps run) with
    | Some (Ok (handle, calls)) -> dumped label calls; Some (handle, calls)
    | Some (Error error) -> show label error; None
    | None -> None in
  ignore (scoped "outbound.malformed" [F.raw (token ^ "\r\n" ^ url ^ "\r\n\r\n") api] (fun client ->
    show "outbound.malformed" (call client (request ()))));
  ignore (scoped "outbound.refused" [] (fun client ->
    show "outbound.header" (call client (request ~headers:["cookie", O.Request.Plain token] ()));
    show "outbound.key" (call client (request ~idempotency_key:url ()));
    show "outbound.large" (call client (request ~body:(String.concat body (List.init 99 (fun _ -> token))) ()))));
  ignore (scoped "outbound.lookup" ~lookups:[api, F.Addresses ["10.0.0.1"]] [] (fun client ->
    show "outbound.address" (call client keyed)));
  let ends label expected result = show label result; must label (match result with
    | Error error -> O.Error.code error = expected | Ok _ -> false) in
  ignore (scoped "outbound.resolve_failed" ~lookups:[api, F.Lookup_fails] [] (fun client ->
    ends "outbound.resolve_failed" "resolve_failed" (call client keyed)));
  ignore (scoped "outbound.resolve_hangs" ~lookups:[api, F.Lookup_hangs] [] (fun client ->
    ends "outbound.resolve_hangs" "timeout:resolve" (call client keyed)));
  ignore (scoped "outbound.too_large" [F.respond ~body:(String.concat body (List.init 99 (fun _ -> token))) ~status:200 api]
    (fun client -> ends "outbound.too_large" "response_too_large" (call client keyed)));
  outside_test "outbound.environment" (fun () -> let result = F.with_client env registry [answer api] ignore in
    must "outbound.environment" (result = Error F.Not_test_environment); result);
  cancelled "outbound.cancelled" (fun () -> ignore (F.with_client env registry ~lookups:[api, F.Lookup_hangs] [] (fun client ->
    show "outbound.cancelled" (call client keyed); Eio.Fiber.await_cancel ())));
  let own label ?lookups steps free = match raises label (fun () -> F.with_client env ?lookups registry steps (fun client ->
      starved free (fun () -> show label (call client keyed)))) with
    | Unix.Unix_error (Unix.EMFILE, _, _) -> () | _ -> failwith label in
  own "outbound.own_lookup" ~lookups:[api, F.Lookup_hangs] [] 0;
  own "outbound.own_start" [answer api] 7;
  ignore (scoped "outbound.disabled" ~disabled:[api, O.Error.Root_invalid] [] (fun client ->
    show "outbound.disabled" (call client keyed)));
  ignore (scoped "outbound.unexpected" [] (fun client -> show "outbound.unexpected" (call client keyed)));
  ignore (scoped "outbound.left" [answer api; answer other] (fun client -> ignore (call client keyed)));
  ignore (scoped "outbound.invalid_header" [F.respond ~headers:["X", token ^ "\r\n" ^ url] ~status:200 api] ignore);
  ignore (scoped "outbound.invalid_address" ~lookups:[api, F.Addresses [token]] [] ignore);
  ignore (scoped "outbound.raised" [answer api] (fun client -> ignore (call client keyed); raise Exit));
  (match scoped "outbound.scope" [answer api] (fun client -> client, call client keyed) with
   | Some ((client, Ok response), [recorded]) ->
       show "outbound.closed" (call client keyed);
       show "outbound.equal" (try recorded = recorded with Invalid_argument _ -> false);
       let headers = F.headers recorded in
       control "outbound" (response.body = body && F.body recorded = body && contains (F.target recorded) token &&
         List.assoc "x-trace" headers = F.Plain url && List.assoc "authorization" headers = F.Redacted &&
         List.assoc "x-credential" headers = F.Redacted && F.keyed recorded &&
         not (List.exists (fun secret -> contains (F.target recorded ^ F.body recorded) secret ||
           List.exists (function _, F.Plain value -> contains value secret | _, F.Redacted -> false) headers)
           [hex32; hex24; chain24]))
   | _ -> failwith "outbound scope");
  reached "outbound";
  ignore (F.with_client env registry [answer api] (fun client ->
    match call client keyed with
    | Ok response -> assert (response.body = token)
    | Error _ -> failwith "outbound call"))

let process env =
  let module P = Framework_process in
  let module F = Framework_process_fake in
  let declare name effect_kind = ok (P.Program.declare ~name ~effect_kind ~max_concurrent:2
    ~args:P.Args.(option "--name" (text Unrestricted_line ~max_bytes:512) @@ terminator
                  @@ positional (text Unrestricted_line ~max_bytes:512) empty)
    ~limits:{ max_stdin = 4096; max_stdout = 4096; max_stderr = 4096; cpu_seconds = 1; file_bytes = 0; open_files = 8;
              address_space = 64 * 1024 * 1024 }
    ~timeouts:{ idle_ms = 1000; total_ms = 9000 } ()) in
  let reader = declare "reader" P.Program.Read_only and writer = declare "writer" P.Program.Effectful in
  let registry = ok (P.Registry.make [P.Program.Program reader; P.Program.Program writer]) in
  let input = token ^ "\n" ^ hex32 in
  let invoke ?(stdin = input) ?(value = url) program = P.invoke ~stdin program password value in
  let run runner invocation = P.run runner P.Scope.ambient invocation in
  let answer program = F.finish ~stdout:(token ^ url) ~stderr:password ~status:0 program in
  let on_end (told : P.run_end) = show "process.observer" told in
  let dumped label runs =
    show label runs;
    List.iter (fun run -> Format.printf "DIAG %s.printed %a@." label F.pp_run run) runs;
    show (label ^ ".hash") (Hashtbl.hash runs) in
  let scoped label ?disabled steps use =
    match attempt label (fun () -> F.with_runner env ?disabled ~on_end registry steps use) with
    | Some (Ok (handle, runs)) -> dumped label runs; Some (handle, runs)
    | Some (Error error) -> show label error; None
    | None -> None in
  let faults = F.[ Guard_breaks_before_start; Guard_breaks_after_start; Start_fails; Killed_by 9; Silent_after token;
                   Drips; Leaves_children ] in
  List.iteri (fun at fault -> List.iter (fun program ->
    let label = Printf.sprintf "process.fault%d" at in
    ignore (scoped label [F.fail fault program] (fun runner -> show label (run runner (invoke program)))))
    [reader; writer]) faults;
  ignore (scoped "process.exit" [F.finish ~stdout:token ~stderr:url ~status:7 reader] (fun runner ->
    show "process.exit" (run runner (invoke reader))));
  ignore (scoped "process.too_large" [F.finish ~stdout:(String.concat token (List.init 999 (fun _ -> url))) ~status:0 reader]
    (fun runner -> show "process.too_large" (run runner (invoke reader))));
  ignore (scoped "process.refused" [] (fun runner ->
    show "process.invocation" (invoke reader);
    show "process.argument" (run runner (invoke ~value:(url ^ "\n" ^ token) reader));
    show "process.input" (run runner (invoke ~stdin:(String.concat token (List.init 999 (fun _ -> url))) reader))));
  outside_test "process.environment" (fun () -> let result = F.with_runner env registry [answer reader] ignore in
    must "process.environment" (result = Error F.Not_test_environment); result);
  cancelled "process.cancelled" (fun () -> ignore (F.with_runner env ~on_end registry [answer reader] (fun runner ->
    show "process.cancelled" (run runner (invoke reader)); Eio.Fiber.await_cancel ())));
  (* The double's own exception, and no other. *)
  let own label meant work = let exn = raises label work in must label (meant exn) in
  own "process.own_start" (function Unix.Unix_error (Unix.EMFILE, _, _) -> true | _ -> false)
    (fun () -> F.with_runner env ~on_end registry [answer reader] (fun runner ->
      starved 14 (fun () -> show "process.own_start" (run runner (invoke reader)))));
  own "process.own_look" (( = ) (Failure "Framework_process_fake: the engine could not look at its files before the start of a program"))
    (fun () -> F.with_runner env ~on_end registry [answer reader] (fun runner ->
    Eio.Switch.run (fun sw ->
      let ended, end_ = Eio.Promise.create () in
      Eio.Fiber.fork ~sw (fun () -> show "process.own_look" (run runner (invoke reader)); Eio.Promise.resolve end_ ());
      starved 0 (fun () -> Eio.Promise.await ended))));
  (* What a test leaves in the runner's directory, or changes there: the double raises and removes neither. *)
  let temporary = Filename.temp_dir "fw-sweep-" "" and usual = Filename.get_temp_dir_name () in
  Filename.set_temp_dir_name temporary;
  let spoilt label meant spoil =
    own label meant (fun () -> F.with_runner env registry [] (fun _ ->
      spoil (Filename.concat temporary (Sys.readdir temporary).(0))));
    let rec clear path =
      if (Unix.lstat path).st_kind = Unix.S_DIR then begin
        Unix.chmod path 0o700; Array.iter (fun name -> clear (Filename.concat path name)) (Sys.readdir path); Unix.rmdir path
      end else Unix.unlink path in
    Array.iter (fun name -> clear (Filename.concat temporary name)) (Sys.readdir temporary) in
  let write path = Out_channel.with_open_bin path (fun out -> output_string out input) in
  spoilt "process.own_left" (function Unix.Unix_error ((Unix.ENOTEMPTY | Unix.EEXIST), _, _) -> true | _ -> false) (fun directory -> write (Filename.concat directory token));
  spoilt "process.own_changed" (( = ) (Failure "Framework_process_fake: a file of the double was changed, and is left where it is")) (fun directory ->
    let guard = Filename.concat directory ".guard" in Unix.unlink guard; write guard);
  Filename.set_temp_dir_name usual; Unix.rmdir temporary;
  ignore (scoped "process.disabled" ~disabled:[P.Program.Program reader, P.Error.Digest_mismatch] [] (fun runner ->
    show "process.disabled" (run runner (invoke reader))));
  ignore (scoped "process.unexpected" [] (fun runner -> show "process.unexpected" (run runner (invoke reader))));
  ignore (scoped "process.left" [answer reader; answer writer] (fun runner -> ignore (run runner (invoke reader))));
  ignore (scoped "process.invalid" [F.finish ~stdout:token ~status:256 reader] ignore);
  ignore (scoped "process.raised" [answer reader] (fun runner -> ignore (run runner (invoke reader)); raise Exit));
  (match scoped "process.scope" [answer reader] (fun runner -> runner, run runner (invoke reader)) with
   | Some ((runner, Ok result), [recorded]) ->
       show "process.closed" (run runner (invoke reader));
       show "process.equal" (try recorded = recorded with Invalid_argument _ -> false);
       control "process" (result.stdout = token ^ url && result.stderr = password && F.input recorded = input &&
         F.arguments recorded = ["--name=" ^ password; "--"; url])
   | _ -> failwith "process scope");
  reached "process";
  ignore (F.with_runner env registry [answer reader] (fun runner ->
    match run runner (invoke reader) with
    | Ok result -> assert (result.stdout = password)
    | Error _ -> failwith "process run"))

let () =
  match Array.to_list Sys.argv with
  | [_; "queue"] -> queue ()
  | [_; "event"] -> event ()
  | [_; "mail"] -> mail ()
  | [_; "log"] -> log ()
  | [_; "http"] -> Eio_main.run http
  | [_; "console"] -> Eio_main.run console
  | [_; "outbound"] -> Eio_main.run outbound
  | [_; "process"] -> Eio_main.run process
  | _ -> invalid_arg "sweep fixture mode"
