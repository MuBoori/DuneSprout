open Framework_db
module S = Framework_schedule
module R = Framework_schedule_postgres
module P = Postgres
module M = Framework_migrate.Migration
let checked = function Ok value -> value | Error error -> failwith (Error.code error)
let day () =
  let wall = int_of_string (Sys.getenv "FRAMEWORK_TEST_DAILY_WALL") in
  let zone = Option.get (S.Timezone.find (Sys.getenv "FRAMEWORK_TEST_DAILY_ZONE")) in
  Result.get_ok (S.create_daily ~slot:1 ~name:"zoned_daily" ~zone
    ~hour:(wall / 60) ~minute:(wall mod 60) ~job:Demo_work_submission.job Demo_work_submission.Summary)

let weekly () =
  let wall = int_of_string (Sys.getenv "FRAMEWORK_TEST_WEEKLY_WALL") in
  let zone = Option.get (S.Timezone.find "Pacific/Kiritimati") in
  let days = [|S.Monday;S.Tuesday;S.Wednesday;S.Thursday;S.Friday;S.Saturday;S.Sunday|] in
  let day = days.(int_of_string (Sys.getenv "FRAMEWORK_TEST_WEEKLY_DAY") - 1) in
  Result.get_ok (S.weekly_on ~slot:2 ~name:"zoned_weekly" ~zone ~day
    ~hour:(wall / 60) ~minute:(wall mod 60) ~job:Demo_work_submission.job Demo_work_submission.Summary)

let monthly () =
  let wall = int_of_string (Sys.getenv "FRAMEWORK_TEST_MONTHLY_WALL") in
  let day = int_of_string (Sys.getenv "FRAMEWORK_TEST_MONTHLY_DAY") in
  let zone = Option.get (S.Timezone.find "Pacific/Kiritimati") in
  Result.get_ok (S.monthly_on ~slot:3 ~name:"zoned_monthly" ~zone ~day
    ~hour:(wall / 60) ~minute:(wall mod 60) ~job:Demo_work_submission.job Demo_work_submission.Summary)

let result state = Printf.printf "%s\n" state
let receipt state (row:R.receipt) = Printf.printf "%s %Ld %Ld\n" state row.minute row.job_id

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let declaration = day () in
  match Array.to_list Sys.argv |> List.tl with
  | ["migrate"] ->
      let config = checked (P.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_MIGRATION_DATABASE_URL") ()) in
      let migration = M.create ~version:"20261205090000" ~name:"test_daily_schedule"
        ~up:(R.schema @ [R.provision declaration;R.provision (weekly ());R.provision (monthly ())]) ~down:None in
      let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ [migration]) in
      (match Framework_migrate.Migrator.up ~stdenv config manifest with
       | Ok _ -> () | Error error -> failwith (Framework_migrate.Migrator.code error))
  | ("run" | "status" | "identified-status" |
     "weekly-run" | "weekly-status" | "weekly-identified-status" |
     "monthly-run" | "monthly-status" | "monthly-identified-status" as command) :: rest ->
      let declaration =
        if String.starts_with ~prefix:"weekly-" command then weekly ()
        else if String.starts_with ~prefix:"monthly-" command then monthly ()
        else declaration in
      let config = checked (P.Config.local_runtime ~user:"framework_schedule_runner"
        ~uri:(Sys.getenv "FRAMEWORK_TEST_DAILY_URI") ()) in
      checked (P.with_pool ~stdenv config (fun pool ->
        (match command,rest with
         | ("run" | "weekly-run" | "monthly-run"),[] ->
             let registry = Result.get_ok Demo_work_registry.registry in
             let bound = Result.get_ok (R.bind ~pool registry declaration Work_item_repository.adapter) in
             (match R.run bound with
              | Ok (R.Dispatched r) -> receipt "dispatched" r
              | Ok (R.Already_dispatched r) -> receipt "already_dispatched" r
              | Ok R.Disabled -> result "disabled"
              | Ok R.Maintenance -> result "maintenance"
              | Ok R.Not_due -> result "not_due"
              | Ok R.Window_elapsed -> result "window_elapsed"
              | Error (R.Database error) -> result (Error.code error)
              | Error (R.Commit_unknown _) -> result "commit_unknown")
         | ("status" | "identified-status" | "weekly-status" | "weekly-identified-status" |
            "monthly-status" | "monthly-identified-status"),[minute] ->
             let minute = Int64.of_string minute in
             let observation =
               if command = "status" || command = "weekly-status" || command = "monthly-status"
               then R.observe ~pool declaration ~minute
               else
                 let slots = Query.table "fw_schedule_slots_v1" in
                 let slot = Query.column slots "slot" Sql_type.int64 in
                 let admission = Query.Read.find slots ~params:(Sql_type.scalar Sql_type.int64)
                   (Query.field slot) ~where:(Query.equal slot (Query.param Sql_type.int64)) in
                 let registered = Int64.of_int (S.slot declaration) in
                 R.observe_identified ~pool declaration ~minute ~admission ~params:registered
                   ~admit:((=) (Some registered))
                 |> Result.map (function
                     | Some observed, Some outcome when observed = registered -> outcome
                     | _ -> failwith "registered slot not admitted") in
             (match observation with
              | Ok (R.Recorded r) -> receipt "recorded" r
              | Ok R.Not_observed -> result "not_observed"
              | Ok R.Evidence_expired -> result "evidence_expired"
              | Error (R.Database error) -> result (Error.code error)
              | Error (R.Commit_unknown _) -> result "commit_unknown")
         | _ -> invalid_arg "daily fixture arguments");
        Ok ()))
  | _ -> invalid_arg "daily fixture command"
