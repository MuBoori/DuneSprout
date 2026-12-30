(* Independent producer-role consumer of retained evidence. No worker,
   maintenance, listener adapter or event catalog is linked. *)
open Framework_db
module W = Postgres.Work
module Q = Query
module G = Queue_storage.Columns.Gate
module D = Demo_event_tables.Delivery
module R = Demo_event_tables.Request
let ( let* ) = Result.bind
let key = Sql_type.scalar Sql_type.int64
let gate = Q.lock_key (Q.Key.unique G.gate_key) (Q.field G.gate_key)
let delivery = Q.find D.table ~params:key
  (Q.pair (Q.pair (Q.field D.occurrence_id) (Q.field D.slot))
     (Q.pair (Q.field D.original_job_id) (Q.field D.pruned_job_id)))
  ~where:(Q.equal D.id (Q.param Sql_type.int64))
let report = Q.find R.table ~params:key (Q.field R.id)
    ~where:(Q.equal R.occurrence_id (Q.param Sql_type.int64))

let () = Eio_main.run (fun env ->
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned cluster required";
  let delivery_id = Int64.of_string Sys.argv.(1) in
  let user = "framework_producer" in
  let endpoint = Uri.make ~scheme:"postgresql" ~host:"" ~path:"/"
      ~query:["host",[Sys.getenv "FRAMEWORK_TEST_SOCKET"];"user",[user];"dbname",["framework_test"]] () in
  let result =
    let* cfg = Postgres.Config.local_runtime ~user ~uri:(Uri.to_string endpoint) () in
    Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
      Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun work -> W.with_access ~pool work (fun access ->
        let* locked = W.lock access gate 1L in
        let* row = W.find_opt access delivery delivery_id in
        match locked, row with
        | Some 1L, Some ((occurrence,(0L | 1L as slot)),(original,Some pruned))
          when original = pruned && original > 0L ->
            let* request = W.find_opt access report occurrence in
            (match request with
             | Some report_id -> Demo_event_evidence.observe_effect access ~slot:(Int64.to_int slot)
                                  ~delivery_id ~report_id
             | None -> Error Error.Invalid_data)
        | _ -> Error Error.Invalid_data))) in
  print_endline (match result with Ok true -> "PRESENT" | Ok false -> "ABSENT" | Error _ -> "INDETERMINATE"))
