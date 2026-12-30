type environment = Development | Test | Production

type error =
  | Missing of string
  | Invalid of string
  | Invalid_overrides
  | Concurrent_reload

let message = function
  | Missing name -> "Missing configuration setting " ^ name ^ "."
  | Invalid name -> "Invalid configuration setting " ^ name ^ "."
  | Invalid_overrides -> "Overrides must name distinct declared configuration settings."
  | Concurrent_reload -> "Configuration changed during reload."

let ( let* ) = Result.bind
let environment_name = "FRAMEWORK_ENV"

let checked name f =
  try Ok (f ()) with
  | Invalid_argument _ | Failure _ | Sys_error _ -> Error (Invalid name)

let environment ?override ~read () =
  match override with
  | Some value -> Ok value
  | None ->
      let* raw = checked environment_name (fun () -> read environment_name) in
      match raw with
      | None | Some "production" -> Ok Production
      | Some "development" -> Ok Development
      | Some "test" -> Ok Test
      | Some _ -> Error (Invalid environment_name)

type lookup = string -> string option
type 'a schema = {names:string list; decode_values:lookup -> ('a,error) result}

let valid_name name =
  let letter = function 'A'..'Z' | '_' -> true | _ -> false in
  String.length name >= 1 && String.length name <= 64 && letter name.[0] &&
  String.for_all (function '0'..'9' -> true | c -> letter c) name

let field ~name read =
  if not (valid_name name) || name = environment_name then invalid_arg "invalid configuration field name";
  {names=[name]; decode_values=read}

let decode_value ~name decode value =
  if String.length value > 16384 || not (String.is_valid_utf_8 value) || String.contains value '\000'
  then Error (Invalid name) else
  let* result = checked name (fun () -> decode value) in
  Result.map_error (fun () -> Invalid name) result

let required ~name ~decode =
  field ~name (fun read ->
    let* input = checked name (fun () -> read name) in
    match input with
    | None -> Error (Missing name)
    | Some value -> decode_value ~name decode value)

let optional ~name ~decode =
  field ~name (fun read ->
    let* input = checked name (fun () -> read name) in
    match input with
    | None -> Ok None
    | Some value -> Result.map Option.some (decode_value ~name decode value))

let default ~name ~decode fallback =
  field ~name (fun read ->
    let* input = checked name (fun () -> read name) in
    match input with
    | None -> decode_value ~name decode fallback
    | Some value -> decode_value ~name decode value)

let pair left right =
  if List.exists (fun name -> List.mem name right.names) left.names then
    invalid_arg "duplicate configuration field";
  {names=left.names @ right.names; decode_values=(fun read ->
    let* a = left.decode_values read in
    let* b = right.decode_values read in
    Ok (a,b))}

type 'a snapshot = {environment:environment; values:'a}
let snapshot_environment snapshot = snapshot.environment
let values snapshot = snapshot.values

let load ?environment:selected ?(overrides=[]) ~read schema =
  if List.compare_length_with overrides (List.length schema.names) > 0 then Error Invalid_overrides else
  let keys = List.map fst overrides in
  if List.length keys <> List.length (List.sort_uniq String.compare keys) ||
     not (List.for_all (fun key -> List.mem key schema.names) keys)
  then Error Invalid_overrides else
  let* environment = environment ?override:selected ~read () in
  let lookup name = match List.assoc_opt name overrides with
    | Some _ as found -> found
    | None -> read name in
  let* values = schema.decode_values lookup in
  Ok {environment;values}

type 'a store = {schema:'a schema; current:'a snapshot Atomic.t}

let store ?environment ?overrides ~read schema =
  let* snapshot = load ?environment ?overrides ~read schema in
  Ok {schema;current=Atomic.make snapshot}

let current store = Atomic.get store.current

let reload ?overrides ~read store =
  let prior = current store in
  let* updated = load ~environment:prior.environment ?overrides ~read store.schema in
  if Atomic.compare_and_set store.current prior updated then Ok updated
  else Error Concurrent_reload
