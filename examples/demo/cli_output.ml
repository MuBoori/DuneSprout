type failure = { exit_code : int; code : string; message : string }
let fail exit_code code message = Error {exit_code; code; message}

let envelope operation = function
    | Ok data -> `Assoc ["schema_version", `Int 1; "operation", `String operation; "ok", `Bool true; "data", data], 0
    | Error error -> `Assoc ["schema_version", `Int 1; "operation", `String operation; "ok", `Bool false;
        "error", `Assoc ["code", `String error.code; "message", `String error.message]], error.exit_code

(* The last envelope error code of this process, read by the audited command
   gate to record [Failed <code>] without the message. *)
let last_failure : string option ref = ref None

let emit ~json operation result =
  (match result with Error error -> last_failure := Some error.code | Ok _ -> ());
  let envelope, code = envelope operation result in
  if json then Printf.printf "%s\n%!" (Yojson.Basic.to_string envelope)
  else (match result with
    | Ok data -> Printf.printf "%s\n%s\n%!" operation (Yojson.Basic.pretty_to_string data)
    | Error error -> Printf.eprintf "%s: %s\n%!" operation error.message);
  code

(* The commands with an external effect report one row for each call or run.
   Their report is the data and whether every selected row is [ok]. A failed
   one still prints every row: the status is 1, and [failure] is set for the
   audited gate here and not by [emit], which sees an ordinary envelope. *)
let emit_report ~json operation ~failure = function
  | Error error -> emit ~json operation (Error error)
  | Ok (data, true) -> emit ~json operation (Ok data)
  | Ok (data, false) ->
      let (_ : int) = emit ~json operation (Ok data) in
      last_failure := Some failure;
      1

(* [start] starts a client or runner, calls [run] and cleans up. It discards
   [run]'s result when its own cleanup fails, so an error result is kept here
   and never hidden by it. [expected] tells the exceptions that mean such a
   failure from faults of the program, which go on. *)
let settle ~expected start run =
  let refused = ref None in
  let kept input = match run input with
    | Error failure as result -> refused := Some failure; result
    | Ok _ as result -> result in
  try start kept
  with error when expected error ->
    match !refused with
    | Some failure -> Error failure
    | None -> fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted"

include Route_report

let print_route (entry : Http.manifest_entry) =
  let kind, _, detail = access_fields entry.access in
  Printf.printf "%s %s [%s: %s]\n" (method_name entry.meth) entry.path kind detail


let routes_version registry = (manifest_versions (Http.routes registry)).routes

let routes ~json registry =
  match registry with
  | Error () -> emit ~json "routes" (fail 2 "invalid_route_registry" "Invalid route registry")
  | Ok registry ->
      let entries = Http.routes registry in
      if json then emit ~json "routes" (Ok (`Assoc ["manifest_version", `Int (routes_version registry);
                                                   "routes", `List (List.map route_entry entries)]))
      else (List.iter print_route entries; 0)
