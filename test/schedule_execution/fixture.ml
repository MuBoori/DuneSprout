open Framework_db
module S = Framework_schedule
module R = Framework_schedule_postgres
module P = Postgres
module M = Framework_migrate.Migration
module D = Queue_declaration
module B = Queue_bootstrap
module W = Queue_worker

let job =
  let codec = Result.get_ok (D.Codec.enum [(), "count"] ~equal:(fun () () -> true)) in
  Result.get_ok (D.declare_exclusive_job ~slot:1 ~name:"fixture.scheduled.exclusive" ~version:1 ~codec)

let schedule = Result.get_ok (S.create ~slot:1 ~name:"exclusive" ~every_minutes:1 ~job ())
let provision = Result.get_ok (W.Execution_mutex.provision job)
let migration = M.create ~version:"20261205090000" ~name:"install_execution_mutex"
    ~up:(R.schema @ W.Execution_mutex.schema @ [R.provision schedule;provision]) ~down:None

let checked = function Ok value -> value | Error error -> failwith (Error.code error)
let print value = Printf.printf "%s\n%!" value
let fixture_handler env mode context () =
  if mode = "hold" then (
    print "HANDLER";
    Eio.Time.sleep (Eio.Stdenv.clock env) 120.);
  if mode = "stale" then failwith "stale handler invoked";
  if mode = "retry" then B.Retry
  else if B.record_receipt context then B.Done else B.Retry

let with_pool ~stdenv ~setting ~user f =
  let config = checked (P.Config.local_runtime ~uri:(Sys.getenv setting) ~user ()) in
  checked (P.with_pool ~stdenv config (fun pool -> f pool; Ok ()))

let run = function
  | Ok (R.Dispatched receipt) -> Printf.printf "DISPATCHED %Ld %Ld\n%!" receipt.minute receipt.job_id
  | Ok (R.Already_dispatched receipt) -> Printf.printf "RECORDED %Ld %Ld\n%!" receipt.minute receipt.job_id
  | Ok _ -> print "NOT DISPATCHED"
  | Error (R.Database error) -> failwith (Error.code error)
  | Error (R.Commit_unknown _) -> failwith "commit_unknown"

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "fixture requires test profile";
  let stdenv = (env :> Caqti_eio.stdenv) in
  let registry mode = Result.get_ok (B.registry [B.Declare job] [B.bind job (fixture_handler env mode)]) in
  match Array.to_list Sys.argv |> List.tl with
  | ["migrate"] ->
      let config = checked (P.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_MIGRATION_DATABASE_URL") ()) in
      let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ [migration]) in
      (match Framework_migrate.Migrator.up ~stdenv config manifest with
       | Ok _ -> () | Error e -> failwith (Framework_migrate.Migrator.code e))
  | ["dispatch"] ->
      with_pool ~stdenv ~setting:"MUTEX_RUNNER_URI" ~user:"framework_schedule_runner" (fun pool ->
        let binding = Result.get_ok (R.bind ~pool (registry "normal") schedule Work_item_repository.adapter) in
        run (R.run binding))
  | ["worker"; mode] ->
      with_pool ~stdenv ~setting:"MUTEX_WORKER_URI" ~user:"framework_worker" (fun pool ->
        let worker = Result.get_ok (W.create ~pool (registry mode) [W.Register (job, Demo_work_effect.prepare)]) in
        let stop, _ = Eio.Promise.create () in
        let limits = Result.get_ok (Queue_dispatch.limits ~slots:1 ~max_jobs:1
            ~max_seconds:(if mode = "hold" then 18 else 1) ()) in
        let report = Queue_dispatch.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker in
        Printf.printf "%d %d %d %d %d\n%!" report.selected report.succeeded report.released report.unknown report.errors)
  | ["stale"] ->
      with_pool ~stdenv ~setting:"MUTEX_WORKER_URI" ~user:"framework_worker" (fun pool ->
        let worker = Result.get_ok (W.create ~pool (registry "stale") [W.Register (job, Demo_work_effect.prepare)]) in
        match checked (W.claim_one worker ~name:(D.name job) ~version:(D.version job)) with
        | W.Acquired lease ->
            print "LEASE";
            ignore (read_line ());
            let execution = checked (W.perform lease) in
            let close = checked (W.release lease) in
            if execution = W.Ownership_lost && close = W.Lost then print "FENCED"
            else failwith "stale worker delivered an effect"
        | _ -> failwith "expected a lease")
  | _ -> invalid_arg "execution mutex fixture operation"
