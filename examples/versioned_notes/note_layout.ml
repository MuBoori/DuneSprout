open Framework_db
type note
type folder
let notes = Query.table "tracked_notes"
let folders = Query.table "tracked_folders"
let id table = Query.column table "id" Sql_type.int64
let identity table = Query.Key.identity (id table)
let note : note Relation.model = Relation.public (identity notes)
let folder : folder Relation.model = Relation.public (identity folders)
let body_type = Sql_type.text ~max_bytes:120 ()
let body = Query.column notes "body" body_type
let folder_column = Query.column notes "folder_id" (Sql_type.option Sql_type.int64)
let parent = Relation.optional ~name:"tracked_notes_folder" ~child:note folder_column ~parent:folder
let history = Schema.Model_v1.declare notes
let folder_lock = Schema.Row_lock.declare folders ~name:"relation_lock"
let declaration = Versioned_model.declare note ~history ~field:body
let constrained = Relation.Change.children parent body
