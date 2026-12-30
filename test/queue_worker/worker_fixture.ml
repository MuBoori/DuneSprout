open Framework_db
module B = Queue_bootstrap
module D = Queue_declaration
module Worker = Queue_worker
let ( let* ) = Result.bind
let get = function Ok value -> value | Error error -> failwith (Error.message error)
let declared = function Ok value -> value | Error _ -> failwith "registration"
let name = "demo.process_work_item"
let ownership = function Worker.Current -> "CURRENT" | Lost -> "LOST"
let reply render = function
  | Ok value -> render value
  | Error Error.Commit_unknown -> "UNKNOWN"
  | Error Error.Invalid_data -> "INVALID"
  | Error Error.Closed -> "CLOSED"
  | Error e -> failwith (Error.message e)

let () = Eio_main.run (fun env ->
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned cluster required";
  let socket = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let dir = match Sys.argv.(2) with
    | "direct" -> socket
    | "ack" -> Filename.concat (Filename.dirname socket) "ack"
    | _ -> failwith "fixture endpoint" in
  let uri = Uri.make ~scheme:"postgresql" ~path:"/" ~host:""
      ~query:["host",[dir];"user",["framework_worker"];"dbname",["framework_test"]] () in
  let cfg = get (Postgres.Config.runtime ~max_connections:1 ~lock_timeout_ms:5000 ~statement_timeout_ms:7000
                   ~uri:(Uri.to_string uri) ()) in
  let compiled_demo = Sys.argv.(1) = "demo" in
  let version = if compiled_demo then 1 else int_of_string Sys.argv.(1) in
  let codec = declared (D.Codec.enum [false,"summary"; true,"count"] ~equal:Bool.equal) in
  let job = declared (D.declare ~name ~version ~codec) in
  let park = ref None and park_effect = ref None in
  let captured = ref (fun () -> false) and handlers = ref 0 in
  let binding = B.bind job (fun ctx _ ->
    incr handlers;
    captured := (fun () -> B.record_receipt ctx);
    (match !park with Some resolver -> Eio.Promise.resolve resolver (); Eio.Fiber.await_cancel () | None -> ());
    let foreign = Eio.Switch.run (fun sw ->
      Eio.Promise.await (Eio.Fiber.fork_promise ~sw (fun () -> B.record_receipt ctx))) in
    (match foreign with Ok false -> () | _ -> failwith "escaped execution fiber");
    if B.record_receipt ctx then B.Done else B.Retry) in
  let registry = declared (B.registry [B.Declare job] [binding]) in
  let reader = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:256 in
  get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
    let adapter access ~job_id ~operation_id ~encoded_payload =
      let* apply = Demo_work_effect.prepare access ~job_id ~operation_id ~encoded_payload in
      Ok (fun () ->
        let* () = apply () in
        match !park_effect with
        | None -> Ok ()
        | Some signal -> Eio.Promise.resolve signal (); Eio.Fiber.await_cancel ()) in
    let service = declared (if compiled_demo then Demo_work_registry.worker ~pool
      else Worker.create ~pool registry [Register (job, adapter)]) in
    let saved = ref None in
    let lease () = Option.get !saved in
    let rec loop () =
      let command = Eio.Buf_read.line reader in
      if command = "STOP" then Ok () else (
        let response = match command with
          | "CLAIM" -> reply (function
            | Worker.Empty -> "EMPTY" | Terminalized -> "TERMINAL" | Repair_required -> "REPAIR"
            | Acquired lease -> saved := Some lease; "ACQUIRED")
              (Worker.claim_one service ~name ~version)
          | "RENEW" -> reply ownership (Worker.renew (lease ()))
          | "RELEASE" -> reply ownership (Worker.release (lease ()))
          | "REJECT" -> reply ownership (Worker.settle (lease ()) `Rejected)
          | "SUCCEED" -> reply ownership (Worker.settle (lease ()) `Succeeded)
          | "PERFORM" -> reply (function Worker.Ownership_lost -> "LOST"
              | Handled Done -> "DONE" | Handled Retry -> "RETRY" | Handled Reject -> "REJECT")
              (Worker.perform (lease ()))
          | ("PARK_CANCEL" | "CANCEL_EFFECT") as operation ->
              let waiting, signal = Eio.Promise.create () in
              let gate = if operation = "CANCEL_EFFECT" then park_effect else park in
              gate := Some signal;
              let result = Eio.Fiber.first
                  (fun () -> ignore (Worker.perform (lease ())); "RETURNED")
                  (fun () -> Eio.Promise.await waiting;
                     if Worker.perform (lease ()) <> Error Error.Closed then failwith "duplicate handler";
                     if operation = "PARK_CANCEL" then get (Postgres.use pool (fun _ -> Ok ()));
                     "QUIESCED") in
              gate := None; result
          | "ESCAPED" -> if !captured () then "ACTIVE" else "CLOSED"
          | "COUNT" -> string_of_int !handlers
          | _ -> failwith "fixture command" in
        print_endline response; loop ()) in
    print_endline "READY"; loop ())))
