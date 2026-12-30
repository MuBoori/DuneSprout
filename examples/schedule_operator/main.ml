open Cmdliner
module P = Framework_db.Postgres
module E = Framework_db.Error
module M = Framework_migrate.Migration
module Migrator = Framework_migrate.Migrator
module S = Framework_schedule
module R = Framework_schedule_postgres
module C = Cli_command
module X = Framework_audit_command

let ( let* ) = Result.bind
let contract = "schedule-operator-output-v4"
let audit_contract = "audit-output-v4"
let string value = `String value
let sample = Result.get_ok (S.create ~slot:1 ~name:"sample_count" ~every_minutes:1
  ~job:Demo_work_submission.job Demo_work_submission.Count)
let registry = Result.get_ok Demo_work_registry.registry
let catalog = Result.get_ok (S.catalog [S.Entry sample])
module Q = Framework_db.Query
module T = Framework_db.Sql_type
module Schema = Framework_db.Schema

let installations = Q.table "fw_schedule_example_installation"
let installation_slot = Q.column installations "slot" T.int64
let installation_type = T.text ~max_bytes:36 ()
let installation_id = Q.column installations "identity" installation_type
let installation_schema = [
  Schema.create_table installations [
    Schema.key_column (Q.Key.unique installation_slot);
    Schema.Default.incarnation installation_id];
  Schema.Check.(add (make ~name:"fw_schedule_installation_singleton" (value installation_slot Eq 1L)));
  Schema.seed_int64_row installations [installation_slot,1L];
]
let installation_lookup find =
  find installations ~params:(T.scalar T.int64) (Q.field installation_id)
    ~where:(Q.equal installation_slot (Q.param T.int64))

let installation_query = installation_lookup Q.find
let installation_read = installation_lookup Q.Read.find

let valid_installation value =
  String.length value = 36 &&
  List.for_all (fun i -> match i with
    | 8 | 13 | 18 | 23 -> value.[i] = '-'
    | _ -> match value.[i] with '0'..'9' | 'a'..'f' -> true | _ -> false)
    (List.init 36 Fun.id)

let installation access =
  let* found = P.Work.find_opt access installation_query 1L in
  match found with Some id when valid_installation id -> Ok id | _ -> Error E.Invalid_data

let manifest = M.manifest [
  M20261204020000_create_queue_storage.migration;
  M20261204020001_create_work_items.migration;
  M.create ~version:"20261205090000" ~name:"install_sample_schedule"
    ~up:(installation_schema @ R.schema @ [R.provision sample]) ~down:None;
]

type issue = {status:int; code:string; message:string; recovery:Yojson.Basic.t option}
let fail status code message = Error {status;code;message;recovery=None}
let database error = {status=4;code=E.code error;message=E.message error;recovery=None}
(* The last envelope error code: an audited write records it as its failed
   outcome code. *)
let last_failure = ref None
let emit ~json operation result =
  let status, fields = match result with
    | Ok data -> 0,["ok",`Bool true;"data",data]
    | Error error ->
        last_failure := Some error.code;
        let recovery = Option.fold ~none:[] ~some:(fun value -> ["recovery",value]) error.recovery in
        error.status,["ok",`Bool false;"error",`Assoc (
          ["code",string error.code;"message",string error.message] @ recovery)] in
  let value = `Assoc (["schema_version",`Int 1;"operation",string operation] @ fields) in
  print_endline (if json then Yojson.Basic.to_string value else Yojson.Basic.pretty_to_string value);
  status

let guard ~writes ~force =
  match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("test" | "development") -> Ok ()
  | None | Some "production" when writes && not force ->
      fail 3 "production_guard" "Production writes require --force and separate operator authorization"
  | None | Some "production" -> Ok ()
  | Some _ -> fail 2 "invalid_environment" "Invalid FRAMEWORK_ENV"

let config key make =
  match Sys.getenv_opt key with
  | Some uri when uri <> "" ->
      Result.map_error (fun _ -> {status=2;code="invalid_configuration";
        message="Invalid schedule database configuration";recovery=None}) (make ~uri ())
  | _ -> fail 2 "missing_configuration" (key ^ " is required")

let execute ~json operation f =
  let result = try Eio_main.run (fun env -> f env (env :> Caqti_eio.stdenv)) with
    | Eio.Io _ | Unix.Unix_error _ | Failure _ ->
        fail 5 "operation_failed" "The local schedule operation failed" in
  emit ~json operation result

