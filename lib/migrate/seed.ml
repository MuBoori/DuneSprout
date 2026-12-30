module P = Framework_db.Postgres
module E = Framework_db.Error
type permission = Granted of bool
type guard_error = Invalid_environment | Production_guard
let authorize ~force = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") -> Ok (Granted force)
  | None | Some "production" -> if force then Ok (Granted force) else Error Production_guard
  | Some _ -> Error Invalid_environment
type 'a outcome = Inserted of 'a | Existing of 'a | Different
type error = Guard of guard_error | Mismatch | Database of Framework_db.Error.t
type report = {inserted : int; existing : int}
type run = {access : P.Work.access; budget : int; mismatch : bool ref; mutable inserted : int; mutable existing : int}
type 'a plan = run -> ('a, E.t) result
let return value _ = Ok value
let bind plan next run = Result.bind (plan run) (fun value -> next value run)
let row action run =
  if run.inserted + run.existing >= run.budget then Error E.Invalid_data else
  match action run.access with
  | Error _ as error -> error
  | Ok Different -> run.mismatch := true; Error E.Invalid_data
  | Ok (Inserted value) -> run.inserted <- run.inserted + 1; Ok value
  | Ok (Existing value) -> run.existing <- run.existing + 1; Ok value
let each values make =
  let rec loop run = function
    | [] -> Ok ()
    | value :: rest -> match make value run with Ok () -> loop run rest | Error _ as e -> e
  in fun run ->
    if List.compare_length_with values Factory.maximum_rows > 0 then Error E.Invalid_data else loop run values
type 'input registration = {name : string; prepare : 'input -> (int * unit plan) option}
type 'input manifest = 'input registration list
type component = {count : int; apply : unit plan}
type prepared = {rows : int; components : component list}
type prepare_error = Unknown_seed | Invalid_input
let register ~name ~prepare =
  ignore (Framework_db.Identifier.make name);
  {name;prepare}
let names registrations = List.map (fun entry -> entry.name) registrations
let manifest registrations =
  if List.compare_length_with registrations 64 > 0 then invalid_arg "seed manifest exceeds 64 entries";
  let all = names registrations in
  if List.length (List.sort_uniq String.compare all) <> List.length all then invalid_arg "duplicate seed name";
  registrations
let prepare registrations ~name input =
  match List.find_opt (fun r -> r.name = name) registrations with
  | None -> Error Unknown_seed
  | Some r -> match r.prepare input with
    | Some (rows, plan) when rows >= 0 && rows <= Factory.maximum_rows -> Ok {rows;components=[{count=rows;apply=plan}]}
    | _ -> Error Invalid_input
let rows prepared = prepared.rows
let compose entries =
  if List.compare_length_with entries 64 > 0 then Error Invalid_input else
  let rows, count = List.fold_left (fun (rows,count) p ->
    rows + p.rows, count + List.length p.components) (0,0) entries in
  if rows > Factory.maximum_rows || count > 64 then Error Invalid_input else
  Ok {rows;components=List.concat_map (fun p -> p.components) entries}

let evaluate ~access ~mismatch prepared =
  let rec apply (totals : report) = function
    | [] -> Ok totals
    | part :: rest ->
      let run = {access;budget=part.count;mismatch;inserted=0;existing=0} in
      match part.apply run with
      | Error _ as error -> error
      | Ok () when run.inserted + run.existing <> part.count -> Error E.Invalid_data
      | Ok () -> apply {inserted=totals.inserted + run.inserted;existing=totals.existing + run.existing} rest
  in apply {inserted=0;existing=0} prepared.components

let run (Granted force) ~pool prepared =
  match authorize ~force with
  | Error error -> Error (Guard error)
  | Ok _ ->
    let mismatch = ref false in
    let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
      P.Work.with_access ~pool work (fun access -> evaluate ~access ~mismatch prepared)) in
    match result with
    | Error E.Invalid_data when !mismatch -> Error Mismatch
    | _ -> Result.map_error (fun cause -> Database cause) result
