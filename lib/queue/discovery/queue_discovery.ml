type chain_catalog = Queue_producer.Chain.Catalog.t

let fields (Queue_bootstrap.Declare job) : (string * Yojson.Basic.t) list =
  let module D = Queue_declaration in
  let module L = Queue_lifecycle in
  let ms value = `Int (Int64.to_int value) in
  let first, second = L.backoff_ms in
  let route = match D.routing job with
    | None -> ["driver", `String "postgresql"; "queue", `String "default"]
    | Some routing ->
        ["driver", `String "postgresql"; "queue", `String (D.Queue.to_string routing.default);
         "destinations", `List (List.map (fun queue -> `String (D.Queue.to_string queue)) routing.allowed)] in
  ["name", `String (D.name job); "version", `Int (D.version job);
          "payload", `Assoc ["kind", `String "enum";
                             "codes", `List (List.map (fun code -> `String code) (D.Codec.codes (D.codec job)));
                             "max_bytes", `Int D.Codec.max_bytes];
          "route", `Assoc route;
          "effect", `String "local_database"; "max_attempts", `Int 3;
          "backoff_ms", `List [ms first; ms second]; "deadline_ms", ms L.handler_deadline_ms;
          "lease_ms", ms L.lease_ms]

let entry declaration : Yojson.Basic.t = `Assoc (fields declaration)

let has_unique_job = List.exists (fun (Queue_bootstrap.Declare job) ->
  Queue_declaration.unique job)

let has_chain_step = List.exists (fun (Queue_bootstrap.Declare job) ->
  Queue_declaration.chain_job job)

let has_batch_job = List.exists (fun (Queue_bootstrap.Declare job) ->
  Queue_declaration.batch_job job)

let batch_policy job : Yojson.Basic.t =
  let module D = Queue_declaration in
  if not (D.batch_job job) then `Assoc ["kind", `String "none"] else
  `Assoc [
    "kind", `String "independent";
    "roles", `List [`String "member"; `String "success_callback"; `String "failure_callback"];
    "members", `Assoc ["minimum", `Int 2; "maximum", `Int D.Batch_key.max_members];
    "callbacks", `Assoc [
      "success", `Assoc ["maximum", `Int 1; "when", `String "all_members_succeeded"];
      "failure", `Assoc ["maximum", `Int 1; "when", `String "all_members_terminal_with_failure"];
      "cancellation", `String "suppress";
      "unconfigured", `String "no_job_reserved"
    ]
  ]

let inspect_version ~baseline declarations =
  let routed job = Option.is_some (Queue_declaration.routing job) in
  if List.exists (fun (Queue_bootstrap.Declare job) -> routed job && Queue_declaration.batch_job job) declarations
  then max 25 baseline
  else if List.exists (fun (Queue_bootstrap.Declare job) -> routed job && Queue_declaration.chain_job job) declarations
  then max 24 baseline
  else if List.exists (fun (Queue_bootstrap.Declare job) -> routed job) declarations
  then max 23 baseline
  else if has_batch_job declarations then max 18 baseline
  else if has_chain_step declarations then max 17 baseline
  else if has_unique_job declarations then max 16 baseline else baseline

let entries_for version declarations =
  if version < 16 then List.map entry declarations
  else
    List.map (fun (Queue_bootstrap.Declare job as declaration) ->
      let uniqueness = if Queue_declaration.unique job then
          ["kind", `String "active_scope";
           "partition", `List [`String "job_name"; `String "version"; `String "scope"];
           "release", `String "terminal_settlement"]
        else ["kind", `String "none"] in
      let chain = if version >= 17 then ["chain_step", `Bool (Queue_declaration.chain_job job)] else [] in
      let batch = if version >= 18 then ["batch", batch_policy job] else [] in
      `Assoc (fields declaration @ ["uniqueness", `Assoc uniqueness] @ chain @ batch)) declarations

let entries declarations = entries_for (inspect_version ~baseline:1 declarations) declarations

let identity (name,version) : Yojson.Basic.t = `Assoc ["name", `String name;"version", `Int version]

let chain_entry (plan : Queue_producer.Chain.Catalog.description) : Yojson.Basic.t =
  let callback key = function None -> [] | Some job -> [key,identity job] in
  `Assoc (["name", `String plan.name; "version", `Int plan.version;
           "steps", `List (List.map identity plan.steps)] @
          callback "on_success" plan.on_success @ callback "on_failure" plan.on_failure)

let routed_chain_entry (plan : Queue_producer.Chain.Catalog.routed_description) : Yojson.Basic.t =
  let queue value = `String (Queue_declaration.Queue.to_string value) in
  let job (name, version, destination) =
    `Assoc ["name", `String name; "version", `Int version; "queue", queue destination] in
  let optional key encode = function None -> [] | Some value -> [key, encode value] in
  `Assoc (["name", `String plan.routed_name; "version", `Int plan.routed_version;
           "steps", `List (List.map job plan.routed_steps)] @
          optional "default_queue" queue plan.default @
          optional "on_success" job plan.success @ optional "on_failure" job plan.failure)

let inspect_contract ~baseline ?chains registry =
  let module Catalog = Queue_producer.Chain.Catalog in
  if Option.fold ~none:false ~some:(fun plans -> not (Catalog.belongs_to registry plans)) chains then Error ()
  else
    let declarations = Queue_bootstrap.declarations registry in
    let plans = Option.fold ~none:[] ~some:(fun catalog ->
      let ordinary = List.map (fun (plan : Catalog.description) ->
        ((plan.name,plan.version),chain_entry plan)) (Catalog.descriptions catalog) in
      let routed = List.map (fun (plan : Catalog.routed_description) ->
        ((plan.routed_name,plan.routed_version),routed_chain_entry plan)) (Catalog.routed_descriptions catalog) in
      List.merge (fun (a,_) (b,_) -> compare a b) ordinary routed |> List.map snd) chains in
    let version = inspect_version ~baseline declarations in
    match plans with
    | [] ->
        (* Inspect v20 uses the latest job vocabulary even when a language
           route, rather than a job feature, selects the version. *)
        let jobs = if version >= 20 then entries_for version declarations else entries declarations in
        Ok (version,jobs,[])
    | _ ->
        let version = max 19 version in
        Ok (version,entries_for version declarations,["chains",`List plans])
