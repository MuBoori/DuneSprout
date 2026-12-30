open Framework_http_internal
module A = Account_service
module R = A.Recipient
module F = Account_service_fixture
module N = Framework_notifications
module Pg = Framework_db.Postgres
let ( let* ) = Result.bind
let ok = function Ok value -> value | Error _ -> failwith "recipient fixture setup"
let classify = function
  | Ok None -> "absent" | Ok (Some (item:N.item)) -> (match item.state with Read -> "read" | Unread -> "unread")
  | Error N.Denied -> "denied" | Error Closed -> "closed" | Error _ -> "unavailable"
let pause () = print_endline "READY"; if read_line () <> "CONTINUE" then failwith "unrecognized fixture control"

let exercise env account_pool pool tokens passwords dummy =
  let admission = ok (Admission.of_pool account_pool) in
  let server = ok (A.create ~pool:account_pool ~admission ~token_runtime:tokens ~password_runtime:passwords ~dummy) in
  let session = Sys.getenv "FW_FIXTURE_SESSION" and csrf = Sys.getenv "FW_FIXTURE_CSRF" in
  let action = Sys.argv.(1) and id = Option.get (N.id_of_string Sys.argv.(2)) in
  let publication = List.mem action ["publish";"publication"] in
  let meth = if List.mem action ["get";"escape";"get-change";"target-read"] then "GET" else "POST" in
  let origin = if action="foreign-origin" then "http://foreign.example" else "http://127.0.0.1:54321" in
  let field = if action="bad-csrf" then String.make 43 'A' else csrf in
  let content_type = if action = "target-post-read" then "application/json" else "application/x-www-form-urlencoded" in
  let headers = ["cookie","fw-dev-session=" ^ session ^ "; fw-dev-csrf=" ^ csrf;
    "origin",origin; "content-type",content_type] in
  let body = if meth="GET" then "" else if publication then
      "_token=" ^ field ^ "&request=" ^ Sys.argv.(3) ^ "&content=" ^ Sys.argv.(4)
    else if action = "target-post-read" then Printf.sprintf {|{"_token":"%s","input":"sentinel"}|} field
    else "_token=" ^ field ^ "&id=" ^ N.id_to_string id in
  let result = ref "no-authority" and expired = ref (fun () -> ()) in
  let wire = F.with_request (Eio.Stdenv.mono_clock env) server tokens ~meth ~path:"/inbox" ~headers ~body
    (fun service scope attempt input ->
      let reply () = Ok (Reply.unchanged_cookies attempt (fun () -> Ok (F.B.clean_redirect F.clean_target))) in
      let sentinel _ = result := "callback"; reply () in
      if action = "target-read" then (
        let* decoded = A.Input.recipient_read scope attempt input in
        R.with_reader ~pool service scope attempt decoded sentinel)
      else if action = "target-post-read" then (
        let schema = Framework_core.Structured_json.string ~max_bytes:16 () in
        let* decoded,_ = A.Input.recipient_json ~schema scope attempt input in
        R.with_post_reader ~pool service scope attempt decoded sentinel)
      else if action = "target-change" then (
        let* decoded,_ = A.Input.recipient_change ~expected:["id"] scope attempt input in
        R.with_change ~pool service scope attempt decoded sentinel)
      else if action="get" || action="escape" then (
        let* decoded = A.Input.recipient_read scope attempt input in
        R.with_reader ~pool service scope attempt decoded (fun grant ->
          expired := (fun () -> assert (R.run grant (fun _ -> Ok ()) = Error Framework_db.Error.Closed));
          Eio.Switch.run (fun sw ->
            let foreign = Eio.Fiber.fork_promise ~sw (fun () -> R.run grant (fun _ -> Ok ())) in
            assert (Eio.Promise.await_exn foreign = Error Framework_db.Error.Closed));
          Notice_account.with_inbox ~pool grant (fun inbox -> result := classify (N.get inbox id));
          reply ()))
      else if publication then (
        let* decoded,fields = A.Input.recipient_change ~expected:["request";"content"] scope attempt input in
        let request = Option.get (N.request_id_of_string (List.assoc "request" fields)) in
        let content = Option.get (Notice_capability.decode (List.assoc "content" fields)) in
        R.with_change ~pool service scope attempt decoded (fun grant ->
          let registry = ok (Queue_bootstrap.registry [Declare Notice_plan.job] Notice_effects.bindings) in
          let service = ok (Notice_publisher.bind ~pool ~runtime:tokens registry) in
          Notice_publisher.with_sender service grant (fun sender ->
            let response = if action="publish" then Result.map Option.some (N.publish sender request content)
              else N.publication sender request content in
            result := (match response with Ok None -> "absent" | Ok (Some id) -> N.id_to_string id
              | Error Full -> "full" | Error Conflict -> "conflict" | Error Commit_unknown -> "commit_unknown"
              | Error Indeterminate -> "indeterminate" | Error Denied -> "denied"
              | Error Closed -> "closed" | Error Invalid_input -> "invalid" | Error Unavailable -> "unavailable"));
          reply ()))
      else (
        let* decoded,fields = A.Input.recipient_change ~expected:["id"] scope attempt input in
        let id = Option.get (N.id_of_string (List.assoc "id" fields)) in
        R.with_change ~pool service scope attempt decoded (fun grant ->
          if action="park" then pause ();
          if action="late" || action="unverified" then (
            let outcome = R.run grant (fun work ->
              if action="unverified" then Pg.Work.with_access ~pool work (fun access ->
                Notice_inbox.mark_read access ~recipient_id:1L id)
              else
                let* () = R.with_owner ~pool ~work grant (fun ~recipient_id ->
                  Pg.Work.with_access ~pool work (fun access -> Notice_inbox.mark_read access ~recipient_id id)) in
                pause (); Ok ()) in
            result := (match outcome with Error Framework_db.Error.Not_found -> "denied"
              | Error Closed -> "closed" | Ok () -> "ok" | Error _ -> "unavailable"))
          else Notice_account.with_marker ~pool grant (fun marker ->
            result := (match N.mark_read marker id with Ok () -> "ok" | Error Denied -> "denied"
                       | Error _ -> "unavailable"));
          reply ()))) in
  !expired ();
  let status = List.nth (String.split_on_char ' ' wire.head) 1 in
  if String.starts_with ~prefix:"target-" action && status = "403" then
    assert (wire.body = "Forbidden");
  Printf.printf "%s %s\n" status !result

let () = Eio_main.run @@ fun env ->
  let local user name = ok (Pg.Config.local_runtime ~user ~uri:(Sys.getenv name) ()) in
  let a = local "framework_account"
    (if Sys.getenv_opt "FW_TEST_ACCOUNT_PROXY_URI" = None then "FRAMEWORK_TEST_ACCOUNT_URI" else "FW_TEST_ACCOUNT_PROXY_URI") in
  let n = local "framework_notice_app" "FW_TEST_NOTICE_URI" in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let runtime = Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 ~max_waiting:2 in
  ok (runtime (fun tokens -> runtime (fun passwords ->
    let* input = Framework_crypto.Password.input "disposable fixture" in
    let* dummy = Framework_crypto.Password.hash passwords input in
    ok (Pg.with_pool ~stdenv a (fun account -> Pg.with_pool ~stdenv n (fun pool ->
      exercise env account pool tokens passwords dummy; Ok ()))); Ok ())))
