module M = Framework_migrate.Migrator

let pending =
  let open Cmdliner.Arg in
  let parse text =
    match int_of_string_opt text with
    | Some code when code >= 0 && code <= 255 && string_of_int code = text -> Ok code
    | _ -> Error "expected a decimal exit status from 0 through 255" in
  let code = Conv.make ~docv:"CODE" ~parser:parse ~pp:Format.pp_print_int () in
  value & opt ~vopt:(Some 0) (some code) None & info ["pending"] ~docv:"CODE"
    ~doc:"Show pending migrations only. With --pending=CODE, exit with CODE when pending migrations exist."

let json (row : M.status) =
  let state, batch = match row.state with
    | M.Pending -> "pending", `Null
    | M.Applied n -> "applied", `Int n in
  `Assoc ["version", `String row.version; "name", `String row.name; "checksum", `String row.checksum;
          "state", `String state; "batch", batch]

let report ~pending ~emit = function
  | Error error -> emit (Error error)
  | Ok rows ->
      let rows = match pending with
        | None -> rows
        | Some _ -> List.filter (fun (row : M.status) -> row.state = M.Pending) rows in
      let status = emit (Ok (`List (List.map json rows))) in
      match pending, rows with Some code, _ :: _ when status = 0 -> code | _ -> status
