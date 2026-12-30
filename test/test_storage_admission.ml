open Framework_db
module Model = Storage_quota_model

let fixture_uri variable role =
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "requires owned test environment";
  let raw = Sys.getenv variable in
  let uri = Uri.of_string raw in
  let socket = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let expected = ["dbname", ["framework_test"]; "host", [socket]; "user", [role]] in
  if Uri.scheme uri <> Some "postgresql" || Uri.host uri <> Some "" ||
     Uri.port uri <> None || Uri.path uri <> "/" || Uri.userinfo uri <> None ||
     Uri.fragment uri <> None || List.sort compare (Uri.query uri) <> expected
  then failwith "requires owned test role and socket";
  raw

let get = function Ok value -> value | Error e -> failwith (Error.message e)
let prepare stdenv =
  let uri = fixture_uri "FRAMEWORK_TEST_MIGRATION_URI" "framework_migrator" in
  let config = get (Postgres.Config.migration ~uri ()) in
  match Framework_migrate.Migrator.up ~stdenv config Model.migration with
  | Ok [_] -> ()
  | Ok _ | Error _ -> failwith "quota migration failed"

module Quota = Storage_quota_fixture

let code = function
  | Error.Invalid_data -> "DATA" | Invalid_config -> "CONFIG" | Commit_unknown -> "UNKNOWN"
  | Timeout -> "TIMEOUT" | Conflict -> "CONFLICT" | Database -> "DATABASE"
  | e -> failwith (Error.message e)

let result = function
  | Ok Quota.Admitted -> "ADMIT"
  | Ok (Quota.Exhausted seconds) -> "DENY " ^ string_of_int seconds
  | Error e -> "ERROR " ^ code e

let policy = function
  | [g; c; w; gl; pl; il; b] ->
      {Quota.generation = Int64.of_string g; capacity = int_of_string c; width_ms = Int64.of_string w;
       global_limit = int_of_string gl; peer_limit = int_of_string pl;
       identifier_limit = int_of_string il; sweep_size = int_of_string b}
  | _ -> failwith "invalid policy frame"

let checked_time_cases () =
  let ms n = get (Db_time.of_epoch_ms n) in
  let same a b = assert (Db_time.compare a b = 0) in
  let rejected = function Error Error.Invalid_data -> () | _ -> failwith "invalid sample accepted" in
  let floor = ms 1000L in
  rejected (Fixture_coordinator.observe ~floor (ms 999L));
  let preliminary = get (Fixture_coordinator.observe ~floor (ms 1010L)) in
  rejected (Fixture_coordinator.observe ~floor:preliminary (ms 1009L));
  same preliminary (get (Fixture_coordinator.observe ~floor:preliminary preliminary));
  let ending = get (Fixture_coordinator.window_end ~width_ms:1000L (ms 1999L)) in
  same ending (ms 2000L);
  assert (not (Fixture_coordinator.expired ~now:(ms 1999L) ending));
  assert (Fixture_coordinator.expired ~now:ending ending && Fixture_coordinator.expired ~now:(ms 2001L) ending);
  same (ms 3000L) (get (Fixture_coordinator.window_end ~width_ms:1000L ending));
  rejected (Fixture_coordinator.window_end ~width_ms:1000L (ms 253402300799999L));
  List.iter (fun (remaining, expected) ->
    assert (get (Fixture_coordinator.retry_seconds ~now:(ms 100L) (ms (Int64.add 100L remaining))) = expected))
    [-1L, 1; 0L, 1; 1L, 1; 1000L, 1; 1001L, 2; 2678400000L, 2678400]

let due_count pool epoch =
  "DUE " ^ string_of_int (get (Quota.due_count pool (Int64.of_string epoch)))

let business_rollback pool =
  let table = Query.table "quota_business" in
  let value = Query.column table "value" Sql_type.int64 in
  let update = Query.update table ~params:(Sql_type.scalar Sql_type.int64)
      [Query.set value (Query.param Sql_type.int64)] ~where:Query.all in
  match Postgres.use pool (fun s -> Postgres.transaction s (fun () ->
    match Postgres.exec s update 1L with
    | Ok 1 -> Error Error.Conflict
    | Ok _ -> Error Error.Invalid_data
    | Error e -> Error e)) with
  | Error Error.Conflict -> "ROLLED_BACK"
  | _ -> failwith "unexpected business result"

let worker env fields =
  let config = get (Postgres.Config.runtime ~max_connections:1 ~lock_timeout_ms:3000
      ~statement_timeout_ms:6000 ~uri:(fixture_uri "FRAMEWORK_TEST_APP_URI" "framework_app") ()) in
  let reader = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:1024 in
  let read () = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 45. (fun () -> Eio.Buf_read.line reader) in
  let dim = function "-" -> None | "EMPTY" -> Some "" | "LONG" -> Some (String.make 257 'x')
    | token -> Some token in
  get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    match Quota.of_pool ~policy:(policy fields) pool with
    | Error e -> Printf.printf "START_ERROR %s\n%!" (code e); Ok ()
    | Ok repo ->
        print_endline "READY";
        let rec loop () = match String.split_on_char ' ' (read ()) with
          | ["STOP"] -> Ok ()
          | id :: command ->
              let response = match command with
                | ["GO"; peer; ident] -> result (Quota.reserve repo ~peer:(dim peer) ~identifier:(dim ident))
                | ["DUE"; epoch] -> due_count pool epoch
                | ["SWEEP"] -> (match Quota.sweep repo with
                    | Ok n -> "SWEPT " ^ string_of_int n | Error e -> "ERROR " ^ code e)
                | ["BUSINESS"] -> business_rollback pool
                | ["CANCELLABLE"] ->
                    let cancelled = ref false in
                    let outcome = Eio.Fiber.first
                      (fun () -> try result (Quota.reserve repo ~peer:None ~identifier:None)
                        with Eio.Cancel.Cancelled _ as ex -> cancelled := true; raise ex)
                      (fun () -> if read () <> "CANCEL" then failwith "bad cancellation frame";
                        "CANCELLED") in
                    if outcome = "CANCELLED" && not !cancelled then failwith "cancellation did not propagate";
                    outcome
                | _ -> failwith "unexpected worker command" in
              Printf.printf "%d %s\n%!" (int_of_string id) response; loop ()
          | [] -> failwith "empty frame" in
        loop ()))

let () = Eio_main.run (fun env ->
  match Array.to_list Sys.argv with
  | [_; "prepare"] -> checked_time_cases (); prepare (env :> Caqti_eio.stdenv)
  | _ :: "worker" :: fields -> worker env fields
  | _ -> failwith "unexpected mode")
