type t = {name:string; table:string; text_column:string; filename:string; source:string}
let name plan = plan.name
let table plan = plan.table
let text_column plan = plan.text_column
let path plan = "app/repositories/" ^ plan.filename
let source plan = plan.source
let next_actions = [
  "Review the generated opaque keys, exact table and column declarations, and sharing boundary";
  "Review and register a separate typed migration for the table and its identity and text columns";
  "Add the reviewed source to the repository library's explicit Dune modules and bind a scoped runtime pool";
  "Review database grants and test typed reads, writes and rollback on an owned disposable database";
]

let render table text_column = Printf.sprintf {|(* Shared-table repository for a reviewed runtime pool.
   The pool grants access to the entire table. Owner-private access requires
   a separate repository with an authenticated ownership predicate. *)
open Framework_db

include (struct
  module P = Postgres
  module Q = Query
  module W = P.Work
  module U = P.Unit_of_work
  type t = P.pool
  type id = int64
  type input = Text of string
  type row = {id : id; text : string}
  let of_pool pool = pool
  let id row = row.id
  let id_to_string = Int64.to_string
  let text row = row.text
  let ( let* ) = Result.bind

  let parse_id value =
    if String.length value > 19 then Error Error.Invalid_data else
    match Int64.of_string_opt value with
    | Some id when id > 0L && Int64.to_string id = value -> Ok id
    | _ -> Error Error.Invalid_data

  let input text =
    if text <> "" && String.length text <= 256 && String.is_valid_utf_8 text &&
       not (String.contains text '\000')
    then Ok (Text text) else Error Error.Invalid_data

  let row (id,text) =
    let* Text text = input text in
    if id > 0L then Ok {id;text} else Error Error.Invalid_data

  let table = Q.table %S
  let number = Sql_type.int64
  let value = Sql_type.text ~max_bytes:256 ()
  let key = Q.column table "id" number
  let contents = Q.column table %S value
  let fields = Q.pair (Q.field key) (Q.field contents)
  let by_id = Q.equal key (Q.param number)
  let insert = Q.insert table ~params:(Sql_type.scalar value)
    [Q.set contents (Q.param value)] ~returning:fields
  let lookup = Q.find table ~params:(Sql_type.scalar number) fields ~where:by_id
  let listing = Q.select table ~params:Sql_type.unit fields ~where:Q.all
    ~order_by:[Q.asc key] ~limit:50
  let replace = Q.update table ~params:(Sql_type.pair (Sql_type.scalar number) (Sql_type.scalar value))
    [Q.set contents (Q.right (Sql_type.scalar number) (Q.param value))]
    ~where:(Q.equal key (Q.left (Q.param number)))
  let remove = Q.delete table ~params:(Sql_type.scalar number) ~where:by_id

  let within ?work pool operation =
    let run work = W.guard ~pool work (fun () -> W.with_access ~pool work operation) in
    match work with Some work -> run work | None -> U.run (P.unit_of_work pool) run

  let create ?work repo (Text text) =
    within ?work repo (fun access -> let* result = W.find access insert text in row result)
  let find ?work repo id =
    within ?work repo (fun access ->
      let* result = W.find_opt access lookup id in
      match result with None -> Ok None | Some result -> Result.map Option.some (row result))
  let list ?work repo () =
    within ?work repo (fun access ->
      let* rows = W.collect access listing () in
      let rec decode acc = function
        | [] -> Ok (List.rev acc)
        | stored :: rest -> let* item = row stored in decode (item :: acc) rest in
      decode [] rows)
  let changed = function
    | 0 -> Ok false | 1 -> Ok true | _ -> Error Error.Invalid_data
  let update ?work repo id (Text text) =
    within ?work repo (fun access -> let* affected = W.exec access replace (id,text) in changed affected)
  let delete ?work repo id =
    within ?work repo (fun access -> let* affected = W.exec access remove id in changed affected)
end : sig
  type t
  type id
  type input
  type row
  val of_pool : Postgres.pool -> t
  val id : row -> id
  val id_to_string : id -> string
  val text : row -> string
  val parse_id : string -> (id, Error.t) result
  val input : string -> (input, Error.t) result
  val create : ?work:Postgres.Unit_of_work.t -> t -> input -> (row, Error.t) result
  val find : ?work:Postgres.Unit_of_work.t -> t -> id -> (row option, Error.t) result
  val list : ?work:Postgres.Unit_of_work.t -> t -> unit -> (row list, Error.t) result
  val update : ?work:Postgres.Unit_of_work.t -> t -> id -> input -> (bool, Error.t) result
  val delete : ?work:Postgres.Unit_of_work.t -> t -> id -> (bool, Error.t) result
end)
|} table text_column

let plan ~name ~table ~text_column =
  let identifier value = try ignore (Framework_db.Identifier.make value); true with Invalid_argument _ -> false in
  let lowercase = function 'a'..'z' -> true | _ -> false in
  if not (identifier name && String.length name <= 48 && lowercase name.[0] &&
          identifier table && identifier text_column && text_column <> "id") then Error ()
  else Ok {name;table;text_column;filename=name ^ "_repository.ml";source=render table text_column}

let write ~cwd plan =
  Workspace_file.write ~cwd ~parent:"app" ~directory:"repositories" ~filename:plan.filename plan.source
