(* Lineage refers to durable work items because terminal queue rows can be pruned. *)
open Framework_db
module Q = Query
module S = Schema
let table = Q.table "demo_work_retries"
let item = Q.table "demo_work_items"
let number = Sql_type.int64
let slot = Q.column table "slot" number
let source = Q.column table "source_job_id" number
let target = Q.column table "target_job_id" number
let source_item = Q.column table "source_item_id" number
let target_item = Q.column table "target_item_id" number
let parent = Q.Key.identity (Q.column item "id" number)
let created = Q.column table "created_ms" Db_time.scalar

let migration = Framework_migrate.Migration.create
  ~version:"20261204060000" ~name:"create_work_retries" ~down:None
  ~up:[
    S.create_table table [
      S.key_column (Q.Key.unique slot);
      S.column ~unique:true "source_job_id" number;
      S.column ~unique:true "source_item_id" number;
      S.column ~unique:true "operation_id" (Sql_type.text ~max_bytes:32 ());
      S.column ~unique:true "target_job_id" number;
      S.column ~unique:true "target_item_id" number;
      S.time_column created;
    ];
    S.Foreign_key.(add (required ~name:"demo_work_retries_source_fk" source_item ~parent));
    S.Foreign_key.(add (required ~name:"demo_work_retries_target_fk" target_item ~parent));
    S.Check.(add (make ~name:"demo_work_retry_budget" (and_ (value slot Ge 1L) (value slot Le 4096L))));
    S.Check.(add (make ~name:"demo_work_retry_distinct_job" (and_ (value source Gt 0L) (columns source Lt target))));
    S.Check.(add (make ~name:"demo_work_retry_distinct_item" (and_ (value source_item Gt 0L) (columns source_item Lt target_item))));
  ]
