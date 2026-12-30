open Framework_db
open Framework_http_internal
module S = Account_service
module F = Account_service_fixture
let ( let* ) = Result.bind
let get = function Ok x -> x | Error e -> failwith (Error.message e)

let worker env config pool token_runtime password_runtime dummy =
  let* admission = Admission.of_pool pool in
  let* server = S.create ~pool ~admission ~token_runtime ~password_runtime ~dummy in
  let clock = Eio.Stdenv.mono_clock env in
  let request = F.with_request clock server token_runtime ~path:"/login" ~headers:[] ~body:"" ~meth:"GET" in
  let reader = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:8192 in
  let status (wire : Reply.wire) = List.nth (String.split_on_char ' ' wire.head) 1 in
  let version =
    let module G = Account_model.Session_gate in
    Query.find G.table ~params:(Sql_type.scalar Sql_type.int64) (Query.field G.version)
      ~where:(Query.equal G.key (Query.param Sql_type.int64)) in
  let unrelated () = Postgres.use pool (fun s -> Postgres.find_opt s version 1L) in
  let provider_test ~first =
    let count = ref 0 in
    let probe () =
      Eio.Switch.run (fun sw -> Eio.Fiber.fork ~sw (fun () ->
        assert (unrelated () = Ok (Some 1L)); incr count)) in
    let wire = F.with_request clock server token_runtime ~path:"/login" ~body:"" ~meth:"GET"
        ~headers:(if first then [] else ["cookie", F.pair]) (fun service scope attempt input ->
      let* decoded = S.Input.form_get scope attempt input in
      let* result = F.observe_token_calls probe (fun () -> S.login_form service scope attempt decoded) in
      Ok (F.plan attempt result)) in
    status wire ^ " " ^ string_of_int !count in
  let lifetime () =
    let parked, handoff = Eio.Promise.create () and tested, finished = Eio.Promise.create () in
    let old = ref None and stale = ref None and probes = ref 0 and exports = ref 0 in
    let guarded fn = F.observe_token_calls (fun () -> incr probes) fn in
    let before_entry scope = Scope.fork_handler_daemon scope (fun () ->
      let test = Eio.Promise.await parked in
      let rejected = guarded test in
      Eio.Promise.resolve finished rejected; `Stop_daemon) in
    let wire = F.with_request ~before_entry ~on_export:(fun () -> incr exports)
        clock server token_runtime ~path:"/login" ~headers:[] ~body:"" ~meth:"GET"
        (fun service scope attempt input ->
          let* decoded = S.Input.form_get scope attempt input in
          let service_call () = S.login_form service scope attempt decoded in
          let decode () = S.Input.form_get scope attempt input in
          let test () = F.invalid decode && F.invalid service_call in
          stale := Some test; old := Some attempt;
          Eio.Promise.resolve handoff test;
          assert (Eio.Promise.await tested);
          let cancelled = Eio.Cancel.sub (fun cc ->
            Eio.Cancel.cancel cc Exit;
            match guarded service_call with
            | exception Eio.Cancel.Cancelled _ -> true | _ -> false) in
          assert cancelled;
          let plan = Reply.unchanged_cookies attempt (fun () -> Ok (F.B.clean_redirect F.clean_target)) in
          assert (guarded test);
          Ok plan) in
    assert (status wire = "303" && guarded (Option.get !stale));
    let wire = request (fun _ scope attempt input ->
      assert (guarded (Option.get !stale));
      assert (F.invalid (fun () -> S.Input.form_get scope (Option.get !old) input));
      Reply.check_browser_reservation scope attempt;
      Ok (Reply.unchanged_cookies attempt (fun () -> Ok (F.B.clean_redirect F.clean_target)))) in
    if status wire = "303" && !probes = 0 && !exports = 0 then "PASS" else "FAIL" in
  (* The observer sends this frame only after independently witnessing the SQL
     wait. Both fibers inherit the same live browser entry and reservation. *)
  let waiting_request ~home =
    let proofs = ref 0 and exports = ref 0 in
    let wire = F.with_request clock server token_runtime ~on_export:(fun () -> incr exports)
        ~path:(if home then "/account" else "/login") ~body:"" ~meth:"GET"
        ~headers:(if home then ["cookie", F.pair] else []) (fun service scope attempt input ->
      let perform () =
        let* approved = if home then
            let* decoded = S.Input.home_get scope attempt input in
            Result.map (fun form -> S.Form form) (S.home service scope attempt decoded)
          else
            let* decoded = S.Input.form_get scope attempt input in
            S.login_form service scope attempt decoded in
        incr proofs; Ok (F.plan attempt approved) in
      let synchronize () =
        match Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. (fun () -> Eio.Buf_read.line reader) with
        | "LIVE" -> Reply.check_browser_reservation scope attempt; print_endline "LIVE"
        | "SPEND" ->
            ignore (Reply.unchanged_cookies attempt (fun () -> Ok (F.B.clean_redirect F.clean_target)));
            assert (F.invalid (fun () -> Reply.check_browser_reservation scope attempt));
            print_endline "SPENT"
        | _ -> failwith "expected observer frame" in
      fst (Eio.Fiber.pair perform synchronize)) in
    Printf.sprintf "%s %d %d" (status wire) !proofs !exports in
  let command = function
    | "DEADLINES" -> Account_unknown_count.deadlines ()
    | "UNKNOWN-COUNT" -> Account_unknown_count.read ()
    | action when String.starts_with ~prefix:"LOGIN" action || String.starts_with ~prefix:"LOGOUT" action ->
        Test_account_transactions.run ~clock ~server ~tokens:token_runtime ~pool
          ~read_frame:(fun () -> Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. (fun () -> Eio.Buf_read.line reader))
          ~unrelated:(fun () -> unrelated () = Ok (Some 1L)) action
    | "WAIT-HOME" -> waiting_request ~home:true
    | "WAIT-ISSUE" -> waiting_request ~home:false
    | "PROOFS" ->
        let prior = ref None in
        ignore (request (fun _ _ attempt _ -> prior := Some attempt; Error Reply.Denied));
        let check ~home ~headers expected_status =
          let after = ref None in
          let wire = F.with_request clock server token_runtime ~path:(if home then "/account" else "/login")
              ~body:"" ~meth:"GET" ~headers (fun service scope attempt input ->
            let* result = if home then
                let* decoded = S.Input.home_get scope attempt input in
                Result.map (fun form -> S.Form form) (S.home service scope attempt decoded)
              else
                let* decoded = S.Input.form_get scope attempt input in S.login_form service scope attempt decoded in
            let view selected = match result with
              | S.Issued receipt -> ignore (S.issue_view selected receipt)
              | S.Form form -> ignore (S.form_view selected form)
              | S.Redirect redirect -> ignore (S.redirect_view selected redirect) in
            assert (F.invalid (fun () -> view (Option.get !prior)));
            view attempt; after := Some (fun () -> view attempt);
            let plan = F.plan attempt result in
            assert (F.invalid (fun () -> view attempt));
            Ok plan) in
          assert (status wire = expected_status && F.invalid (Option.get !after)) in
        check ~home:false ~headers:[] "303";
        check ~home:false ~headers:["cookie",F.pair] "303";
        check ~home:true ~headers:["cookie",F.pair] "200";
        "PASS"
    | "LIFETIME" -> lifetime ()
    | "MIXED" | "UNRELATED" as action ->
        let cookie = if action = "MIXED" then
          "fw-dev-session=" ^ F.vector ^ "; fw-dev-csrf=B" ^ String.sub F.vector 1 42
          else "theme=dark; empty=; lang=\"en\"" in
        F.with_request clock server token_runtime ~path:"/login" ~body:"" ~meth:"GET"
          ~headers:["cookie",cookie] (fun service scope attempt input ->
            let* decoded = S.Input.form_get scope attempt input in
            Result.map (F.plan attempt) (S.login_form service scope attempt decoded)) |> status
    | "ISSUE-FAULT" ->
        let receipts = ref 0 and exports = ref 0 in
        let wire = F.with_request ~on_export:(fun () -> incr exports)
          clock server token_runtime ~path:"/login" ~body:"" ~meth:"GET" ~headers:[]
          (fun service scope attempt input ->
            let* decoded = S.Input.form_get scope attempt input in
            let* result = S.login_form service scope attempt decoded in
            incr receipts; Ok (F.plan attempt result)) in
        Printf.sprintf "%s %d %d" (status wire) !receipts !exports

    | "CANCEL-AFTER-CHARGE" ->
        let probes = ref 0 and exports = ref 0 in
        let cancelled =
          try
            Eio.Cancel.sub (fun context -> ignore (F.with_request ~on_export:(fun () -> incr exports)
              clock server token_runtime ~path:"/login" ~headers:[] ~body:"" ~meth:"GET"
              (fun service scope attempt input ->
                let* decoded = S.Input.form_get scope attempt input in
                let* result = F.observe_token_calls (fun () ->
                  incr probes; Eio.Cancel.cancel context Exit) (fun () ->
                    S.login_form service scope attempt decoded) in
                Ok (F.plan attempt result))));
            false
          with Eio.Cancel.Cancelled Exit -> true in
        if cancelled && !probes = 1 && !exports = 0 then "CANCELLED" else "FAIL"
    | "QUOTA" ->
        let wire = request (fun service scope attempt input ->
          let* decoded = S.Input.form_get scope attempt input in
          Result.map (F.plan attempt) (S.login_form service scope attempt decoded)) in
        let hint = List.filter_map (fun line ->
          let prefix = "retry-after: " in
          if String.starts_with ~prefix line then
            Some (int_of_string (String.trim (String.sub line (String.length prefix)
                                                  (String.length line - String.length prefix))))
          else None) (String.split_on_char '\n' wire.head) in
        (match status wire, hint with
         | "429", [seconds] when seconds >= 1 && seconds <= 60 -> "LIMITED"
         | _ -> "FAIL")
    | "PROBE-ISSUE" -> provider_test ~first:true
    | "PROBE-PAIR" -> provider_test ~first:false
    | "HELD" ->
        get (Postgres.use pool (fun _ ->
          Eio.Switch.run (fun sw ->
            let pending = Eio.Fiber.fork_promise ~sw unrelated in
            assert (Eio.Promise.await_exn pending = Error Error.Timeout));
          Ok ()));
        assert (unrelated () = Ok (Some 1L)); "BLOCKED"
    | "REOPEN" ->
        (match S.create ~pool ~admission ~token_runtime ~password_runtime ~dummy with
         | Ok _ -> "OPEN" | Error Error.Invalid_config -> "CONFIG" | Error _ -> "UNAVAILABLE")
    | "FOREIGN-POOL" ->
        get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun other ->
          Postgres.use other (fun _ ->
            (* This one-slot pool cannot service a validation query. *)
            match Admission.validate_pool admission other with
            | Error Error.Invalid_config -> Ok "REJECTED" | _ -> Ok "ACCEPTED")))

    | "GET" -> request (fun service scope attempt input ->
        let* decoded = S.Input.form_get scope attempt input in
        let result = S.login_form service scope attempt decoded in
        (match result with Error _ -> () | Ok _ ->
          assert (F.invalid (fun () -> S.login_form service scope attempt decoded)));
        (match result with
         | Ok (S.Issued receipt) ->
             let _, _, _, token, csrf = S.issue_view attempt receipt in
             let digest token = Framework_crypto.Token.digest token_runtime token |> Result.get_ok |>
               Framework_crypto.Token.digest_to_string in
             let q = let module R = Account_model.Session in
               let text = Sql_type.text ~max_bytes:43 () in
               Query.find R.table ~params:(Sql_type.scalar text) (Query.field R.csrf_digest)
                 ~where:(Query.equal R.digest (Query.param text)) in
             let session_digest = digest token and csrf_digest = digest csrf in
             assert (get (Postgres.use pool (fun s -> Postgres.find_opt s q session_digest)) = Some csrf_digest)
         | _ -> ());
        Result.map (F.plan attempt) result) |> status
    | "FIELDS" -> F.decoder_cases clock server token_runtime
    | "HOME" | "PAIR" as action ->
        let home = action = "HOME" in
        let wire = F.with_request clock server token_runtime ~meth:"GET" ~body:""
            ~headers:["cookie", F.pair] ~path:(if home then "/account" else "/login")
            (fun service scope attempt input ->
              if home then
                let* decoded = S.Input.home_get scope attempt input in
                let* form = S.home service scope attempt decoded in Ok (F.plan_form attempt form)
              else
                let* decoded = S.Input.form_get scope attempt input in
                Result.map (F.plan attempt) (S.login_form service scope attempt decoded)) in
        let contains value text = List.exists (String.starts_with ~prefix:value) (String.split_on_char '\n' text) in
        assert (not (contains "set-cookie:" wire.head));
        if status wire = "200" then (
          let action = if home then "/logout" else "/login" in
          assert (String.split_on_char '"' wire.body |> List.mem action);
          assert (String.split_on_char '"' wire.body |> List.mem F.vector));
        status wire
    | "RESERVATION" ->
        let prior = ref None in
        ignore (request (fun _ scope attempt _ ->
          Reply.check_browser_reservation scope attempt; prior := Some attempt; Error Reply.Denied));
        let rejected = ref false in
        ignore (request (fun _ scope attempt input ->
          Reply.check_browser_reservation scope attempt;
          rejected := F.invalid (fun () -> S.Input.form_get scope (Option.get !prior) input);
          Error Reply.Denied));
        if !rejected then "REJECTED" else "ACCEPTED"
    | "CONTROL" ->
        (match Admission.reserve_form admission ~peer:(Option.get (Admission.peer_of_ipv4 "abcd")) with
         | Ok Admission.Admitted -> "ADMIT" | _ -> "FAIL")
    | _ -> failwith "unknown fixture command" in
  let rec loop () =
    match Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 45. (fun () -> Eio.Buf_read.line reader)
          |> String.split_on_char ' ' with
    | ["STOP"] -> Ok ()
    | [id; action] -> Printf.printf "%d %s\n%!" (int_of_string id) (command action); loop ()
    | _ -> failwith "bad frame" in
  print_endline "READY"; loop ()

let () = Eio_main.run @@ fun env ->
  let socket = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  if Sys.getenv "FRAMEWORK_ENV" <> "test" || Filename.basename socket <> "socket" ||
      Filename.dirname (Filename.dirname socket) <> "/tmp" ||
      not (String.starts_with ~prefix:"fwpg-" (Filename.basename (Filename.dirname socket))) then
    failwith "expected private test cluster";
  let socket = match Sys.getenv_opt "FRAMEWORK_TEST_ACK_GATE" with
    | None -> socket
    | Some "owned" -> Filename.concat (Filename.dirname socket) "ack"
    | Some _ -> failwith "invalid owned gate" in
  let uri = Uri.make ~scheme:"postgresql" ~host:"" ~path:"/" ~query:[
    "host", [socket]; "user", ["framework_account"]; "dbname", ["framework_test"]] () in
  let lock_timeout_ms, statement_timeout_ms =
    match Array.to_list Sys.argv with
    | [_; "--expiry-proof"] -> 8000, 10000
    | [_] -> 1000, 3000
    | _ -> failwith "unexpected test worker arguments" in
  let config = get (Postgres.Config.runtime ~max_connections:1 ~checkout_timeout:1.
      ~lock_timeout_ms ~statement_timeout_ms ~uri:(Uri.to_string uri) ()) in
  let runtime = Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 in
  Result.get_ok (runtime ~max_waiting:8 (fun tokens -> runtime ~max_waiting:2 (fun passwords ->
    let* input = Framework_crypto.Password.input "disposable dummy" in
    let* dummy = Framework_crypto.Password.hash passwords input in
    get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
      worker env config pool tokens passwords dummy)); Ok ())))
