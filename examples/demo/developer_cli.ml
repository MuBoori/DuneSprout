open Cmdliner
module Command = Cli_command
module Migration = Framework_migrate.Migration
let ( let* ) = Result.bind

type topic = Conventions | Workflow | Examples
type example = {id:string;source:string;check:unit -> (unit,unit) result}

let examples = [
  {id="public_route";source=Developer_examples.Source.public_route;check=Developer_examples.Public_route.check};
  {id="typed_migration";source=Developer_examples.Source.typed_migration;check=Developer_examples.Typed_migration.check};
]

let section id title text : Yojson.Basic.t =
  `Assoc ["id",`String id;"title",`String title;"text",`String text]

let convention = section "conventions" "Project conventions"
  "Start with the compiled inspect command. Declare typed queries, repositories, routes and migrations explicitly. Follow AGENTS.md and the trusted module inventory. Use separate runtime and migration credentials and an owned disposable database for verification."

let workflow = section "workflow" "Inspect, generate, build and verify"
  "Run inspect --json to read the linked application version and registered commands. Review make:migration:preview before running the workspace-writing make:migration command. Register the reviewed source in Dune and the compiled migration manifest. Build using the pinned switch. Rerun inspect --json and verify the selected migration with verify --expect-migration-version VERSION --expect-checksum CHECKSUM --json. Obtain separate authorization for live database operations. Preview the single migration with migrate --expect-version VERSION --expect-checksum CHECKSUM --pretend --json. Preserve that pin for execution. For a typed job, review make:job:preview before make:job, bind its handler in the application registry and inspect the rebuilt declaration."

let application context =
  let name,version = Command.application context in
  `Assoc ["name",`String name;"version",`String version]

let docs version topic json context =
  let _,linked_version = Command.application context in
  let result =
    if Option.fold ~none:false ~some:(fun selected -> selected <> linked_version) version then
      Cli_output.fail 2 "docs_version_unavailable" "Documentation is available for the linked application version"
    else
      let sections = match topic with
        | None -> [convention;workflow]
        | Some Conventions -> [convention]
        | Some Workflow -> [workflow]
        | Some Examples -> [] in
      let example entry =
        `Assoc ["id",`String entry.id;"language",`String "ocaml";"source",`String entry.source] in
      let examples = match topic with None | Some Examples -> List.map example examples | _ -> [] in
      Ok (`Assoc ["application",application context;"sections",`List sections;"examples",`List examples]) in
  Cli_output.emit ~json "docs" result

let schema manifest_version selected recent json context =
  let registered operation = List.exists (fun (entry : Command.metadata) ->
    entry.name = operation && entry.json_output) (Command.commands context) in
  let version kind = manifest_version ~recent kind in
  let result = match Schema_selection.lookup ~documents:Developer_examples.Schemas.documents ~registered ~version selected with
    | Some data -> Ok data
    | None -> Cli_output.fail 2 "unknown_contract" "Unknown output schema" in
  Cli_output.emit ~json "schema" result

