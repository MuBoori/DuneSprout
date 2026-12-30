open Framework_db
module B = Queue_bootstrap
module D = Queue_declaration
module W = Queue_worker
module S = Observed_dispatch
module Log = Framework_core.Scoped_log
let ( let* ) = Result.bind
let declared = function Ok value -> value | Error _ -> failwith "invalid fixture"
let rec_code = function S.Requested -> "signal" | Job_limit -> "jobs" | Time_limit -> "time"
  | Database_error -> "database" | Repair_required -> "repair" | Indeterminate -> "unknown" | Already_running -> "already_running"
  | Handler_failures -> "handler_failures"

(* Fixed labels only. Exception payloads and printers never reach output. *)
let abort_label = function
  | Eio.Cancel.Cancelled _ -> "cancelled" | Eio.Exn.Multiple _ -> "multiple"
  | Fun.Finally_raised _ -> "finally" | Out_of_memory -> "out_of_memory"
  | Stack_overflow -> "stack_overflow" | _ -> "other"

(* The message is a sentinel. It must never appear in records or output. *)
let sentinel = "dispatch-handler-sentinel-7f3a"
let raised behavior =
  match behavior with
  | "cancel" -> raise (Eio.Cancel.Cancelled (Failure sentinel))
  | "out_of_memory" -> raise Out_of_memory
  | "stack_overflow" -> raise Stack_overflow
  | "multiple" ->
      raise (Eio.Exn.Multiple [Eio.Cancel.Cancelled (Failure sentinel), Eio.Exn.empty_backtrace;
                               Failure sentinel, Eio.Exn.empty_backtrace])
  | "finally" -> raise (Fun.Finally_raised (Eio.Cancel.Cancelled (Failure sentinel)))
  | _ -> failwith sentinel

exception Fixture_aborted

let logged = function
  | "raise_middle" | "raise_all" | "raise_traced" | "cancel" | "out_of_memory" | "stack_overflow"
  | "multiple" | "finally" | "convert_lost" -> true
  | _ -> false

