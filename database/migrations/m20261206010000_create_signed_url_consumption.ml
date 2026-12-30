(* Reviewed schema for durable single-use signed links. Creates the tables only;
   each application seeds its own gate slots in its own reviewed migration. *)
open Framework_db
module Q = Query
module S = Schema

let gate = Q.table "fw_signed_url_gate"
let consumed = Q.table "fw_signed_url_consumed"
let slot = Q.column gate "slot" Sql_type.int64
let occupied = Q.column gate "occupied" Sql_type.int64
let capacity = Q.column gate "capacity" Sql_type.int64
let floor = Q.column gate "floor_ms" Db_time.scalar
let owner = Q.column consumed "slot" Sql_type.int64
let digest = Q.column consumed "digest" (Sql_type.text ~max_bytes:43 ())
let expires = Q.column consumed "expires_ms" Db_time.scalar

let migration = Framework_migrate.Migration.create
  ~version:"20261206010000" ~name:"create_signed_url_consumption"
  ~up:[
    S.create_table gate [
      S.key_column (Q.Key.unique slot);
      S.column "occupied" Sql_type.int64;
      S.column "capacity" Sql_type.int64;
      S.time_column ~initial:`Epoch floor;
    ];
    S.Check.(add (make ~name:"fw_signed_url_gate_capacity"
      (and_ (value capacity Ge 1L) (value capacity Le 65536L))));
    S.Check.(add (make ~name:"fw_signed_url_gate_occupied"
      (and_ (value occupied Ge 0L) (columns occupied Le capacity))));
    S.create_table consumed [
      S.column "slot" Sql_type.int64;
      S.key_column (Q.Key.unique digest);
      S.time_column expires;
    ];
    S.Foreign_key.(add (required ~name:"fw_signed_url_consumed_slot_fk" owner ~parent:(Q.Key.unique slot)));
    S.Index.(add (make ~name:"fw_signed_url_consumed_due" (Q.asc owner) [Q.asc expires; Q.asc digest]));
  ]
  ~down:(Some [S.drop_table consumed; S.drop_table gate])
