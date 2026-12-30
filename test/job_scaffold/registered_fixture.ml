(* Installed-package fixture. A reviewed adapter binds the generated job to
   the demo's immutable durable intent and receipt tables. *)
open Framework_db
module Pg = Postgres
module Job = Job_refresh_bookmarks_v3
module Producer = Queue_producer
module Worker = Queue_worker
let get = function Ok value -> value | Error _ -> failwith "job fixture failed"
let operation_id = "34de39a587f8d1a2cff03b32f7ef9015"

let () = Eio_main.run @@ fun env ->
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned test cluster required";
  let operation = Sys.argv.(1) in
  let role = match operation with
    | "submit" | "status" -> "framework_producer"
    | "work" -> "framework_worker"
    | _ -> invalid_arg "fixture command" in
  let config = get (Pg.Config.local_runtime ~user:role ~uri:(Sys.getenv "FRAMEWORK_TEST_SCAFFOLDED_JOB_URI") ()) in
  let registry = get App_jobs.registry in
  get (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    (match operation with
     | "submit" | "status" ->
         let producer = get (Producer.bind ~pool registry Job.job Work_item_repository.adapter) in
         let action = if operation = "submit" then Producer.submit else Producer.status in
         (match action producer ~operation_id Job.Run ~delay_ms:0L with
          | Producer.Committed {phase=Waiting; receipt_present=false} -> print_endline "WAITING"
          | Producer.Committed {phase=Terminal Succeeded; receipt_present=true} -> print_endline "SUCCEEDED"
          | _ -> failwith "unexpected submission result")
     | "work" ->
         let worker = get (Worker.create ~pool registry [Register (Job.job, Demo_work_effect.prepare)]) in
         let name = Queue_declaration.name Job.job and version = Queue_declaration.version Job.job in
         (match get (Worker.claim_one worker ~name ~version) with
          | Worker.Empty -> print_endline "EMPTY"
          | Acquired lease ->
              assert (get (Worker.perform lease) = Handled Queue_bootstrap.Done);
              assert (get (Worker.settle lease `Succeeded) = Current);
              print_endline "DONE"
          | _ -> failwith "unexpected claim")
     | _ -> assert false);
    Ok ()))
