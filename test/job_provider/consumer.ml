open Framework_db
module B = Queue_bootstrap
module D = Queue_declaration
module L = B.Lifecycle
module G = L.Graph
module P = Postgres
module Q = Query
module S = Queue_dispatch
module W = Queue_worker

type payload = Alpha | Beta
let name = function Alpha -> "alpha" | Beta -> "beta"
let ( let* ) = Result.bind
let ok = function Ok value -> value | Error _ -> failwith "invalid provider fixture"
let code = ok (D.Codec.enum [Alpha,"alpha"; Beta,"beta"] ~equal:(=))
let job = ok (D.declare ~name:"providers.fixture" ~version:1 ~codec:code)

let receipts = Q.table "provider_fixture_receipts"
let job_id = Q.column receipts "job_id" Sql_type.int64
let key = Q.Key.unique job_id
let insert = Q.insert_if_absent receipts ~conflict:key ~params:(Sql_type.scalar Sql_type.int64)
  [Q.set job_id (Q.param Sql_type.int64)] ~returning:(Q.field job_id)
let existing = Q.find receipts ~params:(Sql_type.scalar Sql_type.int64) (Q.field job_id)
  ~where:(Q.equal job_id (Q.param Sql_type.int64))
let receipt access ~job_id ~operation_id:_ ~encoded_payload:_ =
  Ok (fun () ->
    let* inserted = P.Work.find_opt access insert job_id in
    let* row = match inserted with Some _ -> Ok inserted | None -> P.Work.find_opt access existing job_id in
    if row = Some job_id then Ok () else Error Error.Invalid_data)

type held = (unit, payload * int) L.service * payload B.context

let closed (service, context) =
  assert (L.call service () = Error L.Closed);
  assert (not (B.record_receipt context));
  let logger = Option.get (B.logger context) in
  assert (Framework_core.Scoped_log.emit logger Debug Checkpoint = Closed)

exception Handler_failed

