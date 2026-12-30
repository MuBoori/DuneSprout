open Framework_db
module F = Fixture_session
module P = Postgres

(* This deployment's schema knows only the original columns. *)
let table = Query.table "rolling_records"
let id = Query.column table "id" Sql_type.int64
let body_type = Sql_type.text ~max_bytes:32 ()
let body = Query.column table "body" body_type
let insert = Query.insert table ~params:(Sql_type.scalar body_type)
  [Query.set body (Query.param body_type)] ~returning:(Query.field id)

let wait_to_release () =
  if read_line () <> "release" then failwith "expected release command"

let () = F.run ~user:"framework_roll_legacy" @@ fun session ->
  let write value = P.find session insert value in
  function
  | "baseline" -> F.written (write "baseline")
  | "expanded" -> F.written (write "legacy-expanded")
  | "rollback" -> F.written (write "legacy-rollback")
  | "hold" ->
      let outcome = P.transaction session (fun () ->
        Result.map (fun _ -> F.emit "held"; wait_to_release ()) (write "legacy-held")) in
      ignore (Result.get_ok outcome);
      F.emit "committed"
  | "arm" ->
      F.emit "armed";
      wait_to_release ();
      (match write "legacy-withheld" with
       | Error Error.Conflict ->
           F.emit "conflict";
           if read_line () <> "reconnect" then failwith "expected explicit reconnect";
           raise F.Fresh_connection
       | _ -> failwith "withheld legacy insert was not rejected by the database")
  | _ -> invalid_arg "invalid legacy command"
