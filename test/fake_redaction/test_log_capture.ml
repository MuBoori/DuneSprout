module Log = Framework_core.Scoped_log
module T = Framework_test_log

let get = function Ok value -> value | Error _ -> failwith "log capture setup"
let trace = Option.get (Framework_core.Trace_id.Adapter.of_storage (String.make 32 'e'))
let logger sink = Log.Adapter.logger sink ~source:Log.Adapter.Queue ~trace:(Some trace) ~allow:(fun () -> true)
let allowed = ["source"; "event"; "level"; "marker"; "job"; "trace_id"]

let () =
  List.iter (fun capacity -> assert (T.with_capture ~capacity ignore = Error `Invalid_capacity)) [-1; 0; 4097];
  List.iter (fun capacity -> assert (Result.is_ok (T.with_capture ~capacity ignore))) [1; 4096];
  (* Fixed fields only, in arrival order; a full capture counts drops. *)
  let escaped, (records, dropped) = get (T.with_capture ~capacity:3 (fun sink ->
    let scoped = logger sink in
    assert (Log.emit scoped Log.Info Log.Checkpoint = Log.Recorded);
    Log.Adapter.queue_lifecycle sink ~job:42L ~trace:(Some trace) Log.Adapter.Failed;
    Log.Adapter.lifecycle sink ~source:Log.Adapter.Http ~trace:None Log.Adapter.Started;
    assert (Log.emit scoped Log.Warn Log.Refused = Log.Dropped);
    Log.Adapter.lifecycle sink ~source:Log.Adapter.Http ~trace:None Log.Adapter.Returned;
    sink)) in
  assert (dropped = 2);
  assert (records = [
    ["source","queue"; "event","application"; "level","info"; "marker","checkpoint"; "trace_id", String.make 32 'e'];
    ["source","queue"; "event","failed"; "job","42"; "trace_id", String.make 32 'e'];
    ["source","http"; "event","started"]]);
  assert (List.for_all (List.for_all (fun (key, _) -> List.mem key allowed)) records);
  (* Revoked after return: later records are dropped, uncounted and unseen. *)
  assert (Log.emit (logger escaped) Log.Info Log.Completed = Log.Dropped);
  Log.Adapter.queue_lifecycle escaped ~job:7L ~trace:None Log.Adapter.Returned;
  (* Revoked after an exception. *)
  let held = ref None in
  (match T.with_capture ~capacity:1 (fun sink -> held := Some sink; raise Exit) with
   | exception Exit -> ()
   | Ok _ | Error _ -> assert false);
  assert (Log.emit (logger (Option.get !held)) Log.Info Log.Completed = Log.Dropped);
  (* Revoked on cancellation; the cancellation propagates. *)
  Eio_main.run (fun _ ->
    let held = ref None in
    (match Eio.Cancel.sub (fun context ->
       T.with_capture ~capacity:1 (fun sink ->
         held := Some sink;
         Eio.Cancel.cancel context Exit;
         Eio.Fiber.check ())) with
     | exception Eio.Cancel.Cancelled Exit -> ()
     | Ok _ | Error _ -> assert false);
    assert (Log.emit (logger (Option.get !held)) Log.Info Log.Completed = Log.Dropped));
  (* Assertions return fixed categories. *)
  let queue = Log.Adapter.Queue and http = Log.Adapter.Http in
  assert (T.expect_event records ~at:0 ~source:queue (T.Application (Log.Info, Log.Checkpoint)) = Ok ());
  assert (T.expect_event records ~at:1 ~source:queue (T.Lifecycle Log.Adapter.Failed) = Ok ());
  assert (T.expect_event records ~at:2 ~source:http (T.Lifecycle Log.Adapter.Started) = Ok ());
  assert (T.expect_event records ~at:2 ~source:queue (T.Lifecycle Log.Adapter.Started) = Error T.Event_mismatch);
  assert (T.expect_event records ~at:0 ~source:queue (T.Application (Log.Info, Log.Completed))
          = Error T.Event_mismatch);
  assert (T.expect_event records ~at:1 ~source:queue (T.Lifecycle Log.Adapter.Returned) = Error T.Event_mismatch);
  assert (T.expect_event records ~at:3 ~source:http (T.Lifecycle Log.Adapter.Started) = Error T.Missing_record);
  assert (T.expect_event records ~at:(-1) ~source:http (T.Lifecycle Log.Adapter.Started) = Error T.Missing_record);
  assert (T.expect_count records ~source:queue (T.Lifecycle Log.Adapter.Failed) 1 = Ok ());
  assert (T.expect_count records ~source:http (T.Lifecycle Log.Adapter.Failed) 0 = Ok ());
  assert (T.expect_count records ~source:queue (T.Lifecycle Log.Adapter.Failed) 2 = Error T.Count_mismatch);
  (* Every lifecycle event and application level and marker is recognized. *)
  let lifecycles = Log.Adapter.[Started; Returned; Retry_requested; Rejected; Failed; Cancelled;
                                Timed_out; Disconnected; Ownership_lost] in
  let applications = List.concat_map (fun level ->
    List.map (fun marker -> level, marker) Log.[Checkpoint; Completed; Deferred; Refused])
    Log.[Debug; Info; Warn; Error] in
  let (), (all, dropped) = get (T.with_capture ~capacity:64 (fun sink ->
    List.iter (fun event -> Log.Adapter.lifecycle sink ~source:http ~trace:None event) lifecycles;
    List.iter (fun (level, marker) ->
      Log.Adapter.lifecycle sink ~source:queue ~trace:None Log.Adapter.Started;
      assert (Log.emit (logger sink) level marker = Log.Recorded)) applications)) in
  assert (dropped = 0);
  List.iteri (fun at event -> assert (T.expect_event all ~at ~source:http (T.Lifecycle event) = Ok ())) lifecycles;
  List.iteri (fun index (level, marker) ->
    let at = List.length lifecycles + 2 * index + 1 in
    assert (T.expect_event all ~at ~source:queue (T.Application (level, marker)) = Ok ()))
    applications;
  print_endline "Log capture returned fixed fields, counted drops, revoked its sink and reported fixed categories."
