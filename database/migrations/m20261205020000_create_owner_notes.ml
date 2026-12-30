open Framework_db
module Q = Query
module S = Schema

let table = Q.table "fw_owner_notes"
let accounts = Q.table "fw_accounts"
let owner = Q.column table "owner_id" Sql_type.int64
let account = Q.Key.unique (Q.column accounts "id" Sql_type.int64)

let migration = Framework_migrate.Migration.create
  ~version:"20261205020000" ~name:"create_owner_notes"
  ~up:[
    S.create_table table [
      S.id "id";
      S.column "owner_id" Sql_type.int64;
      S.column "revision" Sql_type.int64;
      S.column "body" (Sql_type.text ~max_bytes:160 ());
    ];
    S.Foreign_key.(add (required ~name:"fw_owner_notes_owner_fk" owner ~parent:account));
    S.create_index ~name:"fw_owner_notes_owner_idx" table ["owner_id";"id"];
  ]
  ~down:(Some [S.drop_table table])