let schema_term ~manifest_version recent_password =
  let resolve contract operation recent json =
    match Schema_selection.select ~contract ~operation with
    | Error reason -> `Error (true, reason)
    | Ok selection ->
        if recent && Option.bind operation Schema_selection.manifest = None then
          `Error (true, "--recent-password requires --operation inspect or routes")
        else `Ok (schema manifest_version selection recent json) in
  Term.(ret (const resolve $ Arg.(value & pos 0 (some string) None & info [] ~docv:"CONTRACT")
    $ Schema_selection.operation $ recent_password
    $ Arg.(value & flag & info ["json"] ~doc:"Emit the version 1 JSON envelope.")))

let migration_target migrations selected expected =
  match Migration.verify migrations ~version:selected ~checksum:expected with
  | Error reason -> let code,message = Migration.verification_diagnostic reason in Cli_output.fail 2 code message
  | Ok None -> Ok `Null
  | Ok (Some entry) ->
      Ok (`Assoc ["version",`String (Migration.version entry);"name",`String (Migration.name entry);
                  "checksum",`String (Migration.checksum entry);"reversible",`Bool (Option.is_some (Migration.down entry))])

let verify migrations selected checksum json context =
  let result =
    let* migration = migration_target migrations selected checksum in
    let rec run completed = function
      | [] -> Ok (List.rev completed)
      | example :: tail ->
          let result = try example.check () with Invalid_argument _ | Failure _ -> Error () in
          (match result with
           | Ok () -> run (`String example.id :: completed) tail
           | Error () -> Cli_output.fail 2 "example_verification_failed" "A compiled documentation example failed") in
    let* observed = run [] examples in
    Ok (`Assoc ["application",application context;"examples",`List observed;"migration",migration]) in
  Cli_output.emit ~json "verify" result

