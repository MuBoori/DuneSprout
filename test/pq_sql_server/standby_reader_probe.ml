module O = Framework_db_pq_operator
module R = O.Standby_reader
module Q = Framework_db.Query
module S = Framework_db.Sql_type
module E = Framework_db.Error

let ok = function Ok value -> value | Error _ -> exit 2

let profile role system_identifier server_ca_spki reader_ca_spki =
  let declaration : R.declaration =
    { standby_host = String.make 32 '2'; app_host = String.make 32 '3';
      standby_address = "172.30.249.11"; app_address = "172.30.249.12"; port = 5432;
      system_identifier; server_dns = "standby-reader.db.test"; server_ca_spki;
      reader_role = role; database = "postgres"; reader_cn = "qualification-replica";
      reader_ca_spki; evidence = String.make 96 'e' } in
  ok (R.approve ~expected:(ok (R.fingerprint declaration)) declaration)

let text = S.text ~max_bytes:32 ()
let table = Q.table "fw_guard_observation"
let marker = Q.column table "marker" text
let query = Q.Read.find table ~params:(S.scalar text) (Q.field marker)
    ~where:(Q.equal marker (Q.param text))
let rows = Q.Read.select table ~params:(S.scalar text) (Q.field marker)
    ~where:(Q.equal marker (Q.param text)) ~order_by:[Q.asc marker] ~limit:2

let blocked =
  let table = Q.table "fw_v5_rotation_wait" in
  Q.Read.find table ~params:S.unit (Q.field (Q.column table "marker" text)) ~where:Q.all

let check stage expected got = if got <> expected then failwith stage

let qualification env command ~helper ~socket_parent ~profile ~revoked_through ~old ~renewed ~next =
  let control = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  let clock = Eio.Stdenv.clock env in
  let wait command =
    check "control command" command
      (Eio.Time.with_timeout_exn clock 15. (fun () -> Eio.Buf_read.line control)) in
  let read reader = check "authorized marker" (Ok (Some "qualified")) (R.find_opt reader query "qualified") in
  let unavailable reader =
    check "find on an inactive reader" (Error E.Closed) (R.find_opt reader query "qualified");
    check "collect on an inactive reader" (Error E.Closed) (R.collect reader rows "qualified") in
  let result = R.with_reader env ~helper ~socket_parent ~profile ~revoked_through (fun reader ->
    if command = "restart" then (
      unavailable reader;
      check "initial bundle below restart floor" (Error O.Superseded) (R.activate reader old);
      check "renewed bundle at restart floor" (Error O.Superseded) (R.activate reader renewed);
      unavailable reader;
      print_endline "restart-refused";
      wait "approve-next";
      check "generation above restart floor" (Ok ()) (R.activate reader next);
      read reader;
      print_endline "restart-ready";
      wait "finish"
    ) else (
      check "initial activation" (Ok ()) (R.activate reader old);
      read reader;
      print_endline "initial-ready";
      wait "renew";
      check "renewal activation" (Ok ()) (R.activate reader renewed);
      read reader;
      check "initial bundle after renewal" (Error O.Superseded) (R.activate reader old);
      print_endline "renewed-ready";
      wait "start-read";
      Eio.Switch.run (fun sw ->
        let active = Eio.Fiber.fork_promise ~sw (fun () -> R.find_opt reader blocked ()) in
        wait "revoke";
        check "read completed before revocation" false (Eio.Promise.is_resolved active);
        check "active revocation" (Ok ()) (R.revoke reader ~through:2L);
        (match Eio.Promise.await_exn active with
         | Error (E.Database | E.Closed) -> ()
         | Error _ | Ok _ -> failwith "revoked read did not terminate with connection loss"));
      print_endline "revoked";
      wait "reuse";
      unavailable reader;
      check "initial bundle after revocation" (Error O.Superseded) (R.activate reader old);
      check "renewed bundle after revocation" (Error O.Superseded) (R.activate reader renewed);
      unavailable reader)) in
  check "reader lifecycle cleanup" (Ok ((), O.Clean)) result;
  print_endline "clean"

