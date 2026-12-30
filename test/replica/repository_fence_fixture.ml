open Framework_db
module Pg = Postgres
module R = Pg.Read_router
module U = Pg.Unit_of_work
module Notes = Demo_data.Notes_repository
let ( let* ) = Result.bind
let checked = function Ok x -> x | Error _ -> failwith "repository fence operation rejected"
let equal label expected actual = if expected <> actual then failwith label
let input body = checked (Notes.decode_create ["body", body])
let update body = checked (Notes.decode_update ["body", body])
let config ~user variable = checked (Pg.Config.local_runtime ~user ~uri:(Sys.getenv variable) ())

let exercise ~stdenv =
  let primary = config ~user:"route_primary_reader" "FRAMEWORK_TEST_ROUTE_PRIMARY" in
  let standby = config ~user:"route_standby_reader" "FRAMEWORK_TEST_ROUTE_STANDBY" in
  let writer = config ~user:"framework_app" "FRAMEWORK_TEST_FENCE_WRITER" in
  Pg.with_pool ~stdenv primary (fun primary ->
    Pg.with_pool ~stdenv standby (fun standby ->
      Pg.with_pool ~stdenv writer (fun writer_pool ->
        Pg.with_pool ~stdenv writer (fun other_pool ->
          let repo = Notes.of_pool writer_pool in
          let other = Notes.of_pool other_pool in
          let router = R.create ~primary ~standby in
          let fenced = checked (Notes.with_fences repo ~router
            ~system_identifier:(Sys.getenv "FRAMEWORK_TEST_FENCE_SYSTEM")
            ~timeline:(Int64.of_string (Sys.getenv "FRAMEWORK_TEST_FENCE_TIMELINE"))) in
          let escaped = ref None in
          let rejected = Notes.run_fenced fenced (fun work ->
            escaped := Some work;
            let* _ = Notes.create ~work repo (input "rolled back across pools") in
            equal "foreign pool cannot enlist an identical login" (Error Error.Closed)
              (Notes.create ~work other (input "wrong repository"));
            Ok ()) in
          equal "swallowed foreign join aborted the whole fenced transaction"
            (Error Error.Rollback_only) rejected;
          equal "pooled writer remained empty after rollback" (Ok []) (Notes.list repo ());
          equal "retained unit cannot be reused" (Error Error.Closed)
            (Notes.create ~work:(Option.get !escaped) repo (input "escaped"));
          let aborted = Notes.run_fenced fenced (fun work ->
            let* _ = Notes.create ~work repo (input "callback rollback") in
            Error Error.Conflict) in
          equal "callback failure rolls back all repository effects" (Error Error.Conflict) aborted;
          let rejected_callback = Notes.run_fenced fenced (fun work ->
            let* _ = Notes.create ~work repo (input "joined callback rollback") in
            equal "joined callback failed" (Error Error.Conflict)
              (Pg.in_work ~pool:writer_pool work (fun _ -> Error Error.Conflict));
            Ok ()) in
          equal "swallowing a joined callback error still vetoes commit"
            (Error Error.Rollback_only) rejected_callback;
          let started, signal_started = Eio.Promise.create () in
          Eio.Fiber.first
            (fun () -> ignore (Notes.run_fenced fenced (fun work ->
               let* _ = Notes.create ~work repo (input "cancelled note") in
               Eio.Promise.resolve signal_started ();
               Eio.Fiber.await_cancel ())))
            (fun () -> Eio.Promise.await started);
          equal "cancelled work released the writer without committing" (Ok []) (Notes.list repo ());
          let confirmed = checked (Notes.run_fenced fenced (fun work ->
            equal "the same writer cannot nest a fenced work unit" (Error Error.Nested_transaction)
              (Notes.run_fenced fenced (fun _ -> failwith "nested callback was invoked"));
            let* created = Notes.create ~work repo (input "initial note") in
            let id = Notes.id created in
            let* changed = Notes.update ~work repo id (update "committed note") in
            equal "the same transaction saw and updated its insert" true changed;
            let* found = Notes.find ~work repo id in
            Ok (Option.get found))) in
          let note, fence = match confirmed with
            | R.Fenced (note, fence) -> note, fence
            | R.Committed_without_fence _ -> failwith "fence unexpectedly missing" in
          equal "primary returns committed note" "committed note" (Notes.body note);
          equal "lagged repository read did not use primary" (Error R.Fence_lag)
            (Notes.find_after fenced fence (Notes.id note));
          print_endline "repository-fence-paused";
          equal "resume handshake" "resumed" (read_line ());
          let caught_up = checked (Notes.find_after fenced fence (Notes.id note)) in
          equal "replayed committed note" "committed note" (Notes.body (Option.get caught_up));
          Ok ()))))

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  if Sys.argv.(1) = "migrate" then (
    let module M = Framework_migrate.Migration in
    let migration = checked (Pg.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
    let notes = List.find (fun entry -> M.name entry = "create_notes") (M.entries Demo_data.App_migrations.manifest) in
    ignore (checked (Framework_migrate.Migrator.up ~stdenv migration (M.manifest [notes]))))
  else ignore (checked (exercise ~stdenv));
  print_endline "repository-fence-verified"