let job_scaffold preview name version chain_step batch_job routed_chain_step routed_batch_job queue allow_queues json _context =
  let operation = if preview then "make:job:preview" else "make:job" in
  let result =
    match Queue_scaffold.plan_with_routed_modes ~chain_step ~batch_job ~routed_chain_step ~routed_batch_job ~queue ~allow_queues ~name ~version with
    | Error message -> Cli_output.fail 2 "invalid_job_declaration" message
    | Ok plan ->
        let fields = Queue_scaffold.fields plan in
        if preview then Ok (`Assoc (fields @ ["source", `String (Queue_scaffold.source plan)]))
        else
          match Eio_main.run (fun env -> Queue_scaffold.write ~cwd:(Eio.Stdenv.cwd env) plan) with
          | Ok () -> Ok (`Assoc fields)
          | Error () -> Cli_output.fail 5 "operation_failed" "Could not create the job declaration source" in
  Cli_output.emit ~json operation result

let package_scaffold preview name json _context =
  let operation = if preview then "make:package:preview" else "make:package" in
  let result =
    match Package_scaffold.plan ~name with
    | Error () -> Cli_output.fail 2 "invalid_package_name" "Use 1–40 lowercase ASCII letters, digits and single hyphens, starting with a letter."
    | Ok reviewed ->
        let open Package_scaffold in
        let data = ["name", `String (Package_scaffold.name reviewed); "package", `String (package reviewed);
          "module", `String (module_name reviewed); "version", `String (version reviewed);
          "destination", `String (package reviewed)] in
        if preview then
          let files = List.map (fun (path,content) -> `Assoc ["path", `String path; "content", `String content])
            (files reviewed) in
          Ok (`Assoc (data @ ["files", `List files]))
        else match publish reviewed with
          | Ok () -> Ok (`Assoc (data @ ["complete", `Bool true]))
          | Error Unsafe_parent -> Cli_output.fail 2 "unsafe_parent" "Run inside a directory you own that other users cannot write."
          | Error Exists -> Cli_output.fail 3 "destination_exists" "Destination exists. Inspect it or choose a fresh name."
          | Error Unavailable -> Cli_output.fail 5 "workspace_unavailable" "The destination could not be reserved."
          | Error Interrupted ->
              Cli_output.fail 5 "publication_interrupted" "Publication could not be confirmed. Inspect the retained package and completion marker before choosing a fresh name." in
  Cli_output.emit ~json operation result

let policy_scaffold preview name json _context =
  let operation = if preview then "make:policy:preview" else "make:policy" in
  let result =
    match Policy_scaffold.plan ~name with
    | Error () -> Cli_output.fail 2 "invalid_policy_declaration" "Use a lowercase policy identifier"
    | Ok plan ->
        let fields = ["name",`String (Policy_scaffold.name plan); "path",`String (Policy_scaffold.path plan);
          "next_actions",`List (List.map (fun text -> `String text) Policy_scaffold.next_actions)] in
        if preview then Ok (`Assoc (fields @ ["source",`String (Policy_scaffold.source plan)]))
        else match Eio_main.run (fun env -> Policy_scaffold.write ~cwd:(Eio.Stdenv.cwd env) plan) with
          | Ok () -> Ok (`Assoc fields)
          | Error () -> Cli_output.fail 5 "operation_failed" "Could not create the policy source" in
  Cli_output.emit ~json operation result

let resource_scaffold preview name resource_type fields json _context =
  let operation = if preview then "make:resource:preview" else "make:resource" in
  let result =
    match Resource_scaffold.plan ~name ~resource_type ~fields with
    | Error () -> Cli_output.fail 2 "invalid_resource_declaration" "Use a valid resource name, type and distinct field names"
    | Ok reviewed ->
        let open Resource_scaffold in
        let data = ["name", `String (Resource_scaffold.name reviewed); "type", `String (type_name reviewed);
          "path", `String (path reviewed); "fields", `List (List.map (fun field -> `String field) (field_names reviewed));
          "next_actions", `List (List.map (fun text -> `String text) next_actions)] in
        if preview then Ok (`Assoc (data @ ["source", `String (source reviewed)]))
        else match Eio_main.run (fun env -> write ~cwd:(Eio.Stdenv.cwd env) reviewed) with
          | Ok () -> Ok (`Assoc data)
          | Error () -> Cli_output.fail 5 "operation_failed" "Could not create the resource source" in
  Cli_output.emit ~json operation result

let repository_scaffold preview name table text_column json _context =
  let operation = if preview then "make:repository:preview" else "make:repository" in
  let result =
    match Repository_scaffold.plan ~name ~table ~text_column with
    | Error () -> Cli_output.fail 2 "invalid_repository_declaration"
        "Use a lowercase repository name, a table identifier and a text column other than id"
    | Ok reviewed ->
        let open Repository_scaffold in
        let fields = ["name",`String (Repository_scaffold.name reviewed); "table",`String (Repository_scaffold.table reviewed);
          "text_column",`String (Repository_scaffold.text_column reviewed); "path",`String (path reviewed);
          "next_actions",`List (List.map (fun text -> `String text) next_actions)] in
        if preview then Ok (`Assoc (fields @ ["source",`String (source reviewed)]))
        else match Eio_main.run (fun env -> write ~cwd:(Eio.Stdenv.cwd env) reviewed) with
          | Ok () -> Ok (`Assoc fields)
          | Error () -> Cli_output.fail 5 "operation_failed" "Could not create the repository source" in
  Cli_output.emit ~json operation result

let json = Arg.(value & flag & info ["json"] ~doc:"Emit the version 1 JSON envelope.")
let commands ~migrations ~manifest_version ~recent_password =
  let application = Arg.(value & opt (some string) None & info ["app-version"] ~docv:"VERSION"
    ~doc:"Select the exact linked application version. Defaults to the linked version.") in
  let topic = Arg.(value & opt (some (enum ["conventions",Conventions;"workflow",Workflow;"examples",Examples])) None &
    info ["topic"] ~docv:"TOPIC" ~doc:"Select conventions, workflow or examples.") in
  let selected = Arg.(value & opt (some string) None & info ["expect-migration-version"] ~docv:"VERSION"
    ~doc:"Check a migration in the compiled manifest.") in
  let checksum = Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256"
    ~doc:"Check the selected compiled migration checksum.") in
  let source_name = Arg.(required & pos 0 (some string) None & info [] ~docv:"NAME") in
  let chain_step = Arg.(value & flag & info ["chain-step"] ~doc:"Generate a member or callback job for ordered chains.") in
  let batch_job = Arg.(value & flag & info ["batch-job"] ~doc:"Generate a job for batch members or callbacks.") in
  let routed_chain_step = Arg.(value & flag & info ["routed-chain-step"]
    ~doc:"Generate a routed member or callback for an ordered chain. Requires --queue.") in
  let routed_batch_job = Arg.(value & flag & info ["routed-batch-job"]
    ~doc:"Generate a routed member or callback for an independent batch. Requires --queue.") in
  let queue = Arg.(value & opt (some string) None & info ["queue"] ~docv:"NAME"
    ~doc:"Default queue for a routed standalone job, chain member or batch member.") in
  let allow_queues = Arg.(value & opt_all string [] & info ["allow-queue"] ~docv:"NAME"
    ~doc:"Allow an additional destination for a routed job. Repeat for each destination.") in
  let job_version = Arg.(required & opt (some string) None & info ["job-version"] ~docv:"VERSION") in
  let resource_type = Arg.(required & opt (some string) None & info ["type"] ~docv:"TYPE") in
  let resource_fields = Arg.(value & opt_all string [] & info ["field"] ~docv:"FIELD") in
  let target_table = Arg.(required & opt (some string) None & info ["table"] ~docv:"TABLE") in
  let text_column = Arg.(value & opt string "body" & info ["text-column"] ~docv:"COLUMN") in
  [
    Command.make ~name:"make:package:preview" ~doc:"Render a pure extension package source tree offline."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (package_scaffold true) $ source_name $ json);
    Command.make ~name:"make:package" ~doc:"Exclusively create a pure extension package source tree."
      ~effect_kind:Workspace_write ~json_output:true ~variant:No_variant
      Term.(const (package_scaffold false) $ source_name $ json);
    Command.make ~name:"make:policy:preview" ~doc:"Render a typed owner policy offline."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (policy_scaffold true) $ source_name $ json);
    Command.make ~name:"make:policy" ~doc:"Exclusively create a typed owner policy source file."
      ~effect_kind:Workspace_write ~json_output:true ~variant:No_variant
      Term.(const (policy_scaffold false) $ source_name $ json);
    Command.make ~name:"make:resource:preview" ~doc:"Render typed JSON:API projection source offline."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (resource_scaffold true) $ source_name $ resource_type $ resource_fields $ json);
    Command.make ~name:"make:resource" ~doc:"Exclusively create typed JSON:API projection source."
      ~effect_kind:Workspace_write ~json_output:true ~variant:No_variant
      Term.(const (resource_scaffold false) $ source_name $ resource_type $ resource_fields $ json);
    Command.make ~name:"make:repository:preview" ~doc:"Render editable typed repository source offline."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (repository_scaffold true) $ source_name $ target_table $ text_column $ json);
    Command.make ~name:"make:repository" ~doc:"Exclusively create a reviewed repository source file."
      ~effect_kind:Workspace_write ~json_output:true ~variant:No_variant
      Term.(const (repository_scaffold false) $ source_name $ target_table $ text_column $ json);
    Command.make ~name:"make:job:preview" ~doc:"Render editable typed job source offline."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (job_scaffold true) $ source_name $ job_version
        $ chain_step $ batch_job $ routed_chain_step $ routed_batch_job $ queue $ allow_queues $ json);
    Command.make ~name:"make:job" ~doc:"Exclusively create editable typed job source under app/jobs."
      ~effect_kind:Workspace_write ~json_output:true ~variant:No_variant
      Term.(const (job_scaffold false) $ source_name $ job_version
        $ chain_step $ batch_job $ routed_chain_step $ routed_batch_job $ queue $ allow_queues $ json);
    Command.make ~name:"schema" ~doc:"List or read versioned output schemas compiled into this executable."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      (schema_term ~manifest_version recent_password);
    Command.make ~name:"docs" ~doc:"Read local developer documentation for the linked application."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant Term.(const docs $ application $ topic $ json);
    Command.make ~name:"verify" ~doc:"Run typed documentation examples and check compiled metadata offline."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant Term.(const (verify migrations) $ selected $ checksum $ json);
  ]
