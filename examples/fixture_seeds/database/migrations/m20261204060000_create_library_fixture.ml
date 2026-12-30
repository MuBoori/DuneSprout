open Framework_db
let shelves = Query.table "fixture_shelves"
let books = Query.table "fixture_books"
let id = Query.column shelves "id" Sql_type.int64
let text = Sql_type.text ~max_bytes:80 ()
let columns = [Schema.id "id"; Schema.column ~unique:true "fixture_key" text; Schema.column "title" text]
let migration = Framework_migrate.Migration.create ~version:"20261204060000" ~name:"create_library_fixture"
  ~up:[Schema.create_table shelves (columns @ [Schema.column "archived" Sql_type.bool]);
       Schema.create_table books (columns @ [Schema.reference (Query.column books "shelf_id" Sql_type.int64)
                                                 ~parent:(Query.Key.identity id)])]
  ~down:(Some [Schema.drop_table books; Schema.drop_table shelves])
