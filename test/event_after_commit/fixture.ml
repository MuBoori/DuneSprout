open Framework_db
module Pg = Postgres
module W = Pg.Work
module U = Pg.Unit_of_work
module B = Event_bootstrap
module A = Event_after_commit
module P = Framework_events
module Q = Query

let ( let* ) = Result.bind
let get = function Ok x -> x | Error _ -> failwith "unexpected rejection"
let expect error = function Error actual when error = actual -> () | _ -> failwith "unexpected acceptance"
let same label expected actual = if expected <> actual then failwith label

let number = Sql_type.int64
let facts = Q.table "after_commit_fixture"
let id = Q.column facts "id" number
let insert = Q.insert facts ~params:(Sql_type.scalar number)
    [Q.set id (Q.param number)] ~returning:(Q.field id)
let read = Q.find facts ~params:(Sql_type.scalar number) (Q.field id) ~where:(Q.equal id (Q.param number))
let write ~pool work key = W.with_access ~pool work (fun access ->
  let* got = W.find access insert key in if got = key then Ok () else Error Error.Invalid_data)

let target ~name values ~equal handle =
  let event = get (B.enum ~name ~version:1 values ~equal) in
  let listener = get (B.listener event ~name:"receive" ~version:1 ~order:1 ~slot:0) in
  let registry = get (B.registry [B.Event event] [B.Listener listener] [B.bind listener handle]) in
  get (A.bind registry event)

let stage p v = Result.map_error (fun _ -> Error.Invalid_data) (P.defer p v)
let bool_target = target ~name:"test.notify" [true,"yes";false,"no"] ~equal:Bool.equal
let expect_steps dispositions report =
  let got = List.map (fun n -> match n.A.outcome with
    | A.Finished (Ok [step]) -> n.event,step.P.disposition
    | _ -> failwith "missing listener result") report.A.notifications in
  same "listener order or disposition" dispositions got

let checked_scope pool =
  let escaped = ref None and invoked = ref [] in
  let mark value =
    let late = Option.get !escaped in expect P.Closed (P.defer late false);
    (* The pool admits one caller with zero waiters. A fresh service unit can
       read the domain fact only after the writing checkout has been returned. *)
    let got = get (U.run (Pg.unit_of_work pool) (fun work ->
      W.with_access ~pool work (fun access -> W.find_opt access read 1L))) in
    same "listener did not observe committed domain fact" (Some 1L) got;
    invoked := value :: !invoked in
  let first = bool_target (fun value -> mark value; if value then P.Accept else P.Refuse) in
  let second = target ~name:"test.counter" [1,"one";2,"two"] ~equal:Int.equal
      (fun _ -> raise Exit) in
  let confirmed = get (A.run ~pool (fun work scope ->
    let* () = write ~pool work 1L in
    let p = A.publisher scope first in escaped := Some p;
    let* () = stage p false in
    let* () = stage (A.publisher scope second) 1 in
    let* () = stage p true in
    same "precommit dispatch" [] !invoked; Ok 71)) in
  same "confirmed result" 71 confirmed.value;
  expect_steps ["test.notify",P.Refused;"test.counter",P.Failed;"test.notify",P.Accepted] confirmed;
  same "independent local effects" [true;false] !invoked;
  expect P.Closed (P.defer (Option.get !escaped) true);
  let next = get (A.run ~pool (fun work _ ->
    expect P.Closed (P.defer (Option.get !escaped) false);
    write ~pool work 2L)) in
  same "no inherited notifications" [] next.notifications

let request_notification ~clock pool =
  let module Scope = Framework_http_internal.Scope in
  let module Http = Framework_http.Http in
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.min) in
  let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'a')) in
  Scope.with_request ~clock ~expires ~trace (fun scope ->
    Scope.with_handler scope (fun () -> Scope.with_service scope Fun.id (fun service ->
      let target = bool_target (fun value ->
        if value && Http.current_trace () = None && Http.call_request service () = Error Http.Closed
        then P.Accept else P.Refuse) in
      let result = get (A.run ~pool (fun _ scope ->
        assert (Http.current_trace () = Some trace && Http.call_request service () = Ok ());
        stage (A.publisher scope target) true)) in
      expect_steps ["test.notify",P.Accepted] result;
      assert (Http.call_request service () = Ok () && Http.current_trace () = Some trace))))