(* postgres-04 P5: generation n+1 switches new admissions and keeps admitted old work for up to
   5 s. A short read admitted on the first generation is reported in flight or resolved when the
   renewal's activation returns, and completes after it; a long read admitted on the second ends by
   the reader's 2 s statement timeout, and its delay after the third's activation and its error kind
   are reported. The 5 s bound itself is not reached (spec Amendment 10).
   Revoking through the third leaves the reader closed. The harness observes Host B in between. *)
let window env ~helper ~socket_parent ~profile ~first ~renewed ~next =
  let control = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  let clock = Eio.Stdenv.clock env in
  let wait command =
    check "window control" command (Eio.Time.with_timeout_exn clock 30. (fun () -> Eio.Buf_read.line control)) in
  let read reader = check "window marker" (Ok (Some "qualified")) (R.find_opt reader query "qualified") in
  let short_view =
    let table = Q.table "fw_p5_window_short" in
    Q.Read.find table ~params:S.unit (Q.field (Q.column table "marker" text)) ~where:Q.all in
  let result = R.with_reader env ~helper ~socket_parent ~profile ~revoked_through:0L (fun reader ->
    check "first activation" (Ok ()) (R.activate reader first);
    read reader;
    print_endline "window-first";
    wait "short";
    Eio.Switch.run (fun sw ->
      let started = Eio.Time.now clock in
      let short = Eio.Fiber.fork_promise ~sw (fun () -> R.find_opt reader short_view ()) in
      wait "renew";
      check "short read finished before the renewal" false (Eio.Promise.is_resolved short);
      check "renewal activation" (Ok ()) (R.activate reader renewed);
      (* Review I-2: whether the short read was still running when generation 2 took over. *)
      Printf.printf "window-renewed %s %.2f\n%!"
        (if Eio.Promise.is_resolved short then "resolved" else "in-flight") (Eio.Time.now clock -. started);
      read reader;
      let kept = match Eio.Promise.await_exn short with Ok (Some marker) -> marker | _ -> "lost" in
      print_endline ("window-kept " ^ kept));
    wait "long";
    Eio.Switch.run (fun sw ->
      let long = Eio.Fiber.fork_promise ~sw (fun () -> R.find_opt reader blocked ()) in
      wait "next";
      check "long read finished before the next activation" false (Eio.Promise.is_resolved long);
      check "next activation" (Ok ()) (R.activate reader next);
      let activated = Eio.Time.now clock in
      print_endline "window-next";
      let kind = function
        | E.Database -> "database" | E.Closed -> "closed" | E.Timeout -> "timeout" | E.Busy -> "busy"
        | _ -> "other" in
      match Eio.Promise.await_exn long with
      | Error error ->
          Printf.printf "window-cut %.1f %s\n%!" (Eio.Time.now clock -. activated) (kind error)
      | Ok _ -> failwith "the long read was not cut");
    read reader;
    wait "revoke";
    check "revocation through the third generation" (Ok ()) (R.revoke reader ~through:3L);
    check "find after revocation" (Error E.Closed) (R.find_opt reader query "qualified");
    check "third generation after revocation" (Error O.Superseded) (R.activate reader next);
    print_endline "window-revoked") in
  check "window cleanup" (Ok ((), O.Clean)) result;
  print_endline "clean"

module F = R.Floor_store
module P = Framework_db.Postgres

let floor_authority () =
  ok (F.authority ~system_identifier:(Sys.getenv "FW_V5_FLOOR_SYSTEM")
    ~database_oid:(Int64.of_string (Sys.getenv "FW_V5_FLOOR_DATABASE_OID")))