let select name checksum =
  match S.find catalog name with
  | None -> fail 2 "unknown_schedule" "The schedule is not registered"
  | Some (S.Entry declaration as entry) when checksum = S.checksum declaration -> Ok entry
  | Some _ -> fail 2 "schedule_checksum_mismatch" "The compiled schedule differs from the reviewed checksum"

let receipt installation state (value:R.receipt) = `Assoc [
  "installation",string installation;
  "state",string state;"minute",string (Int64.to_string value.minute);
  "job_id",string (Int64.to_string value.job_id)]
let state installation name = `Assoc ["installation",string installation;"state",string name]
let run_data installation = function
  | R.Disabled -> state installation "disabled"
  | R.Maintenance -> state installation "maintenance"
  | R.Not_due -> state installation "not_due"
  | R.Window_elapsed -> state installation "window_elapsed"
  | R.Dispatched value -> receipt installation "dispatched" value
  | R.Already_dispatched value -> receipt installation "already_dispatched" value
let status_data installation = function
  | R.Not_observed -> state installation "not_observed"
  | R.Evidence_expired -> state installation "evidence_expired"
  | R.Recorded value -> receipt installation "recorded" value

let runtime_result declaration installation = function
  | Ok result -> Ok result
  | Error (R.Database error) -> Error (database error)
  | Error (R.Commit_unknown minute) ->
      let recovery = match installation, minute with
        | Some installation, Some tick -> Some (`Assoc [
            "installation",string installation;
            "schedule",string (S.name declaration);"checksum",string (S.checksum declaration);
            "minute",string (Int64.to_string tick)])
        | _ -> None in
      Error {status=4;code="commit_unknown";
        message="The commit outcome is unknown. Inspect the pinned schedule before another action";recovery}

let list json = emit ~json "schedule:list" (Ok (S.discover catalog))

(* A write refuses an invalid FRAMEWORK_ENV before any other validation: the
   read-only guard accepts every valid environment and refuses only that. *)
let run name checksum force json = execute ~json "schedule:run" (fun _env stdenv ->
  let* () = guard ~writes:false ~force:false in
  let* S.Entry declaration = select name checksum in
  let* () = guard ~writes:true ~force in
  let* config = config "FRAMEWORK_SCHEDULE_DATABASE_URL" (P.Config.local_runtime ~user:"framework_schedule_runner") in
  let* result = P.with_pool ~stdenv config (fun pool ->
    let scheduler = Result.get_ok (R.bind ~pool registry declaration Work_item_repository.adapter) in
    Ok (R.run_identified scheduler ~identify:installation ~same:String.equal))
    |> Result.map_error database in
  match result with
  | Ok (identity,outcome) -> Ok (run_data identity outcome)
  | Error (R.Identified_error {identity;cause}) -> runtime_result declaration identity (Error cause)
  | Error R.Installation_changed ->
      fail 4 "schedule_installation_changed" "The schedule installation changed during the turn")

let valid_minute value =
  if String.length value = 0 || String.length value > 10 then None else
  match Int64.of_string_opt value with
  | Some minute when minute >= 0L && minute <= 4223371679L &&
      Int64.to_string minute = value -> Some minute
  | _ -> None

let status name checksum minute expected_installation json = execute ~json "schedule:status" (fun _env stdenv ->
  let* S.Entry declaration = select name checksum in
  let* minute = match valid_minute minute with Some value -> Ok value
    | None -> fail 2 "invalid_schedule_minute" "Use a canonical UTC epoch minute" in
  let* () = if valid_installation expected_installation then Ok ()
    else fail 2 "invalid_schedule_installation" "Supply the installation identifier from the recovery tuple" in
  let* () = guard ~writes:false ~force:false in
  let* config = config "FRAMEWORK_SCHEDULE_STATUS_DATABASE_URL"
      (P.Config.local_runtime ~user:"framework_schedule_observer") in
  let* result = P.with_pool ~stdenv config (fun pool ->
    Ok (R.observe_identified ~pool declaration ~minute ~admission:installation_read ~params:1L
      ~admit:(function Some identity -> String.equal identity expected_installation | None -> false)))
    |> Result.map_error database in
  let* identity,outcome = runtime_result declaration None result in
  match identity,outcome with
  | Some identity, Some outcome -> Ok (status_data identity outcome)
  | Some identity, None when valid_installation identity ->
      fail 4 "schedule_installation_changed" "The observer is connected to a different schedule installation"
  | _ -> Error (database E.Invalid_data))

let migration_fields version name checksum =
  ["version",string version;"name",string name;"checksum",string checksum]

let migrate pretend force json = execute ~json "migrate" (fun _env stdenv ->
  let* () = guard ~writes:(not pretend) ~force in
  let* config = config "FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL" P.Config.local_migration in
  let result = if pretend then Migrator.pretend ~stdenv config manifest Apply
    else Migrator.up ~stdenv config manifest in
  let describe (step:Migrator.step) = `Assoc (migration_fields step.version step.name step.checksum @
    ["sql",`List (List.map string step.sql)]) in
  Result.map (fun steps -> `List (List.map describe steps))
    (Result.map_error (fun error -> {status=4;code=Migrator.code error;message=Migrator.message error;
      recovery=None}) result))

let work force json = execute ~json "queue:work-once" (fun env stdenv ->
  let* () = guard ~writes:true ~force in
  let* config = config "FRAMEWORK_SCHEDULE_WORKER_DATABASE_URL"
      (P.Config.local_runtime ~user:"framework_schedule_worker") in
  P.with_pool ~stdenv config (fun pool ->
    let worker = Result.get_ok (Demo_work_registry.worker ~pool) in
    let limits = Result.get_ok (Queue_dispatch.limits ~slots:1 ~max_jobs:1 ~max_seconds:5 ()) in
    let result = Queue_dispatch.with_signals (fun stop ->
      Queue_dispatch.run ~clock:(Eio.Stdenv.mono_clock env) ~stop limits worker) in
    Ok (`Assoc ["selected",`Int result.selected;"succeeded",`Int result.succeeded;
      "unknown",`Int result.unknown;"errors",`Int result.errors]))
  |> Result.map_error database)

let effect_name = function
  | C.Offline_read -> "offline_read" | C.Database_read -> "database_read" | C.Database_write -> "database_write"
  | C.Workspace_write -> "workspace_write" | C.Listener -> "listener" | C.External_effect -> "external_effect"
let inspect json context =
  let name,version = C.application context in
  let describe (command:C.metadata) = `Assoc [
    "name",string command.name;"effect",string (effect_name command.effect_kind);
    "json_output",`Bool command.json_output;
    "variants",`List (match command.variant with No_variant -> []
      | Pretend_database_read -> [`Assoc ["flag",string "--pretend";"effect",string "database_read"]])] in
  let migrations = List.map (fun entry -> `Assoc (migration_fields (M.version entry) (M.name entry) (M.checksum entry)))
    (M.entries manifest) in
  emit ~json "inspect" (Ok (`Assoc ["manifest_version",`Int 2;
    "application",`Assoc ["name",string name;"version",string version];
    "commands",`List (List.map describe (C.commands context));"migrations",`List migrations;
    "schedules",S.discover catalog]))

(* capabilities --json (spec Decision 14): the production admission each
   registry constructor declared, from the compiled registry alone. *)
let capabilities json context =
  emit ~json "capabilities"
    (match C.capabilities context with
     | Error C.Invalid_command_registry -> fail 2 "invalid_command_registry" "Invalid command registry"
     | Ok rows ->
         match X.capabilities ~application:(C.application context) rows with
         | Ok data -> Ok data
         | Error () -> fail 2 "invalid_command_registry" "Invalid command registry")

(* Published contracts stay served: v1, v2 and v3 are what older binaries
   emitted. v3 added audit:upgrade and the grant_unavailable and
   grant_mismatch refusals of audit store v2; v4 serves audit-output-v4,
   whose audit:verify adds audit_grant_use_mismatch, and adds the operator
   grant refusals of the production gate. *)
let v1_contract = "schedule-operator-output-v1"
let v2_contract = "schedule-operator-output-v2"
let v3_contract = "schedule-operator-output-v3"
let audit_v2_contract = "audit-output-v2"
let audit_v3_contract = "audit-output-v3"
let capabilities_contract = "capabilities-output-v1"
let schema id json = emit ~json "schema" (match id with
  | None -> Ok (`Assoc ["contracts",`List (List.map string
      [audit_v2_contract; audit_v3_contract; audit_contract; capabilities_contract; v1_contract; v2_contract;
       v3_contract; contract])])
  | Some id ->
      match List.assoc_opt id [contract, Operator_schema.document; v3_contract, Operator_schema.v3;
                               v2_contract, Operator_schema.v2; v1_contract, Operator_schema.v1;
                               audit_contract, Operator_schema.audit; audit_v3_contract, Operator_schema.audit_v3;
                               audit_v2_contract, Operator_schema.audit_v2;
                               capabilities_contract, Operator_schema.capabilities] with
      | Some document -> Ok (`Assoc ["contract",string id;"document",Yojson.Basic.from_string document])
      | None -> fail 2 "unknown_contract" "Unknown output schema")

(* The operator audit (Framework_audit_command): every database write that
   may proceed is gated, and audit:install installs the pinned store under its
   own ledger, separate from [manifest]. *)
let audit_store = X.store (M.manifest [
    M20261207010000_create_operator_audit.migration;
    M20261207020001_provision_operator_audit.migration;
    M20261207111020_add_audit_key_pin.migration;
    M20261208120000_add_operator_grants.migration])
  ~pins:[
    "20261207010000", "658b8bd65881a2066c634c074d1e318ec9a828f905a1f66a3bff51e0314dea87";
    "20261207020001", "21dfc90463741d905b6ccc1b6974002ccdc44d585e63cfb257898cc127ed7e37";
    "20261207111020", "4a1445a1f4eafd3915463208092714556ff989e1c673848f4a6a829e3791e9de";
    "20261208120000", "f6013962627f8830093999f6ec7281aefbfdd18537444c6bc647c9b2d3c7a8a1"]
let audit_result = Result.map_error (fun ({status; code; message} : X.failure) ->
  {status; code; message; recovery=None})
let audit_failure ({status; code; message; recovery=_} : issue) : X.failure = {status; code; message}
let audit_store_command name run force grant json application = emit ~json name (audit_result (run audit_store
  ~guard:(fun () -> Result.map_error audit_failure (guard ~writes:true ~force))
  ~migration:(fun () -> Result.map_error audit_failure
    (config "FRAMEWORK_SCHEDULE_MIGRATION_DATABASE_URL" P.Config.local_migration))
  ~application ~grant))
let audit_key_init json = emit ~json "audit:key-init" (audit_result (X.key_init ()))
let audit_verify expect_head grant json application =
  emit ~json "audit:verify" (audit_result (X.verify_granted ~application ~grant ~expect_head ()))

(* The scheduler registers no local-only command; a refused one would render
   production_guard or invalid_environment before the body, unaudited, as in
   the demo. Reads and --pretend previews pass the shared read gate. *)
let refuse ~json name (refusal : X.refusal) = emit ~json name (match refusal with
  | Audit_unavailable -> fail 4 "audit_unavailable" "Operator audit unavailable; the command was not run"
  | Grant_unavailable -> fail 4 "grant_unavailable" "Operator grants unavailable; the command was not run"
  | Grant_mismatch -> fail 3 "grant_mismatch" "The audit installation does not admit this invocation")

let gate : C.gate = fun context ~name ~json admission run ->
  match admission with
  | C.Refuse_production refusal -> emit ~json name (fail 3 "production_guard" refusal)
  | Invalid_environment -> emit ~json name (fail 2 "invalid_environment" "Invalid FRAMEWORK_ENV")
  | Read -> X.gate_read ~operation:name ~refuse:(refuse ~json name) run
  | Run environment ->
      X.gate ~application:(C.application context) ~operation:name ~last_failure ~refuse:(refuse ~json name)
        environment run

(* The scheduler has no reviewed external effect (outbound-01, U5): it links
   no outbound scope constructor and its gate refuses the class. *)
let grant_class : C.grant_class -> Framework_grant.grant_class option = function
  | Read_grant -> Some Read
  | Write_grant -> Some Write
  | Migration_grant -> Some Migration
  | External_grant -> None

(* The production gate (spec Decision 10): every production database
   invocation runs only with a verified operator grant for this exact
   invocation, consumed with its audit intent. Development and test keep the
   audit rules of [gate], and a grant there is refused before any effect.
   [schedule:run] and [queue:work-once] are registered unattended. *)
let granted : C.granted_gate = fun context ~name ~json request run ->
  match request with
  | C.Admit admission -> gate context ~name ~json admission (fun () -> run None)
  | Grant_outside_production -> emit ~json name (fail 3 "grant_invalid" "Grants apply only in production")
  | Granted {grant_class = cls; unattended; grant; arguments} ->
      match grant_class cls with
      | None -> emit ~json name (fail 3 "production_guard" "Production use is not declared for this command")
      | Some grant_class ->
          X.granted ~unattended ~application:(C.application context) ~operation:name ~grant_class ~grant ~arguments
            ~last_failure
            ~fail:(fun ({status; code; message} : X.failure) -> emit ~json name (fail status code message))
            (fun () -> run None)

let json = Arg.(value & flag & info ["json"] ~doc:"Emit one versioned JSON envelope.")
let force_doc = "Permit a separately authorized production write. This flag grants no operator authority."
let force = Arg.(value & flag & info ["force"] ~doc:force_doc)
let grant = Arg.(value & opt (some string) None & info ["grant"] ~docv:"FILE"
  ~doc:"Operator grant file for this exact production invocation (framework.grant.v1). Refused in development and test.")
(* The write registry's own --force and --pretend: a write's body receives
   the values its audit scope was decided from. *)
let flags = C.flags ~force:force_doc ~pretend:"Preview pending migrations without applying them."
let name = Arg.(required & pos 0 (some string) None & info [] ~docv:"SCHEDULE")
let pin = Arg.(required & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256")
let minute = Arg.(required & opt (some string) None & info ["minute"] ~docv:"UTC-EPOCH-MINUTE")
let expected_installation =
  Arg.(required & opt (some string) None & info ["expect-installation"] ~docv:"UUID"
       ~doc:"Pin the primary installation identified in an uncertain commit receipt.")
let contract_arg = Arg.(value & pos 0 (some string) None & info [] ~docv:"CONTRACT")
let command name doc effect_kind variant term =
  Result.get_ok (C.make ~name ~doc ~effect_kind ~json_output:true ~variant term)
let simple name doc effect_kind term = command name doc effect_kind C.No_variant (C.lift term)
let write ?unattended name doc ~scope term =
  Result.get_ok (C.make_write ?unattended ~name ~doc ~flags ~json ~scope term)
(* Database reads are thunks behind the gate: nothing runs while Cmdliner
   parses them. *)
let read name doc term = Result.get_ok (C.make_read ~name ~doc ~json ~scope:C.Plain_read term)
let expect_head = Arg.(value & opt (some string) None & info ["expect-head"] ~docv:"POSITION"
  ~doc:"Require at least this operator-retained head position; a lower head is reported as truncated.")

let () =
  let commands = [
    command "inspect" "Read compiled schedules, migrations and command effects offline."
      C.Offline_read C.No_variant Term.(const inspect $ json);
    command "capabilities" "List each command's production admission and grant class offline."
      C.Offline_read C.No_variant Term.(const capabilities $ json);
    simple "schema" "Read an embedded output contract offline." C.Offline_read
      Term.(const schema $ contract_arg $ json);
    simple "schedule:list" "List reviewed UTC schedules offline." C.Offline_read Term.(const list $ json);
    write ~unattended:true "schedule:run" "Dispatch at most one due tick for a pinned schedule on the primary."
      ~scope:C.Forced
      Term.(const (fun name pin json ~force ~pretend:_ -> run name pin force json) $ name $ pin $ json);
    read "schedule:status" "Read one pinned schedule minute from the primary observer binding."
      Term.(const (fun name pin minute installation json () -> status name pin minute installation json)
            $ name $ pin $ minute $ expected_installation $ json);
    write "migrate" "Apply or preview the isolated example migrations." ~scope:C.Migration_previewed
      Term.(const (fun json ~force ~pretend -> migrate pretend force json) $ json);
    write ~unattended:true "queue:work-once" "Run one bounded worker turn for the example queue." ~scope:C.Forced
      Term.(const (fun json ~force ~pretend:_ -> work force json) $ json);
    Result.get_ok (C.make_audit_install
      ~doc:"Install the pinned operator audit store; requires --force and a bootstrap grant in production."
      ~json Term.(const (audit_store_command "audit:install" X.install) $ force $ grant $ json));
    Result.get_ok (C.make_audit_upgrade
      ~doc:"Upgrade an audit store installed before operator grants; requires --force and a migration grant in production."
      ~json Term.(const (audit_store_command "audit:upgrade" X.upgrade) $ force $ grant $ json));
    simple "audit:key-init" "Exclusively create the private operator audit signing seed." C.Workspace_write
      Term.(const audit_key_init $ json);
    Result.get_ok (C.make_audit_verify
      ~doc:"Verify the signed operator audit chain with the reader login. In production a store with an installation needs a read grant bound to it, which is neither consumed nor recorded."
      ~json Term.(const audit_verify $ expect_head $ grant $ json));
  ] in
  let cli = Result.get_ok (C.group ~granted ~name:"framework-scheduler" ~version:"0.1.0" commands) in
  (* The fatal boundary: the fixed internal_error line carries the invocation
     reference, the trace of this invocation's audit entries. Option and
     command names match only in full, whatever CMDLINER_LEGACY_PREFIXES
     says. *)
  exit (X.eval (fun () -> Cmd.eval' ~catch:false ~env:X.command_environment cli))
