open Framework_db
module Pg = Postgres
module D = Queue_declaration
module C = Queue_producer.Chain
module W = Queue_worker
module Step = Job_index_bookmarks_v1
module Success = Job_finish_bookmarks_v1
module Failure = Job_record_bookmark_failure_v1

let checked = function Ok value -> value | Error _ -> failwith "generated callback fixture failed"

let phase = function
  | C.Dormant -> "dormant" | C.Waiting -> "waiting" | C.Leased -> "leased"
  | C.Succeeded -> "succeeded" | C.Stopped -> "stopped"
  | C.Failed _ -> "failed" | C.Pruned _ -> "pruned"

let outcome = function
  | C.Observed phases -> String.concat "," (List.map phase phases)
  | _ -> failwith "unexpected chain result"

let observation (result : C.observation) =
  let show = Option.fold ~none:"absent" ~some:phase in
  String.concat "|" [outcome result.chain;show result.on_success;show result.on_failure]

let migrate ~stdenv =
  let module M = Framework_migrate.Migration in
  let config = checked (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let chain = M.create ~version:"20261204020002" ~name:"install_job_chains"
    ~up:Queue_storage.Chain.install ~down:None in
  let callbacks = M.create ~version:"20261204020003" ~name:"expand_job_chain_callbacks"
    ~up:Queue_storage.Chain.callbacks_install ~down:None in
  let manifest = M.manifest [M20261204020000_create_queue_storage.migration;
    M20261204020001_create_work_items.migration; chain; callbacks] in
  ignore (checked (Framework_migrate.Migrator.up ~stdenv config manifest))

let work pool registry command =
  let worker = checked (W.create ~pool registry [
    W.Register (Job_refresh_bookmarks_v3.job, Demo_work_effect.prepare);
    W.Register (Job_deliver_digest_v2.job, Demo_work_effect.prepare);
    W.Register (Step.job, Demo_work_effect.prepare);
    W.Register (Success.job, Demo_work_effect.prepare);
    W.Register (Failure.job, Demo_work_effect.prepare)]) in
  let claim job = W.claim_one worker ~name:(D.name job) ~version:(D.version job) in
  let claimed = match command with
    | "work-success" -> claim Success.job
    | "work-failure" -> claim Failure.job
    | _ -> claim Step.job in
  match checked claimed with
  | W.Acquired lease ->
      if command = "reject-step" then assert (checked (W.settle lease `Rejected) = W.Current)
      else begin
        assert (checked (W.perform lease) = W.Handled Queue_bootstrap.Done);
        assert (checked (W.settle lease `Succeeded) = W.Current)
      end;
      "done"
  | W.Empty -> "empty"
  | _ -> failwith "registered job unavailable"

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned PostgreSQL fixture required";
  match List.tl (Array.to_list Sys.argv) with
  | ["migrate"] -> migrate ~stdenv
  | [command;id] ->
      let member_operation = List.mem command ["submit";"observe"] in
      let role = if member_operation then "framework_producer" else "framework_worker" in
      let config = checked (Pg.Config.local_runtime ~user:role
        ~uri:(Sys.getenv "FRAMEWORK_TEST_SCAFFOLDED_JOB_URI") ()) in
      let registry = checked App_jobs.registry in
      let compiled = checked (Chain_catalog.load registry) in
      let plan = Option.get (C.Catalog.find compiled ~name:"bookmarks.refresh" ~version:2) in
      let id = checked (D.Chain_key.id id) in
      let adapter = Work_item_repository.adapter in
      checked (Pg.with_pool ~stdenv config (fun pool ->
        let response = match command with
          | "submit" -> outcome (C.submit ~pool ~adapter id plan)
          | "observe" -> observation (C.status_with_callbacks ~pool ~adapter id plan)
          | _ -> work pool registry command in
        print_endline response;
        Ok ()))
  | _ -> invalid_arg "fixture operation"
