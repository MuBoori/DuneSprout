open Framework_db
module Trace = Framework_core.Trace_id
module Log = Framework_core.Scoped_log
module Pg = Postgres
module H = Framework_http.Http
module Listener = Framework_http_bootstrap
module B = Queue_bootstrap
module Producer = Queue_producer
module Worker = Queue_worker
module Q = Query
module S = Sql_type
module W = Pg.Work

let checked = function Ok x -> x | Error _ -> failwith "trace fixture failed"
let ( let* ) = Result.bind

let codec = checked (Queue_declaration.Codec.enum [(),"summary"] ~equal:( = ))
let job = checked (Queue_declaration.declare ~name:"fixture.trace" ~version:1 ~codec)

let intents = Q.table "trace_fixture_intents"
let key_type = S.text ~max_bytes:32 ()
let key = Q.column intents "operation_key" key_type
let job_id = Q.column intents "job_id" S.int64
let receipt = Q.column intents "receipt" S.bool
let key_param = Q.param key_type
let keys = S.scalar key_type
let numbers = S.scalar S.int64
let key_ids = S.pair keys numbers
let lookup = Q.find intents ~params:keys (Q.pair (Q.field job_id) (Q.field receipt))
    ~where:(Q.equal key key_param)
let insert = Q.insert intents ~params:key_ids
    [Q.set key (Q.left key_param); Q.set job_id (Q.right keys (Q.param S.int64))]
    ~returning:(Q.field job_id)
let record = Q.update intents ~params:(S.pair key_ids (S.scalar S.bool))
    [Q.set receipt (Q.right key_ids (Q.param S.bool))]
    ~where:(Q.and_ (Q.equal key (Q.left (Q.left key_param)))
              (Q.equal job_id (Q.left (Q.right keys (Q.param S.int64)))))

let adapter : Producer.adapter = {
  lookup = (fun access ~operation_id ->
    let* item = W.find_opt access lookup operation_id in
    Ok (Option.map (fun (job_id, receipt_present) ->
      {Producer.job_id; encoded_mode="summary"; requested_delay_ms=0L;
       pruned_job_id=None; receipt_present}) item));
  record = (fun access ~operation_id ~job_id ~encoded_mode ~delay_ms ->
    assert (encoded_mode = "summary" && delay_ms = 0L);
    Result.map (fun _ -> ()) (W.find access insert (operation_id, job_id)));
}

let prepare access ~job_id ~operation_id ~encoded_payload =
  assert (encoded_payload = "summary");
  Ok (fun () ->
    let* count = W.exec access record ((operation_id,job_id),true) in
    if count = 1 then Ok () else Error Error.Invalid_data)

let install () =
  let actions = Queue_storage.Trace.install @
    [Schema.create_table intents
       [Schema.column ~unique:true "operation_key" key_type;
        Schema.column ~unique:true "job_id" S.int64;
        Schema.Default.column receipt false]] in
  List.iter (fun action -> Printf.printf "%s;\n" (Schema.sql action)) actions

let registry f = checked (B.registry [B.Declare job] [B.bind job f])
let tracing context = Option.map (fun id ->
  let key, value = Trace.log_field id in key ^ "=" ^ value) (B.trace context)
let mark = print_endline
let print_record write record =
  let fields = Log.fields record in
  write ("LOG " ^ String.concat " " (List.map (fun (name,value) -> name ^ "=" ^ value) fields))
let log_sink write = Log.Adapter.sink (print_record write)

