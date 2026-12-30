module Http = Framework_http.Http
module Migration = Framework_migrate.Migration

let migration_entry entry : Yojson.Basic.t =
  `Assoc ["version", `String (Migration.version entry);
          "name", `String (Migration.name entry);
          "checksum", `String (Migration.checksum entry);
          "reversible", `Bool (Option.is_some (Migration.down entry))]

let effect_name : Cli_command.effect_kind -> string = function
  | Offline_read -> "offline_read"
  | Database_read -> "database_read"
  | Database_write -> "database_write"
  | Workspace_write -> "workspace_write"
  | Listener -> "listener"
  | External_effect -> "external_effect"

let command_entry (metadata : Cli_command.metadata) : Yojson.Basic.t =
  let variants = match metadata.variant with
    | No_variant -> []
    | Pretend_database_read ->
        [`Assoc ["flag", `String "--pretend"; "effect", `String (effect_name Database_read)]] in
  let locks = match metadata.locking with
    | Unspecified -> []
    | Event_observation -> ["row_locks", `List [`String "submission_gate"; `String "occurrence_gate"; `String "present_delivery_jobs"]]
    | Submission_observation -> ["row_locks", `List [`String "submission_gate"; `String "present_job"]] in
  `Assoc (["name", `String metadata.name;
          "json_output", `Bool metadata.json_output;
          "effect", `String (effect_name metadata.effect_kind);
          "variants", `List variants] @ locks)

type package_inventory = Default_stack
type linkage = Application | Runtime | Build_tool

let packages Default_stack =
  let entry name linkage capabilities =
    let role = match linkage with
      | Application -> "application"
      | Runtime -> "runtime"
      | Build_tool -> "build_tool" in
    `Assoc ["name",`String name;"linkage",`String role;
            "capabilities",`List (List.map (fun feature -> `String feature) capabilities)] in
  [
    entry "framework-audit" Runtime ["operator_audit";"signed_audit_chain"];
    entry "framework-auth" Runtime ["account_sessions";"shared_tenant_authorization"];
    entry "framework-console-eio" Runtime ["cooperative_shutdown"];
    entry "framework-core" Runtime ["bounded_validation";"typed_urls"];
    entry "framework-crypto" Runtime ["crypto_runtime";"password_verification"];
    entry "framework-db" Runtime ["postgresql_private_socket";"typed_queries"];
    entry "framework-events" Runtime ["after_commit_events";"typed_event_registry"];
    entry "framework-http" Runtime ["explicit_route_policies";"loopback_http"];
    entry "framework-kit" Application ["demo_cli";"offline_discovery"];
    entry "framework-migrate" Runtime ["compiled_migrations";"migration_snapshots"];
    entry "framework-notifications" Runtime ["durable_inbox";"typed_notifications"];
    entry "framework-outbound" Runtime ["endpoint_scoped_https";"pq_tls_helper"];
    entry "framework-policy" Build_tool ["compiled_policy_checks"];
    entry "framework-process" Runtime ["declared_programs";"process_guard"];
    entry "framework-queue" Runtime ["postgresql_queue";"typed_job_registry"];
    entry "framework-view" Runtime ["safe_html";"static_asset_declarations"];
  ]

type inspect_error = Invalid_routes | Invalid_chains

(* What an application registers selects the least inspect version: endpoints
   v29, programs v30. That version also selects the vocabulary of the jobs, so
   it is part of their baseline and not raised afterwards. *)
let least_version ~outbound ~process version =
  if Option.is_some process then max 30 version else if Option.is_some outbound then max 29 version else version

(* The compiled endpoint declarations (outbound-01). No trust state, setting or
   file is read here; [outbound:status] reports those. *)
let outbound_field = function
  | None -> []
  | Some registry -> ["outbound", Framework_outbound.Registry.manifest registry]

(* The compiled program declarations (outbound-02). [process:status] reports
   what can run. *)
let programs_field = function
  | None -> []
  | Some registry ->
      ["programs", `List (List.map snd (Framework_process.Registry.manifest registry))]

let inspection ?package_inventory ?chains ?outbound ?process ~catalog routes =
  match routes with
  | Error () -> Error Invalid_routes
  | Ok registry ->
      let entries = Http.routes registry in
      let route_version = (Cli_output.manifest_versions entries).inspect in
      let baseline,package_field = match package_inventory with
        | None -> route_version,[]
        | Some inventory -> max 9 route_version,["packages",`List (packages inventory)] in
      match Queue_discovery.inspect_contract ~baseline:(least_version ~outbound ~process baseline) ?chains (Event_plan.jobs catalog) with
      | Error () -> Error Invalid_chains
      | Ok (version,jobs,chain_fields) ->
          Ok (version,entries,jobs,package_field @ chain_fields @ outbound_field outbound @ programs_field process)

(* capabilities --json (spec Decision 14): the production admission each
   registry constructor declared, from the compiled registry alone. *)
let capabilities ~json context =
  let result = match Cli_command.capabilities context with
    | Error Cli_command.Invalid_command_registry -> Error ()
    | Ok rows -> Framework_audit_command.capabilities ~application:(Cli_command.application context) rows in
  Cli_output.emit ~json "capabilities"
    (match result with
     | Ok data -> Ok data
     | Error () -> Cli_output.fail 2 "invalid_command_registry" "Invalid command registry")

let inspect_version ?package_inventory ?chains ?outbound ?process ~catalog routes =
  match inspection ?package_inventory ?chains ?outbound ?process ~catalog routes with
  | Ok (version,_,_,_) -> Some version
  | Error _ -> None

let inspect ?package_inventory ?chains ?outbound ?process ~json context ~routes ~catalog ~migrations =
  let result =
    match inspection ?package_inventory ?chains ?outbound ?process ~catalog routes with
    | Error Invalid_routes -> Cli_output.fail 2 "invalid_route_registry" "Invalid route registry"
    | Error Invalid_chains -> Cli_output.fail 2 "invalid_chain_catalog" "Invalid chain catalog"
    | Ok (version,entries,jobs,fields) ->
        let name, app_version = Cli_command.application context in
        Ok (`Assoc (["manifest_version", `Int version;
                    "application", `Assoc ["name", `String name; "version", `String app_version];
                    "routes", `List (List.map Cli_output.route_entry entries);
                    "migrations", `List (List.map migration_entry (Migration.entries migrations));
                    "commands", `List (List.map command_entry (Cli_command.commands context));
                    "jobs", `List jobs;
                    "events", `List (Event_discovery.entries catalog)] @ fields))
  in
  Cli_output.emit ~json "inspect" result
