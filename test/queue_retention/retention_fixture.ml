module P = Framework_db.Postgres
module M = Queue_maintenance
let checked = function Ok x -> x | Error _ -> failwith "fixture failed"
let () = Eio_main.run (fun env ->
  let config = checked (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_MAINTENANCE_URI") ()) in
  checked (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let r = Demo_work_pruning.prune ~pool ~limit:(int_of_string Sys.argv.(1)) in
    let stop = match r.stop with M.Empty -> "empty" | Limit -> "limit"
      | Retention_blocked -> "blocked" | Repair_required -> "repair"
      | Indeterminate -> "unknown" | Unavailable -> "unavailable" | Invalid_limit -> "invalid" in
    Printf.printf "%d %s\n" r.pruned stop; Ok ())))