let config () =
  checked (Pg.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_TRACE_URI") ())

let serve env =
  let control = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  let latest = ref None in
  let path = checked (Framework_core.Safe_url.of_string "/trace") in
  let endpoint = checked (H.public_get ~name:"trace_fixture" ~path ~reason:"Correlation fixture") in
  let route = H.route endpoint (fun () () ->
    let id = Option.get (H.current_trace ()) in
    let logger = Option.get (H.request_logger ()) in
    assert (Log.emit logger Info Checkpoint = Recorded);
    latest := Some id;
    let key, value = Trace.log_field id in
    H.text (key ^ "=" ^ value)) in
  let app = checked (H.create [route]) in
  let operation_id = "12000000000000000000000000000004" in
  checked (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) (config ()) (fun pool ->
    let producer = checked (Producer.bind ~pool (registry (fun _ () -> assert false)) job adapter) in
    Eio.Fiber.first (fun () -> Eio.Switch.run (fun sw ->
      checked (Listener.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env) ~port:0
        ~trace_random:(Eio.Stdenv.secure_random env) ~log_sink:(log_sink prerr_endline)
        ~on_listening:(fun port -> mark (Printf.sprintf "LISTENING %d" port)) app)))
      (fun () ->
        let rec loop () = match Eio.Buf_read.line control with
          | "ROLLBACK" ->
              let trace = Option.get !latest in
              let operation = checked (Producer.operation_id "12000000000000000000000000000006") in
              let delay = checked (Producer.delay 0L) in
              let result = Pg.Unit_of_work.run (Pg.unit_of_work pool) (fun work ->
                let* _ = Producer.with_admission producer ~work (fun admission ->
                  Producer.enqueue_traced ~trace producer admission ~work operation ~delay ()) in
                Error Error.Rollback_only) in
              assert (result = Error Error.Rollback_only);
              mark "ROLLED_BACK";
              loop ()
          | "PLAIN" ->
              (match Producer.submit producer ~operation_id:"12000000000000000000000000000005" () ~delay_ms:0L with
               | Producer.Committed _ -> mark "COMMITTED"
               | _ -> failwith "plain submission");
              loop ()
          | ("SUBMIT" | "FAILJOB") as command ->
              assert (H.current_trace () = None);
              let trace = Option.get !latest in
              let operation_id = if command = "SUBMIT" then operation_id
                else "12000000000000000000000000000007" in
              let outcome = Producer.submit_traced ~trace producer ~operation_id () ~delay_ms:0L in
              (match outcome with
               | Producer.Committed _ -> mark "COMMITTED"
               | Producer.Unavailable -> mark "UNAVAILABLE"
               | _ -> failwith "submission");
              loop ()
          | "STOP" -> ()
          | _ -> failwith "fixture control" in
        loop ());
    Ok ()))

let work env attempt =
  let buffer = Option.get (Log.Adapter.Buffer.create ~capacity:8) in
  let sink = Log.Adapter.Buffer.sink buffer in
  let report () =
    let batch = Log.Adapter.Buffer.drain buffer in
    assert (batch.dropped = 0);
    List.iter (print_record mark) batch.records in
  checked (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) (config ()) (fun pool ->
    let escaped = ref None in
    let entered, ready = Eio.Promise.create () in
    let jobs = registry (fun context () ->
      let logger = Option.get (B.logger context) in
      escaped := Some logger;
      assert (Log.emit logger Info Checkpoint = Recorded);
      assert (Domain.join (Domain.spawn (fun () -> Log.emit logger Info Checkpoint)) = Closed);
      report ();
      mark (Option.value ~default:"UNTRACED" (tracing context));
      match attempt with
      | "retry" -> B.Retry
      | "cancel" -> Eio.Promise.resolve ready (); Eio.Fiber.await_cancel ()
      | "fail" -> raise (Failure "sql-parameter-credential-sentinel")
      | _ -> if B.record_receipt context then B.Done else failwith "receipt") in
    let service = checked (Worker.create_logged ~sink ~read_traces:true ~pool jobs
      [Worker.Register (job,prepare)]) in
    let name = Queue_declaration.name job and version = Queue_declaration.version job in
    (match Worker.claim_one service ~name ~version with
     | Error Error.Invalid_data when attempt = "invalid" -> mark "INVALID"
     | Ok (Worker.Acquired lease) when attempt = "cancel" ->
         Eio.Fiber.first
           (fun () -> ignore (Worker.perform lease); assert false)
           (fun () -> Eio.Promise.await entered);
         assert (checked (Worker.release lease) = Worker.Current)
     | Ok (Worker.Acquired lease) when attempt = "fail" ->
         (match Worker.perform lease with
          | exception Failure _ -> ()
          | _ -> failwith "expected handler failure")
     | Ok (Worker.Acquired lease) when attempt <> "invalid" ->
         (match checked (Worker.perform lease) with
          | Worker.Handled B.Retry -> assert (checked (Worker.release lease) = Worker.Current)
          | Worker.Handled B.Done -> assert (checked (Worker.settle lease `Succeeded) = Worker.Current)
          | _ -> failwith "execution")
     | Ok Worker.Empty when attempt <> "invalid" -> mark "EMPTY"
     | _ -> failwith "claim");
    report ();
    Option.iter (fun logger -> assert (Log.emit logger Info Completed = Closed)) !escaped;
    Ok ()))

let () =
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned cluster required";
  match Sys.argv.(1) with
  | "install" -> install ()
  | "serve" -> Eio_main.run serve
  | ("retry" | "done" | "invalid" | "cancel" | "fail") as attempt -> Eio_main.run (fun env -> work env attempt)
  | _ -> failwith "fixture command"
