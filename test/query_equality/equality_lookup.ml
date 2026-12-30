open Framework_db

let query table id key scalar =
  Query.find table ~params:(Sql_type.scalar scalar) (Query.field id)
    ~where:(Query.equal key (Query.param scalar)) |> Query.sql

let () =
  let module J = Queue_storage.Columns.Job in
  let key = Queue_storage.Columns.operation_key in
  let deliveries = Query.table "fw_event_deliveries" in
  print_endline (query J.table J.id J.op_key key);
  print_endline (query deliveries (Query.column deliveries "occurrence_id" Sql_type.int64)
    (Query.column deliveries "op_key" key) key)
