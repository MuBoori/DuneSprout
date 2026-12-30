open Framework_db
module T = Schema.Tenant_v1

let table = Query.table "demo_tenant_notes"
let id = Query.column table "id" Sql_type.int64
let tenant = Query.column table "tenant_id" Sql_type.int64
let key_type = Sql_type.text ~max_bytes:64 ()
let body_type = Sql_type.text ~max_bytes:1024 ()
let key = Query.column table "note_key" key_type
let body = Query.column table "body" body_type
let layout = T.layout ~id ~tenant ~insert:[T.Field key; T.Field body] ~update:[T.Field body]

let migration = Framework_migrate.Migration.create ~version:"20261204050000" ~name:"create_tenant_storage"
  ~up:(T.authority @ [Schema.create_table table [Schema.key_column (Query.Key.identity id);
    T.tenant_reference tenant; Schema.column "note_key" key_type; Schema.column "body" body_type];
    T.unique layout ~name:"demo_tenant_note_key_idx" [T.Field key]] @ T.protect layout)
  ~down:None