let rollback_controls pool =
  let calls = ref 0 in
  let safe = bool_target (fun _ -> incr calls; P.Accept) in
  let number = target ~name:"test.numbers" [1,"one"] ~equal:Int.equal (fun _ -> incr calls; P.Accept) in
  let within action = A.run ~pool (fun work scope ->
    let* () = write ~pool work 10L in
    let p = A.publisher scope safe in let* () = stage p true in action scope p) in
  expect Error.Conflict (within (fun _ _ -> Error Error.Conflict));
  expect Error.Rollback_only (within (fun scope _ -> expect P.Invalid_payload (P.defer (A.publisher scope number) 9); Ok ()));
  expect Error.Rollback_only (within (fun _ p ->
    for _ = 2 to A.max_notifications do get (P.defer p true) done;
    expect P.Full (P.defer p true); Ok ()));
  expect Error.Rollback_only (within (fun _ p ->
    Eio.Switch.run (fun sw ->
      expect P.Busy (Eio.Promise.await_exn (Eio.Fiber.fork_promise ~sw (fun () -> P.defer p false))));
    Ok ()));
  expect Error.Rollback_only (within (fun _ p ->
    expect P.Closed (Domain.join (Domain.spawn (fun () -> P.defer p true))); Ok ()));
  (match within (fun _ _ -> raise Exit) with
   | exception Exit -> () | _ -> failwith "transaction exception swallowed");
  (match Eio.Cancel.sub (fun cc -> within (fun _ _ ->
     Eio.Cancel.cancel cc Exit; Eio.Fiber.check (); Ok ())) with
   | exception Eio.Cancel.Cancelled _ -> () | _ -> failwith "precommit cancellation swallowed");
  expect Error.Rollback_only (within (fun scope p ->
    let nested = ref false in
    let reentrant = target ~name:"test.reentrant" [1,"one"] ~equal:(fun a b ->
      if !nested then expect P.Busy (P.defer p false); Int.equal a b)
        (fun _ -> incr calls; P.Accept) in
    nested := true;
    expect P.Closed (P.defer (A.publisher scope reentrant) 1);
    Ok ()));
  same "rollback dispatched" 0 !calls;
  let all = get (A.run ~pool (fun _ scope ->
    let p = A.publisher scope safe in
    for _ = 1 to A.max_notifications do get (P.defer p false) done; Ok ())) in
  same "eight reports" 8 (List.length all.notifications);
  same "eight dispatches" 8 !calls

let cancellation pool interrupt =
  let saved = ref None and calls = ref 0 in
  (try Eio.Cancel.sub (fun cc ->
     let target = bool_target (fun _ ->
       incr calls; Eio.Cancel.cancel cc Exit;
       if interrupt then Eio.Fiber.check (); P.Accept) in
     let outcome = A.run ~pool (fun work scope ->
       let key = if interrupt then 21L else 20L in
       let* () = write ~pool work key in
       let p = A.publisher scope target in
       let* () = stage p false in let* () = stage p true in Ok key) in
     saved := Some (get outcome))
   with Eio.Cancel.Cancelled _ -> ());
  let confirmed = Option.get !saved in
  same "confirmed value despite cancellation" (if interrupt then 21L else 20L) confirmed.value;
  same "no later callback" 1 !calls;
  match List.map (fun n -> n.A.outcome) confirmed.notifications with
  | [A.Interrupted; Not_started] when interrupt -> ()
  | [Finished (Ok [{disposition=Accepted;_}]); Not_started] when not interrupt -> ()
  | _ -> failwith "incorrect interrupted or skipped disposition"

let nested_fatal pool =
  let fatal = Eio.Exn.Multiple [Exit, Printexc.get_callstack 0; Out_of_memory, Printexc.get_callstack 0] in
  let calls = ref 0 in
  let failing = bool_target (fun _ -> raise fatal) in
  let later = bool_target (fun _ -> incr calls; P.Accept) in
  (match A.run ~pool (fun work scope ->
     let* () = write ~pool work 22L in
     let* () = stage (A.publisher scope failing) true in
     stage (A.publisher scope later) true) with
   | exception propagated when propagated == fatal -> ()
   | _ -> failwith "nested fatal exception was not propagated");
  same "no later callback after fatal dispatch" 0 !calls

let unknown pool id =
  let calls = ref 0 in
  let target = bool_target (fun _ -> incr calls; P.Accept) in
  expect Error.Commit_unknown (A.run ~pool (fun work scope ->
    let* () = write ~pool work id in stage (A.publisher scope target) true));
  same "unknown commit dispatched" 0 !calls; print_endline "unknown"

let () = Eio_main.run @@ fun env ->
  let config = get (Pg.Config.runtime ~max_connections:1 ~max_waiting:0
                      ~uri:(Sys.getenv "FRAMEWORK_TEST_CONFIRM_URI") ()) in
  get (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    (match Sys.argv.(1) with
     | "qualify" -> request_notification ~clock:(Eio.Stdenv.mono_clock env) pool; checked_scope pool; rollback_controls pool; cancellation pool false;
                    cancellation pool true; nested_fatal pool; print_endline "qualified"
     | "unknown" -> unknown pool (Int64.of_string Sys.argv.(2))
     | _ -> failwith "unexpected fixture operation");
    Ok ()))
