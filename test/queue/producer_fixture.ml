module Service = Demo_work_submission
module B = Queue_bootstrap
module Pg = Framework_db.Postgres

let checked = function Ok x -> x | Error _ -> failwith "fixture setup failed"
let print = function
  | Service.Committed { receipt_present; _ } -> if receipt_present then "committed_effect" else "committed"
  | Service.Committed_pruned { receipt_present } -> if receipt_present then "pruned_effect" else "pruned"
  | Service.Not_observed -> "not_observed" | Service.Conflict -> "conflict"
  | Service.Full -> "full" | Service.Indeterminate -> "indeterminate"
  | Service.Invalid -> "invalid" | Service.Commit_unknown -> "commit_unknown"
  | Service.Unavailable -> "unavailable"

let () = Eio_main.run @@ fun env ->
  let job = Service.job in
  let register job = checked (B.registry [B.Declare job] [B.bind job (fun _ _ -> B.Done)]) in
  let config = checked (Pg.Config.runtime ~lock_timeout_ms:5000 ~statement_timeout_ms:6000 ~uri:(Sys.getenv "FRAMEWORK_TEST_PRODUCER_URI") ()) in
  checked (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let service = checked (Service.bind ~pool (register job)) in
    let mode = match Sys.argv.(3) with "summary" -> Service.Summary | "count" -> Service.Count
      | _ -> failwith "bad fixture mode" in
    let action = match Sys.argv.(1) with "submit" -> Service.submit | "status" -> Service.status
      | _ -> failwith "bad fixture action" in
    let outcome = action service ~operation_id:Sys.argv.(2) mode ~delay_ms:(Int64.of_string Sys.argv.(4)) in
    print_endline (print outcome); Ok ()))
