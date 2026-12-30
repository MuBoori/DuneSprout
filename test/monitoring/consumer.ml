(* Loopback listener plus queue worker sharing one counted sink. The sink
   counts every record and forwards it to a one-record buffer, so drops show
   in the buffer while the counters still count. Commands on stdin: [work]
   runs one dispatcher pass, [snapshot] and [reset] print the counters and
   drain the buffer. Output is fixed labels and integers only; the route and
   the job raise with a sentinel that must never appear. *)
open Framework_http_internal
open Framework_db
module Http = Framework_http.Http
module Listener = Framework_http_bootstrap
module Log = Framework_core.Scoped_log
module Counters = Log.Adapter.Counters
module B = Queue_bootstrap
module D = Queue_declaration
module W = Queue_worker
module S = Queue_dispatch

let get = function Ok value -> value | Error _ -> failwith "invalid fixture"
let sentinel () = failwith "monitoring-sentinel-5d1c"

let route meth name target handle =
  let path = get (Framework_core.Safe_url.of_string target) in
  let declaration = get (Declaration.protected_read ~meth ~name ~path ~policy:"fixture.monitoring") in
  Contract.route (Contract.bind declaration ~prepare:(fun _ _ -> Ok ((), ()))) handle

let events (c : Counters.lifecycle_counts) =
  `Assoc ["started", `Int c.started; "returned", `Int c.returned; "retry_requested", `Int c.retry_requested;
          "rejected", `Int c.rejected; "failed", `Int c.failed; "cancelled", `Int c.cancelled;
          "timed_out", `Int c.timed_out; "disconnected", `Int c.disconnected; "ownership_lost", `Int c.ownership_lost]

let print_snapshot (s : Counters.snapshot) buffer =
  let batch = Log.Adapter.Buffer.drain buffer in
  print_endline (Yojson.Basic.to_string (`Assoc [
    "http", events s.http; "queue", events s.queue;
    "levels", `Assoc ["debug", `Int s.debug; "info", `Int s.info; "warn", `Int s.warn; "error", `Int s.error];
    "buffer", `Assoc ["records", `Int (List.length batch.records); "dropped", `Int batch.dropped]]))

let () =
  if Array.length Sys.argv = 2 && Sys.argv.(1) = "trace-schema" then begin
    List.iter (fun action -> Printf.printf "%s;\n" (Schema.sql action)) Queue_storage.Trace.install;
    exit 0
  end;
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned cluster required";
  Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let counters = Counters.create () in
  let buffer = Option.get (Log.Adapter.Buffer.create ~capacity:1) in
  let sink = Counters.sink counters ~forward:(Log.Adapter.Buffer.sink buffer) in
  let clock = Eio.Stdenv.mono_clock env in
  let uri = Uri.make ~scheme:"postgresql" ~path:"/" ~host:""
      ~query:["host", [Sys.getenv "FRAMEWORK_TEST_SOCKET"]; "user", ["framework_worker"];
              "dbname", ["framework_test"]] () in
  let config = get (Postgres.Config.runtime ~max_connections:1 ~checkout_timeout:3. ~uri:(Uri.to_string uri) ()) in
  let codec = get (D.Codec.enum [(), "summary"] ~equal:(fun () () -> true)) in
  let job = get (D.declare ~name:"monitoring.raise" ~version:1 ~codec) in
  let registry = get (B.registry [B.Declare job] [B.bind job (fun _ () -> sentinel ())]) in
  let adapter _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ = Ok (fun () -> Ok ()) in
  let app = get (Http.create [
    route Get "failure" "/failure" (fun () () -> sentinel ());
    route Get "success" "/success" (fun () () -> Http.text "healthy");
  ]) in
  get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let worker = get (W.create_logged ~sink ~read_traces:false ~pool registry [W.Register (job, adapter)]) in
    let input = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
    Eio.Fiber.fork_daemon ~sw (fun () ->
      let on_listening port = Printf.printf "LISTENING %d\n%!" port in
      (match Listener.run ~sw ~net:(Eio.Stdenv.net env) ~clock ~port:0 ~log_sink:sink ~on_listening app with
       | Ok () -> ()
       | Error _ -> prerr_endline "listener refused"; exit 3);
      `Stop_daemon);
    let rec commands () = match Eio.Buf_read.line input with
      | "work" ->
          let limits = get (S.limits ~slots:1 ~max_jobs:1 ~max_seconds:5 ()) in
          let summary = S.run ~clock ~stop:(fst (Eio.Promise.create ())) limits worker in
          Printf.printf "WORKED selected=%d failed=%d\n%!" summary.selected summary.failed;
          commands ()
      | "snapshot" -> print_snapshot (Counters.snapshot counters ~reset:false) buffer; commands ()
      | "reset" -> print_snapshot (Counters.snapshot counters ~reset:true) buffer; commands ()
      | _ -> failwith "invalid fixture command"
      | exception End_of_file -> Ok () in
    commands ()));
  exit 0
