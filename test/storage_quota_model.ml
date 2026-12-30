open Framework_db
open Framework_migrate
module Q = Query

type policy = Fixture_coordinator.policy = {
  generation : int64;
  capacity : int;
  width_ms : int64;
  global_limit : int;
  peer_limit : int;
  identifier_limit : int;
  sweep_size : int;
}

let seeded = { generation = 1L; capacity = 8; width_ms = 2678400000L;
               global_limit = 12; peer_limit = 3; identifier_limit = 2; sweep_size = 2 }

let gate = Q.table "quota_gate"
let buckets = Q.table "quota_bucket"
let num = Sql_type.int64
let text = Sql_type.text ~max_bytes:256 ()
let time = Db_time.scalar
let gate_num name = Q.column gate name num
let gate_id = gate_num "id"
let generation = gate_num "generation"
let capacity = gate_num "capacity"
let width = gate_num "width_ms"
let global_limit = gate_num "global_limit"
let peer_limit = gate_num "peer_limit"
let identifier_limit = gate_num "identifier_limit"
let physical = gate_num "physical"
let floor = Q.column gate "floor" time
let key = Q.column buckets "key" text
let attempts = Q.column buckets "attempts" num
let expires = Q.column buckets "expires" time

let migration =
  let p = seeded in
  let seed = [gate_id, 1L; generation, p.generation; physical, 0L;
              capacity, Int64.of_int p.capacity; width, p.width_ms;
              global_limit, Int64.of_int p.global_limit; peer_limit, Int64.of_int p.peer_limit;
              identifier_limit, Int64.of_int p.identifier_limit] in
  let gate_cols = [Schema.key_column (Q.Key.unique gate_id); Schema.time_column ~initial:`Epoch floor] @
    List.map (fun name -> Schema.column name num)
      ["generation"; "physical"; "capacity"; "width_ms"; "global_limit"; "peer_limit"; "identifier_limit"] in
  Migration.manifest [Migration.create ~version:"20261204000005" ~name:"fixture_quota"
    ~up:[Schema.create_table gate gate_cols; Schema.seed_int64_row gate seed;
         Schema.create_table buckets [Schema.key_column (Q.Key.unique key);
           Schema.column "attempts" num; Schema.time_column expires];
         Schema.create_index ~name:"quota_expiry_key" buckets ["expires"; "key"]]
    ~down:(Some [Schema.drop_table buckets; Schema.drop_table gate])]
