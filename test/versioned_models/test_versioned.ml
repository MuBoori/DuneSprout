open Framework_db
type note
let table = Query.table "test_versioned_notes"
let id = Query.column table "id" Sql_type.int64
let model : note Relation.model = Relation.public (Query.Key.identity id)
let body = Query.column table "body" (Sql_type.text ~max_bytes:120 ())
let history = Schema.Model_v1.declare table
let declaration = Versioned_model.declare model ~history ~field:body
let () =
  ignore declaration;
  assert (List.length (Schema.Model_v1.columns history) = 4)

let rejected f =
  match f () with
  | _ -> failwith "reserved declaration or assignment accepted"
  | exception Invalid_argument _ -> ()

let soft_history = Schema.Model_v1.declare_soft_delete table
let () =
  assert (List.length (Schema.Model_v1.columns soft_history) = 5);
  rejected (fun () -> Versioned_model.declare model ~history:soft_history ~field:body);
  let model = Relation.soft_delete ~history:soft_history model in
  ignore (Versioned_model.declare model ~history:soft_history ~field:body);
  rejected (fun () -> Versioned_model.declare model ~history ~field:body);
  let deleted_type = Sql_type.option Db_time.scalar in
  let deleted = Query.column table "fw_deleted_ms" deleted_type in
  rejected (fun () -> Versioned_model.declare model ~history:soft_history ~field:deleted);
  rejected (fun () -> Query.set deleted (Query.param deleted_type));
  let tenant = Query.column table "tenant_id" Sql_type.int64 in
  rejected (fun () ->
    Schema.Tenant_v1.layout ~id ~tenant ~insert:[Schema.Tenant_v1.Field deleted] ~update:[])
