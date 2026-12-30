module P = Framework_db.Postgres
module W = Queue_worker
let checked = function Ok x -> x | Error _ -> failwith "fixture failed"
let () = Eio_main.run @@ fun env ->
  let config = checked (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_WORKER_URI") ()) in
  checked (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let worker = checked (Demo_work_registry.worker ~pool) in
    let name,version = match W.registered_jobs worker with [pair] -> pair | _ -> failwith "registry" in
    match checked (W.claim_one worker ~name ~version) with
    | W.Empty -> print_endline "empty"; Ok ()
    | W.Terminalized -> failwith "unexpected terminalization"
    | W.Repair_required -> failwith "unexpected damaged work item"
    | W.Acquired lease ->
        (match checked (W.perform lease) with
         | W.Handled Queue_bootstrap.Done ->
             assert (checked (W.settle lease `Succeeded) = W.Current);
             print_endline "processed"; Ok ()
         | _ -> failwith "unexpected disposition")))
