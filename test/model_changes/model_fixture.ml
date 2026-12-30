open Framework_db
module R = Relation
module C = Relation.Change
module P = Postgres.Model_changes
module Q = Query
module S = Sql_type

type folder
type document
type entry
let folders = Q.table "bulk_folders"
let documents = Q.table "bulk_documents"
let entries = Q.table "bulk_entries"
let id t = Q.column t "id" S.int64
let model t = R.public (Q.Key.identity (id t))
let folder : folder R.model = model folders
let doc : document R.model = model documents
let entry : entry R.model = model entries
let parent t = Q.column t "folder_id" S.int64
let document_id = Q.column entries "document_id" S.int64
let value_type = S.option (S.text ~max_bytes:24 ())
let value = Q.column documents "value" value_type
let child = R.required ~name:"bulk_document_parent" ~child:doc (parent documents) ~parent:folder
let left = R.required ~name:"bulk_entry_folder" ~child:entry (parent entries) ~parent:folder
let right = R.required ~name:"bulk_entry_document" ~child:entry document_id ~parent:doc
let junction = R.junction ~name:"bulk_membership" ~source:left ~target:right
let direct = C.children child value
let pivot = C.related junction value
let lock_folder = Schema.Row_lock.declare folders ~name:"write_lock"
let lock_entry = Schema.Row_lock.declare entries ~name:"write_lock"
let schema () =
  let key t = Schema.key_column (Q.Key.identity (id t)) in
  let table t columns = Schema.create_table t (key t :: columns) in
  let actions = [
    table folders [Schema.column "label" S.int64;Schema.Row_lock.column lock_folder];
    table documents [Schema.column "folder_id" S.int64;Schema.column "value" value_type];
    table entries [Schema.column "folder_id" S.int64;Schema.column "document_id" S.int64;
      Schema.Row_lock.column lock_entry];
    Schema.Foreign_key.add (R.foreign_key child);Schema.Foreign_key.add (R.foreign_key left);
    Schema.Foreign_key.add (R.foreign_key right);Schema.Unique.add (R.junction_unique junction);
    Schema.Row_lock.grant ~login:"framework_app" lock_folder;
    Schema.Row_lock.grant ~login:"framework_app" lock_entry] in
  List.iter (fun a -> print_endline (Schema.sql a ^ ";")) actions
let ok = function Ok v -> v | Error e -> failwith (Error.message e)
let parse_value = function "-" -> None | v -> Some v
let run env =
  let config = ok (Postgres.Config.runtime ~statement_timeout_ms:10000 ~lock_timeout_ms:8000 ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let pool f = Postgres.with_pool ~stdenv:(env:>Caqti_eio.stdenv) config f in
  let action = Sys.argv.(1) in
  let source = R.key folder (Int64.of_string Sys.argv.(2)) in
  let raw = String.split_on_char ',' Sys.argv.(3) |> List.filter_map
    (function "" -> None | s -> Some (R.key doc (Int64.of_string s))) in
  let expected=parse_value Sys.argv.(4) and replacement=parse_value Sys.argv.(5) in
  let bind = P.bind in
  let ( let* ) = Result.bind in
  let update ~pool targets =
    let* operation = bind ~pool (if action="pivot" then pivot else direct) in
    P.apply operation ~source ~targets ~expected ~replacement in
  let result = pool (fun first ->
    match action with
    | "derived" | "different-pool" ->
        let* reader=Postgres.Relations.bind ~pool:first [R.Model folder;R.Model doc] in
        let* related=Postgres.Relations.read ~max_queries:1 reader (fun a ->
          Postgres.Relations.load a (R.has_many child ~limit:16 (Q.field (id documents))) source) in
        let targets=List.map (fun r -> r.R.key) related.items in
        if action="derived" then update ~pool:first targets else pool (fun other -> update ~pool:other targets)
    | _ -> update ~pool:first raw) in
  match result with
  | Ok (C.Changed n) -> Printf.printf "changed %d\n" n
  | Ok (C.Already_at_value n) -> Printf.printf "already %d\n" n
  | Error e -> print_endline (Error.message e)
let () = if Sys.argv.(1)="schema" then schema () else Eio_main.run run
