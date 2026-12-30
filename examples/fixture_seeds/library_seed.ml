open Framework_db
module F = Framework_migrate.Factory
module S = Framework_migrate.Seed
module W = Postgres.Work
module Q = Query
module T = Sql_type
type state = Active | Archived
type input = {seed : int64; parents : int; children : int; state : state}
type shelf = {key : string; title : string; archived : bool}
type book = {key : string; title : string}
let shelves = F.define (fun p ->
  let key = Printf.sprintf "s%Ld_%d" p.seed p.index in
  {key;title="Shelf " ^ key;archived=false})
let books (parent : shelf) = F.define (fun p ->
  let key = Printf.sprintf "%s_b%d" parent.key p.index in {key;title="Book " ^ key})
let text = T.text ~max_bytes:80 ()
(* Both tables use a unique natural key and verify the exact immutable stored
   data. A losing concurrent insert re-reads in the next Read Committed statement. *)
let repository table_name column_name value_type =
  let table = Q.table table_name in
  let id = Q.column table "id" T.int64 and key = Q.column table "fixture_key" text in
  let title = Q.column table "title" text and value = Q.column table column_name value_type in
  let codec = T.scalar text in
  let lookup = Q.find table ~params:codec (Q.pair (Q.field id) (Q.pair (Q.field title) (Q.field value)))
    ~where:(Q.equal key (Q.param text)) in
  let insert = Q.insert_if_absent table ~conflict:(Q.Key.unique key)
    ~params:(T.pair codec (T.pair codec (T.scalar value_type)))
    [Q.set key (Q.left (Q.param text)); Q.set title (Q.right codec (Q.left (Q.param text)));
     Q.set value (Q.right codec (Q.right codec (Q.param value_type)))] ~returning:(Q.field id) in
  fun key title value -> S.row (fun access ->
    let ( let* ) = Result.bind in
    let verify = function
      | Some (id, stored) when stored = (title,value) -> Ok (S.Existing id)
      | _ -> Ok S.Different in
    let* current = W.find_opt access lookup key in
    match current with
    | Some _ -> verify current
    | None ->
      let* inserted = W.find_opt access insert (key,(title,value)) in
      match inserted with
      | Some id -> Ok (S.Inserted id)
      | None -> let* current = W.find_opt access lookup key in verify current)
let shelf_row = repository "fixture_shelves" "archived" T.bool
let book_row = repository "fixture_books" "shelf_id" T.int64
let prepare input =
  let ( let* ) = Option.bind in
  let factory = match input.state with
    | Active -> shelves | Archived -> F.state (fun shelf -> {shelf with archived=true}) shelves in
  let* parents = F.make ~seed:input.seed ~count:input.parents factory in
  let* families = F.related ~seed:input.seed ~parents ~per_parent:input.children books in
  let family ((shelf : shelf), children) =
    let ( let* ) = S.bind in
    let* id = shelf_row shelf.key shelf.title shelf.archived in
    S.each children (fun book ->
      let* _ = book_row book.key book.title id in S.return ()) in
  Some (List.length parents * (1 + input.children), S.each families family)
let manifest = S.manifest [S.register ~name:"library" ~prepare]
let migrations = Framework_migrate.Migration.manifest [M20261204060000_create_library_fixture.migration]
