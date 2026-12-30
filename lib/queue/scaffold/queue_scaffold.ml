type t = {name:string; version:int; filename:string; source:string}

let letter = function 'a'..'z' -> true | _ -> false
let name_char c = letter c || match c with '0'..'9' | '_' -> true | _ -> false
let digit = function '0'..'9' -> true | _ -> false

type kind = Standalone | Chain_step | Batch_job
type error = Conflicting_modes | Invalid_declaration
type options_error =
  | Legacy_error of error
  | Missing_default_queue
  | Conflicting_queue_mode
  | Invalid_routing

let parse_identity ~name ~version =
  if String.length name < 1 || String.length name > 48 ||
     not (letter name.[0] && String.for_all name_char name) ||
     String.length version < 1 || String.length version > 5 ||
     version.[0] = '0' || not (String.for_all digit version)
  then None
  else
    let version = int_of_string version in
    if version > 65535 then None else Some version

let render ?(setup="") declaration =
  Printf.sprintf {|(* Review the payload and bind a reviewed handler before registration. *)
module D = Queue_declaration
%s
type payload = Run

let job =
  let declaration =
    Result.bind (D.Codec.enum [Run, "run"] ~equal:( = )) (fun codec ->
      %s) in
  match declaration with
  | Ok job -> job
  | Error D.Invalid_declaration -> invalid_arg "invalid job declaration"
|} setup declaration

let planned ~name ~version source =
  let filename = Printf.sprintf "job_%s_v%d.ml" name version in
  {name; version; filename; source}

let make kind ~name ~version =
  match parse_identity ~name ~version with
  | None -> Error ()
  | Some version ->
      let constructor = match kind with
        | Standalone -> "declare"
        | Chain_step -> "declare_chain_job"
        | Batch_job -> "declare_batch_job" in
      let declaration = Printf.sprintf "D.%s ~name:%S ~version:%d ~codec" constructor name version in
      Ok (planned ~name ~version (render declaration))

let plan = make Standalone
let chain_step = make Chain_step

let plan_with_mode ~chain_step ~batch_job ~name ~version =
  if chain_step && batch_job then Error Conflicting_modes else
  let kind = if chain_step then Chain_step else if batch_job then Batch_job else Standalone in
  Result.map_error (fun () -> Invalid_declaration) (make kind ~name ~version)

type routed_kind = Named_job | Named_chain_step | Named_batch_job

let routed_source kind ~name ~version ~default ~allow =
  let module D = Queue_declaration in
  let ( let* ) = Result.bind in
  let rec read_queues = function
    | [] -> Ok []
    | text :: rest ->
        let* queue = D.Queue.make text in
        let* tail = read_queues rest in
        Ok (queue :: tail) in
  if List.compare_length_with allow 7 > 0 then Error D.Invalid_declaration else
  let* default = D.Queue.make default in
  let* allow = read_queues allow in
  let* codec = D.Codec.enum [(), "run"] ~equal:( = ) in
  let constructor, ending, declaration = match kind with
    | Named_job ->
        "declare_routed_job", " ()", D.declare_routed_job ~default ~allow ~name ~version ~codec ()
    | Named_chain_step ->
        "declare_routed_chain_job", "", D.declare_routed_chain_job ~default ~allow ~name ~version ~codec
    | Named_batch_job ->
        "declare_routed_batch_job", "", D.declare_routed_batch_job ~default ~allow ~name ~version ~codec in
  let* job = declaration in
  let* route = Option.to_result ~none:D.Invalid_declaration (D.routing job) in
  let default = D.Queue.to_string route.default in
  let extras = List.filter_map (fun queue ->
    let text = D.Queue.to_string queue in
    if String.equal text default then None else Some (Printf.sprintf "queue %S" text))
    route.allowed in
  let setup = {|
let queue name =
  match D.Queue.make name with
  | Ok queue -> queue
  | Error D.Invalid_declaration -> invalid_arg "invalid queue declaration"
|} in
  let declaration = Printf.sprintf {|D.%s ~name:%S ~version:%d ~codec
        ~default:(queue %S) ~allow:[%s]%s|} constructor name version default (String.concat "; " extras) ending in
  Ok (render ~setup declaration)

let plan_routed kind ~name ~version ~default ~allow =
  match parse_identity ~name ~version with
  | None -> Error (Legacy_error Invalid_declaration)
  | Some version ->
      Result.map (planned ~name ~version) (routed_source kind ~name ~version ~default ~allow)
      |> Result.map_error (fun _ -> Invalid_routing)

let plan_with_options ~chain_step ~batch_job ~queue ~allow_queues ~name ~version =
  match queue, allow_queues with
  | None, [] ->
      Result.map_error (fun error -> Legacy_error error) (plan_with_mode ~chain_step ~batch_job ~name ~version)
  | None, _ -> Error Missing_default_queue
  | Some _, _ when chain_step || batch_job -> Error Conflicting_queue_mode
  | Some default, allow -> plan_routed Named_job ~name ~version ~default ~allow

let options_error_message = function
  | Legacy_error Conflicting_modes -> "Choose either --chain-step or --batch-job"
  | Legacy_error Invalid_declaration -> "Use a lowercase job identifier and a decimal version from 1 through 65535"
  | Missing_default_queue -> "Provide --queue when using --allow-queue"
  | Conflicting_queue_mode -> "Use --queue for standalone jobs"
  | Invalid_routing ->
      "Use lowercase ASCII queue names of 1 to 32 characters starting with a letter, with up to seven distinct overrides"

let plan_with_cli_options ~chain_step ~batch_job ~routed_chain_step ~queue ~allow_queues ~name ~version =
  if not routed_chain_step then
    Result.map_error options_error_message (plan_with_options ~chain_step ~batch_job ~queue ~allow_queues ~name ~version)
  else if chain_step || batch_job then Error "Choose --routed-chain-step as the only job mode"
  else
    match queue with
    | None -> Error "Provide --queue when using --routed-chain-step"
    | Some default ->
        Result.map_error options_error_message (plan_routed Named_chain_step ~name ~version ~default ~allow:allow_queues)

let plan_with_routed_modes ~chain_step ~batch_job ~routed_chain_step ~routed_batch_job
    ~queue ~allow_queues ~name ~version =
  if not routed_batch_job then
    plan_with_cli_options ~chain_step ~batch_job ~routed_chain_step ~queue ~allow_queues ~name ~version
  else if chain_step || batch_job || routed_chain_step then
    Error "Choose --routed-batch-job as the only job mode"
  else
    match queue with
    | None -> Error "Provide --queue when using --routed-batch-job"
    | Some default ->
        Result.map_error options_error_message
          (plan_routed Named_batch_job ~name ~version ~default ~allow:allow_queues)

let source plan = plan.source
let fields plan : (string * Yojson.Basic.t) list = [
  "name", `String plan.name;
  "version", `Int plan.version;
  "path", `String ("app/jobs/" ^ plan.filename);
  "next_actions", `List (List.map (fun message -> `String message) [
    "Review the payload codec and keep published job versions stable";
    "Register the module in Dune and bind its reviewed handler in the application job registry";
    "Build, inspect the compiled job declaration and test it with an owned disposable queue";
  ]);
]

let write ~cwd plan =
  Workspace_file.write ~cwd ~parent:"app" ~directory:"jobs" ~filename:plan.filename plan.source