let run env mode =
  let events = Hashtbl.create 4 in
  let retained : (int * held) list ref = ref [] in
  let serial = ref 0 and alpha_attempts = ref 0 in
  let both, together = Eio.Promise.create () in
  let acquisition_waiting, mark_waiting = Eio.Promise.create () in
  let resume_acquisition, resume = Eio.Promise.create () in
  let active = ref 0 in
  let record n event =
    let note = Hashtbl.find events n in
    note := event :: !note in
  let held serial = List.assoc_opt serial !retained in
  let close_checks serial = Option.iter closed (held serial) in
  let log_records = ref 0 in
  let log_sink = Framework_core.Scoped_log.Adapter.sink (fun record ->
    let fields = Framework_core.Scoped_log.fields record in
    if List.assoc "event" fields = "application" then incr log_records) in
  let base = G.key "base" and dependent = G.key "dependent" in
  let provider payload =
    let acquire_base () ~sw =
      incr serial;
      let n = !serial in
      Hashtbl.add events n (ref ["acquire_base"; name payload]);
      let started, start = Eio.Promise.create () in
      Eio.Fiber.fork_daemon ~sw (fun () ->
        Fun.protect (fun () ->
          Eio.Promise.resolve start ();
          Eio.Fiber.await_cancel ())
          ~finally:(fun () -> close_checks n; record n "joined_child"));
      Eio.Promise.await started;
      Ok n in
    let release_base n =
      close_checks n;
      record n "release_base";
      if mode = "refuse_cleanup" then failwith "controlled partial cleanup failure" in
    let acquire_dependent n ~sw:_ =
      record n "acquire_dependent";
      if mode = "refuse" || mode = "refuse_cleanup" then Error ()
      else if mode = "cancel" && payload = Beta then (
        print_endline "ACQUIRING"; Eio.Fiber.await_cancel ())
      else (
        if mode = "abandon" then (
          Eio.Promise.resolve mark_waiting ();
          Eio.Promise.await resume_acquisition);
        Ok (fun () -> payload,n)) in
    let release_dependent n =
      close_checks n;
      record n "release_dependent";
      if mode = "cleanup" || mode = "cleanup_ack" then failwith "controlled cleanup failure" in
    let acquire_operation n ~sw =
      Result.map (fun operation -> n,operation) (acquire_dependent n ~sw) in
    if mode = "success" || mode = "mixed" || mode = "cancel" then
      let bindings = [
        G.binding dependent ~needs:(G.require base) ~acquire:acquire_operation
          ~release:(fun (n,_) -> release_dependent n);
        G.binding base ~needs:(G.constant ()) ~acquire:acquire_base ~release:release_base;
      ] in
      let output = G.map2 (fun (n,operation) base_serial -> assert (n = base_serial); operation)
        (G.require dependent) (G.require base) in
      ok (G.compile bindings output)
    else
      let first = L.resource ~name:"base" ~acquire:(acquire_base ()) ~release:release_base in
      L.bind first (fun n ->
        let name = if mode = "duplicate" then "base" else "dependent" in
        L.resource ~name ~acquire:(acquire_dependent n) ~release:(fun _ -> release_dependent n)) in
  let handler service context payload =
    if mode = "abandon" then failwith "abandoned lease entered its handler";
    let observed,n = ok (L.call service ()) in
    assert (payload = observed);
    List.iter (fun (_, value) -> closed value) !retained;
    retained := (n,(service,context)) :: !retained;
    record n "entered_handler";
    let logger = Option.get (B.logger context) in
    assert (Framework_core.Scoped_log.emit logger Debug Checkpoint = Recorded);
    Eio.Switch.run (fun sw -> Eio.Fiber.fork ~sw (fun () -> closed (service,context)));
    if mode = "success" then Domain.join (Domain.spawn (fun () -> closed (service,context)));
    match mode with
    | "exception" -> raise Handler_failed
    | "cleanup_ack" ->
        print_endline "RECORDING";
        let stdin = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:64 in
        assert (Eio.Buf_read.line stdin = "GO");
        assert (not (B.record_receipt context));
        assert (L.call service () = Error L.Closed);
        B.Done
    | "cancel" -> print_endline "PARKED"; Eio.Fiber.await_cancel ()
    | "mixed" ->
        incr active;
        if !active = 2 then Eio.Promise.resolve together ();
        Eio.Promise.await both;
        if payload = Alpha then incr alpha_attempts;
        if payload = Alpha && !alpha_attempts = 1 then B.Retry
        else if B.record_receipt context then B.Done else failwith "receipt refused"
    | _ -> if B.record_receipt context then B.Done else failwith "receipt refused" in
  let registry = ok (B.registry [B.Declare job] [L.bind_job job ~provider handler]) in
  assert (Hashtbl.length events = 0);
  let cfg = ok (P.Config.runtime ~max_connections:1 ~uri:(Sys.getenv "FRAMEWORK_TEST_PROVIDER_URI") ()) in
  ok (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    let worker = ok (W.create_logged ~sink:log_sink ~read_traces:false ~pool registry [W.Register (job,receipt)]) in
    let max_jobs = match mode with "mixed" -> 3 | "cancel" -> 4 | _ -> 1 in
    let limits = ok (S.limits ~slots:2 ~max_jobs ~max_seconds:35 ()) in
    let dispatch () =
      if mode <> "abandon" then
        Some (S.with_signals (fun stop -> S.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker))
      else (
        let lease = match ok (W.claim_one worker ~name:(D.name job) ~version:(D.version job)) with
          | W.Acquired lease -> lease
          | _ -> failwith "expected an owned job" in
        let result, () = Eio.Fiber.pair
          (fun () -> ok (W.perform lease))
          (fun () ->
            Eio.Promise.await acquisition_waiting;
            W.abandon lease;
            Eio.Promise.resolve resume ()) in
        assert (result = W.Ownership_lost);
        print_endline "LOST";
        None) in
    (match dispatch () with
     | None -> ()
     | Some summary ->
         (* Ordinary handler and provider exceptions are contained per job and
            counted in [failed]; the run itself returns its summary. *)
         Printf.printf "END %d %d %d %d %d %d %d %d\n%!" summary.selected summary.succeeded
           summary.released summary.terminalized summary.unknown summary.errors !log_records
           summary.failed);
    List.iter (fun (_,value) -> closed value) !retained;
    for n = 1 to !serial do
      Printf.printf "ATTEMPT %d %s\n%!" n (String.concat "," (List.rev !(Hashtbl.find events n)))
    done;
    Ok ()))

let () = Eio_main.run (fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned provider fixture only";
  run env Sys.argv.(1))
