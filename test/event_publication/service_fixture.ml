module B = Queue_bootstrap
module P = Demo_report_plan
module Service = Demo_report_service
module Pg = Framework_db.Postgres
let checked = function Ok x -> x | Error _ -> failwith "event fixture setup"

let () = Eio_main.run @@ fun env ->
  let command = Sys.argv.(1) in
  if command = "trace-install" then
    List.iter (fun action -> Printf.printf "%s;\n" (Framework_db.Schema.sql action))
      Queue_storage.Trace.install
  else
  let jobs = [P.index_job; P.audit_job] in
  let registry = checked (B.registry (List.map (fun j -> B.Declare j) jobs)
    (List.map (fun job -> B.bind job (fun _ _ -> failwith "publisher invoked a handler")) jobs)) in
  let config = checked (Pg.Config.local_runtime ~user:"framework_producer"
    ~uri:(Sys.getenv "FRAMEWORK_QUEUE_PRODUCER_DATABASE_URL") ()) in
  checked (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    if command = "alternate" then (
      let module Alternate = Alternate_service.P in
      let jobs = [Alternate.index_job; Alternate.audit_job] in
      let registry = checked (B.registry (List.map (fun job -> B.Declare job) jobs)
        (List.map (fun job -> B.bind job (fun _ _ -> B.Done)) jobs)) in
      print_endline (if Result.is_error (Alternate_service.bind ~pool registry) then "invalid_plan" else "accepted");
      Ok ()) else
    let service = checked (Service.bind ~pool registry) in
    let action = match command with
      | "publish" -> Service.publish
      | "publish-traced" | "publish-cancel" ->
          let random = Cstruct.create 16 in
          Eio.Flow.read_exact (Eio.Stdenv.secure_random env) random;
          let trace = Option.get (Framework_core.Trace_id.Adapter.of_bytes (Cstruct.to_string random)) in
          Service.publish_traced ~trace
      | "status" -> Service.status
      | _ -> invalid_arg "fixture command" in
    let mode = Option.get (P.decode Sys.argv.(3)) in
    let publish () = Some (action service ~event_id:Sys.argv.(2) mode) in
    let result = if command = "publish-cancel" then
        let control = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
        Eio.Fiber.first publish (fun () ->
          assert (Eio.Buf_read.line control = "CANCEL"); None)
      else publish () in
    let describe_result = function
      | Service.Committed rows ->
          let describe (r:Service.delivery) =
            Printf.sprintf "%d/%d/%s/%d/%b" r.slot r.order r.listener r.version r.receipt_present in
          String.concat "," (List.map describe rows)
      | Not_observed -> "absent" | Conflict -> "conflict" | Invalid -> "invalid" | Full -> "full"
      | Commit_unknown -> "unknown" | Unavailable -> "unavailable" | Indeterminate -> "indeterminate" in
    print_endline (Option.fold ~none:"cancelled" ~some:describe_result result); Ok ()))