let retained env operation ~helper ~socket_parent ~profile first renewed next =
  let floor_reader = ok (F.reader ~authority:(floor_authority ())
    ~login:(Sys.getenv "FW_V5_FLOOR_LOGIN") ~uri:(Sys.getenv "FW_V5_FLOOR_URI")) in
  let held = Q.table "fw_v5_floor_wait" in
  let held_query = Q.Read.find held ~params:S.unit (Q.field (Q.column held "marker" text)) ~where:Q.all in
  let command = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  let expect command_expected =
    let line = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 15. (fun () -> Eio.Buf_read.line command) in
    check "retained fixture control" command_expected line in
  let result = R.with_retained_reader env ~helper ~socket_parent ~profile ~floor_reader (fun reader ->
    let generation = if operation = "retained-raise" then first else (
      check "persisted floor admitted the first generation" (Error O.Superseded) (R.activate reader first);
      print_endline "retained-stale";
      expect "renew";
      renewed) in
    if operation = "retained-warm" then (
      check "warming generation published after durable cutoff" (Error O.Superseded) (R.activate reader generation);
      check "warming backend opened business reads" (Error E.Closed) (R.find_opt reader query "qualified");
      print_endline "retained-warm-refused")
    else begin
    check "retained generation activation" (Ok ()) (R.activate reader generation);
    let stdenv = (env :> Caqti_eio.stdenv) in
    (* The private helper parent has no PostgreSQL socket of its own. An
       unintended primary read cannot make this witness pass. *)
    let unused_primary = Uri.(make ~scheme:"postgresql" ~path:"/" ~query:[
      "host", [socket_parent]; "user", ["unused_primary"]; "dbname", ["postgres"]] () |> to_string) in
    let routed_checks = P.with_pool ~stdenv (ok (P.Config.runtime ~uri:unused_primary ())) (fun primary ->
      let router = ok (R.read_router ~primary ~standby:reader) in
      let routed query params = P.Read_router.find_opt ~consistency:P.Read_router.May_lag router query params in
      check "retained direct read" (Ok (Some "qualified")) (R.find_opt reader query "qualified");
      check "retained collect" (Ok ["qualified"]) (R.collect reader rows "qualified");
      check "retained routed read" (Ok (Some "qualified")) (routed query "qualified");
      print_endline "retained-ready";
      if operation = "retained-cleanup" then (
        expect "revoke-local";
        check "local revocation should observe the blocked cleanup"
          (Error O.Cleanup_failed) (R.revoke reader ~through:2L);
        let activation = R.activate reader next in
        if activation = Ok () then print_endline "retained-cleanup-admitted";
        check "higher generation after failed local cleanup" (Error O.Unavailable) activation;
        check "read after failed local cleanup" (Error E.Closed) (routed query "qualified"))
      else if operation <> "retained-reopen" then (
        expect "start";
        let blocked = if operation = "retained-raise" then R.find_opt reader held_query () else routed held_query () in
        check "postcheck released the provisional row" (Error E.Closed) blocked;
        print_endline "retained-withheld";
        expect "reuse";
        check "retained direct read after cutoff" (Error E.Closed) (R.find_opt reader query "qualified");
        check "retained collect after cutoff" (Error E.Closed) (R.collect reader rows "qualified");
        check "retained router after cutoff" (Error E.Closed) (routed query "qualified");
        let expected = if operation = "retained-raise" then Error O.Superseded else Error O.Unavailable in
        check "retained reactivation after cutoff" expected (R.activate reader generation));
      Ok ()) in
    ok routed_checks
    end) in
  if operation = "retained-cleanup" then (
    check "retained dirty cleanup" (Ok ((), O.Failed)) result;
    print_endline "retained-cleanup-refused")
  else (
    check "retained cleanup" (Ok ((), O.Clean)) result;
    print_endline "retained-clean")

