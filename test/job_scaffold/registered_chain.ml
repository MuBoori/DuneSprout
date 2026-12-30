open Framework_db
module Pg = Postgres
module D = Queue_declaration
module C = Queue_producer.Chain
module W = Queue_worker
module Step = Job_index_bookmarks_v1

let checked = function Ok value -> value | Error _ -> failwith "generated chain fixture failed"

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned PostgreSQL fixture required";
  match Sys.argv.(1) with
  | "migrate" ->
      let module M = Framework_migrate.Migration in
      let config = checked (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
      let chain = M.create ~version:"20261205000002" ~name:"install_job_chains"
          ~up:Queue_storage.Chain.install ~down:None in
      let manifest = M.manifest [M20261204020000_create_queue_storage.migration;
                                 M20261204020001_create_work_items.migration; chain] in
      ignore (checked (Framework_migrate.Migrator.up ~stdenv config manifest))
  | "chain-submit" | "chain-status" | "chain-work" as operation ->
      let role = if operation = "chain-work" then "framework_worker" else "framework_producer" in
      let registry = checked App_jobs.registry in
      let config = checked (Pg.Config.local_runtime ~user:role
                              ~uri:(Sys.getenv "FRAMEWORK_TEST_SCAFFOLDED_JOB_URI") ()) in
      checked (Pg.with_pool ~stdenv config (fun pool ->
        let plan = checked (C.plan registry [C.Step (Step.job, Step.Run); C.Step (Step.job, Step.Run)]) in
        let id = checked (D.Chain_key.id "0123456789abcdef01234567") in
        (match operation with
         | "chain-work" ->
             let worker = checked (W.create ~pool registry [
               W.Register (Job_refresh_bookmarks_v3.job, Demo_work_effect.prepare);
               W.Register (Step.job, Demo_work_effect.prepare)]) in
             (match checked (W.claim_one worker ~name:(D.name Step.job) ~version:(D.version Step.job)) with
              | W.Acquired lease ->
                  assert (checked (W.perform lease) = W.Handled Queue_bootstrap.Done);
                  assert (checked (W.settle lease `Succeeded) = W.Current);
                  print_endline "done"
              | W.Empty -> print_endline "empty"
              | _ -> failwith "chain step unavailable")
         | action ->
             let query = if action = "chain-submit" then C.submit else C.status in
             (match query ~pool ~adapter:Work_item_repository.adapter id plan with
              | C.Observed [C.Waiting; C.Dormant] -> print_endline "waiting,dormant"
              | C.Observed [C.Succeeded; C.Waiting] -> print_endline "succeeded,waiting"
              | C.Observed [C.Succeeded; C.Succeeded] -> print_endline "succeeded,succeeded"
              | _ -> failwith "unexpected chain phase"));
        Ok ()))
  | _ -> invalid_arg "fixture operation"