let () =
  if Sys.argv.(1) = "trace-schema" then
    List.iter (fun action -> Printf.printf "%s;\n" (Framework_db.Schema.sql action)) Queue_storage.Trace.install
  else
  try Eio_main.run (fun env ->
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned cluster required";
  let behavior = Sys.argv.(1) and number = int_of_string Sys.argv.(2) in
  let slots = int_of_string Sys.argv.(3) and max_jobs = int_of_string Sys.argv.(4) in
  let max_seconds = int_of_string Sys.argv.(5) in
  let clock = Eio.Stdenv.mono_clock env in
  let socket = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let dir = match Sys.argv.(6) with
    | "direct" -> socket | "ack" -> Filename.concat (Filename.dirname socket) "ack"
    | _ -> failwith "fixture endpoint" in
  let uri = Uri.make ~scheme:"postgresql" ~path:"/" ~host:""
      ~query:["host",[dir];"user",["framework_worker"];"dbname",["framework_test"]] () in
  let cfg = declared (Postgres.Config.runtime ~max_connections:1 ~checkout_timeout:(if behavior = "pool_wait" then 18. else 3.)
    ~lock_timeout_ms:(if behavior = "renew_wait" then 15000 else 1000)
    ~statement_timeout_ms:(if behavior = "renew_wait" then 18000 else 2000)
    ~uri:(Uri.to_string uri) ()) in
  let hold_pool, request_hold = Eio.Promise.create () in
  let held, report_held = Eio.Promise.create () in
  let overlap = ref (fun () -> ()) in
  let handlers = ref 0 and active = ref 0 and peak = ref 0 in
  let buffer = Option.get (Log.Adapter.Buffer.create ~capacity:4096) in
  let reader = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:64 in
  let barrier () =
    print_endline "BARRIER";
    if Eio.Buf_read.line reader <> "GO" then failwith "fixture barrier" in
  let handler ctx () =
    incr handlers; incr active; peak := max !peak !active;
    Fun.protect ~finally:(fun () -> decr active) (fun () ->
      (match behavior with
       | "raise_middle" when !handlers = 2 -> raised behavior
       | "raise_all" | "raise_traced" | "cancel" | "out_of_memory" | "stack_overflow"
       | "multiple" | "finally" -> raised behavior
       | "park" | "signal_drain" | "renew_wait" -> print_endline "PARKED"; Eio.Fiber.await_cancel ()
       | "convert_lost" ->
           (* The heartbeat finds the lease lost and cancels the handler, which
              converts that cancellation into an ordinary exception. *)
           print_endline "PARKED";
           (try Eio.Fiber.await_cancel () with Eio.Cancel.Cancelled _ -> failwith sentinel)
       | "pool_wait" ->
           Eio.Promise.resolve request_hold (); Eio.Promise.await held;
           print_endline "PARKED"; Eio.Fiber.await_cancel ()
       | "catch_drain" ->
           if not (B.record_receipt ctx) then failwith "receipt missing before park";
           print_endline "PARKED";
           (try Eio.Fiber.await_cancel () with Eio.Cancel.Cancelled _ -> ())
       | "slow" -> Eio.Time.Mono.sleep clock 0.18
       | "effect_barrier" -> barrier ()
       | "unknown_raise" ->
           (* The receipt commit loses its acknowledgement, then the handler
              raises. The uncertain commit decides the count. *)
           barrier (); ignore (B.record_receipt ctx); raised behavior
       | "overlap" -> !overlap ()
       | _ -> ());
      match behavior with
      | "retry" -> B.Retry | "reject" -> B.Reject | "catch_drain" -> B.Done
      | _ -> if B.record_receipt ctx then B.Done else B.Retry) in
  if behavior = "signal_drain" then S.after_renew := (fun () ->
    print_endline "RENEWED";
    if !S.confirmed_renewals = 1 then (
      if Eio.Buf_read.line reader <> "DRAIN" then failwith "renewal barrier")
    else Eio.Fiber.await_cancel ());
  if behavior = "claim_barrier" then S.after_claim := barrier;
  let codec = declared (D.Codec.enum [(),"summary"] ~equal:(fun () () -> true)) in
  let jobs = List.init number (fun i -> declared (D.declare ~name:"dispatch.test" ~version:(1+i) ~codec)) in
  let registry = declared (B.registry (List.map (fun j -> B.Declare j) jobs)
    (List.map (fun j -> B.bind j handler) jobs)) in
  List.iter (fun args -> if Result.is_ok args then failwith "invalid bounds accepted")
    [S.limits ~slots:0 (); S.limits ~slots:5 (); S.limits ~max_jobs:0 ();
     S.limits ~max_jobs:1001 (); S.limits ~max_seconds:0 (); S.limits ~max_seconds:3601 ()];
  declared (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    let adapter access ~job_id ~operation_id ~encoded_payload =
      let* apply = Demo_work_effect.prepare access ~job_id ~operation_id ~encoded_payload in
      Ok (fun () ->
        let* () = apply () in
        if behavior = "pending_effect" then (
          print_endline "EFFECT_PENDING"; Eio.Fiber.await_cancel ());
        Ok ()) in
    let registrations = List.map (fun j -> W.Register (j, adapter)) jobs in
    let worker = declared (if logged behavior
      then W.create_logged ~sink:(Log.Adapter.Buffer.sink buffer) ~read_traces:(behavior = "raise_traced")
          ~pool registry registrations
      else W.create ~pool registry registrations) in
    let print_logs () =
      let batch = Log.Adapter.Buffer.drain buffer in
      if batch.dropped <> 0 then failwith "fixture log buffer dropped records";
      List.iter (fun record ->
        print_endline ("LOG " ^ String.concat " " (List.map (fun (k,v) -> k ^ "=" ^ v) (Log.fields record))))
        batch.records in
    overlap := (fun () ->
      let other = S.run ~clock ~stop:(Eio.Promise.create_resolved ()) (declared (S.limits ())) worker in
      if other.stop_reason <> S.Already_running || other.errors <> 1 || other.selected <> 0 ||
         other.failed <> 0 then failwith "concurrent dispatch admitted");
    let summary = Eio.Switch.run (fun sw ->
      if behavior = "pool_wait" then Eio.Fiber.fork ~sw (fun () ->
        Eio.Promise.await hold_pool;
        declared (Postgres.use pool (fun _ ->
          Eio.Promise.resolve report_held (); Eio.Time.Mono.sleep clock 12.; Ok ())));
      S.with_signals (fun stop ->
      print_endline "READY";
      let limits = declared (S.limits ~slots ~max_jobs ~max_seconds ()) in
      let run () =
        if logged behavior then
          match S.run ~clock ~stop limits worker with
          | summary -> print_logs (); summary
          | exception exn ->
              print_logs ();
              Printf.printf "ABORTED %s %d\n%!" (abort_label exn) !handlers;
              raise Fixture_aborted
        else S.run ~clock ~stop limits worker in
      let first = S.with_signals (fun shared ->
        if shared != stop then failwith "overlapping signal scopes";
        run ()) in
      if behavior = "twice" then run () else first)) in
    Printf.printf "END %d %d %d %d %d %d %d %d %d %s %d %d %d %s\n%!"
      summary.selected summary.succeeded summary.rejected summary.released summary.terminalized
      summary.lost summary.unknown summary.errors summary.failed (rec_code summary.stop_reason) !handlers !peak !S.confirmed_renewals
      (String.concat "," (List.map string_of_int (List.rev !S.probes))); Ok ()))) with Fixture_aborted -> ()
