module E = Event_bootstrap
module P = Framework_events
module Plan = Event_plan
module Q = Queue_bootstrap
module H = Framework_http.Http
module Scope = Framework_http_internal.Scope
module Log = Framework_core.Scoped_log
module Storage = Framework_storage_bootstrap
module Cache = Framework_cache
let ok = Result.get_ok
let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'a'))
let request ~clock callback =
  let expires = Option.get (Mtime.add_span (Eio.Time.Mono.now clock) Mtime.Span.min) in
  Scope.with_request ~clock ~expires ~trace ~log_sink:(Log.Adapter.sink ignore) (fun scope ->
    Scope.with_handler scope (fun () -> Scope.with_service scope Fun.id callback))

let exercise clock provider =
  let cache = Cache.scope (Cache.Memory.create (ok (Cache.limits ~entries:4 ~bytes:4096))) (ok (Cache.namespace "fixture")) in
  Eio.Switch.run @@ fun outer ->
  request ~clock @@ fun service ->
  Storage.with_caller provider @@ fun storage ->
  Cache.Caller.with_caller ~clock cache @@ fun caller ->
  let logger = Option.get (H.request_logger ()) in
  let isolated () = Event_listener_example.isolated service logger storage caller in
  let live () =
    assert (H.current_trace () = Some trace && H.call_request service () = Ok ());
    assert (Log.emit logger Info Checkpoint = Recorded);
    assert (Framework_storage.read storage (ok (Framework_storage.Key.of_string "missing")) = Error Not_found);
    assert (Framework_cache_scoped.get caller (ok (Framework_cache_scoped.Key.bool "missing")) = Ok None) in
  live ();
  let e = ok (E.enum ~name:"scope.changed" ~version:2 [true,"yes";false,"no"] ~equal:Bool.equal) in
  let declaration = ok (E.listener e ~name:"scope.check" ~version:3 ~order:1 ~slot:0) in
  let resume,wake = Eio.Promise.create () and late = ref None in
  let dispatch f =
    let registry = ok (E.registry [Event e] [Listener declaration] [E.bind declaration f]) in
    Event_listener_example.send (ok (E.publisher registry e)) true in
  let checked _ =
    let immediate = isolated () in
    late := Some (Eio.Fiber.fork_promise ~sw:outer (fun () -> Eio.Promise.await resume; isolated ()));
    if immediate then P.Accept else P.Refuse in
  let report = dispatch checked in
  Eio.Promise.resolve wake ();
  assert (Eio.Promise.await_exn (Option.get !late));
  (match report with Ok [{disposition=Accepted;_}] -> () | _ -> failwith "request visible during sync dispatch");
  live ();
  assert (match dispatch (fun _ -> raise Exit) with Ok [{disposition=Failed;_}] -> true | _ -> false);
  live ();
  (match dispatch (fun _ -> raise (Eio.Cancel.Cancelled Exit)) with
   | exception Eio.Cancel.Cancelled Exit -> () | _ -> failwith "cancellation disposition");
  live ();
  let waiting,ready = Eio.Promise.create () in
  Eio.Fiber.both (fun () ->
    match Eio.Cancel.sub (fun cc ->
      dispatch (fun _ -> Eio.Promise.resolve ready cc; Eio.Fiber.await_cancel ())) with
    | exception Eio.Cancel.Cancelled Exit -> ()
    | _ -> failwith "cancelled listener did not unwind") (fun () ->
      let cc = Eio.Promise.await waiting in
      request ~clock (fun own ->
        assert (H.call_request own () = Ok () && H.call_request service () = Error H.Closed));
      Eio.Cancel.cancel cc Exit);
  live ();
  let delivery = ok (Plan.delivery e ~name:"queue.probe" ~version:4 ~slot:1 ~order:2
    ~job_name:"queue.probe" ~job_version:5) in
  let job = Plan.job delivery in
  let jobs = ok (Q.registry [Declare job] [Q.bind job (fun context value ->
    if value && isolated () && Q.trace context = Some trace && Q.record_receipt context
    then Q.Done else Q.Reject)]) in
  let handle = Option.get (Q.prepare_traced jobs job "yes") in
  assert (handle ~record:(fun () -> true) ~trace:(Some trace) = Q.Done);
  live ()

let () = Eio_main.run @@ fun env ->
  let clock = Eio.Stdenv.mono_clock env in
  let root = Unix.realpath (Filename.temp_dir "events-owned-" ".test") in
  Fun.protect ~finally:(fun () -> Unix.rmdir root) (fun () ->
    ok (Storage.with_offload ~path:root ~max_bytes:16 ~max_inflight:1 (exercise clock)))