let () =
  Eio_main.run @@ fun env ->
  match Array.to_list Sys.argv with
  | [_; "project"; role; system; server; reader] ->
    let opened = R.stage_server (profile role system server reader) in
    Printf.printf "%s\n%s\n%s" opened.sha384 opened.enrollment_sha384 opened.snapshot
  | [_; "floor-raise"; role; system; server; client; requested] ->
    let writer = ok (F.writer ~authority:(floor_authority ())
      ~login:(Sys.getenv "FW_V5_FLOOR_LOGIN") ~uri:(Sys.getenv "FW_V5_FLOOR_URI")) in
    let floor = ok (F.raise_to ~stdenv:(env :> Caqti_eio.stdenv) writer
      ~profile:(profile role system server client) ~requested:(Int64.of_string requested)) in
    print_endline (Int64.to_string floor)
  | [_; ("retained-raise" | "retained-loss" | "retained-reopen" | "retained-cleanup" | "retained-warm" as operation);
     role; system; server; client; helper; socket_parent;
     first; first_sha; second; second_sha; third; third_sha] ->
    let first = ok (O.generation ~sequence:1L ~bundle:first ~sha384:first_sha) in
    let renewed = ok (O.generation ~sequence:2L ~bundle:second ~sha384:second_sha) in
    let next = ok (O.generation ~sequence:3L ~bundle:third ~sha384:third_sha) in
    retained env operation ~helper ~socket_parent ~profile:(profile role system server client) first renewed next
  | [_; "window"; role; system; server; app; helper; socket_parent;
     first; first_sha; second; second_sha; third; third_sha] ->
    let first = ok (O.generation ~sequence:1L ~bundle:first ~sha384:first_sha) in
    let renewed = ok (O.generation ~sequence:2L ~bundle:second ~sha384:second_sha) in
    let next = ok (O.generation ~sequence:3L ~bundle:third ~sha384:third_sha) in
    window env ~helper ~socket_parent ~profile:(profile role system server app) ~first ~renewed ~next
  | [_; command; role; system; server; app; helper; socket_parent; floor;
     first; first_sha; second; second_sha; third; third_sha]
    when command = "rotate" || command = "restart" ->
    let old = ok (O.generation ~sequence:1L ~bundle:first ~sha384:first_sha) in
    let renewed = ok (O.generation ~sequence:2L ~bundle:second ~sha384:second_sha) in
    let next = ok (O.generation ~sequence:3L ~bundle:third ~sha384:third_sha) in
    qualification env command ~helper ~socket_parent ~profile:(profile role system server app)
      ~revoked_through:(Int64.of_string floor) ~old ~renewed ~next
  | [_; command; role; system; server; app; bundle; sha384; helper; socket_parent]
    when command = "read" || command = "hold" ->
    let generation = ok (O.generation ~sequence:1L ~bundle ~sha384) in
    let hidden = Q.column table "hidden" text in
    let forbidden = Q.Read.find table ~params:S.unit (Q.field hidden) ~where:Q.all in
    let result =
      R.with_reader env ~helper ~socket_parent ~profile:(profile role system server app) ~revoked_through:0L
        (fun reader ->
           match R.activate reader generation with
           | Error O.Unavailable -> "refused"
           | Error _ -> exit 3
           | Ok () ->
             match R.find_opt reader query "qualified" with
             | Error E.Invalid_config ->
                 if R.collect reader rows "qualified" <> Error E.Invalid_config then exit 4;
                 "identity_refused"
             | Ok (Some "qualified") ->
                 if R.find_opt reader query "wrong-fixture-value" <> Ok None ||
                    R.collect reader rows "qualified" <> Ok ["qualified"] then exit 4;
                 if command = "read" then (
                   if R.find_opt reader forbidden () <> Error E.Database then exit 4;
                   "qualified")
                 else (
                   print_endline "standby-live";
                   if read_line () <> "continue" then exit 5;
                   match R.find_opt reader query "qualified" with
                   | Error E.Invalid_config -> "promotion_refused"
                   | _ -> exit 6)
             | _ -> exit 4) in
    (match result with Ok (decision, O.Clean) -> print_endline decision | _ -> exit 7)
  | _ -> exit 2
