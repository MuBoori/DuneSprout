open Framework_db
module R = Relation
type folder
type document
let folders = Query.table "bulk_parent"
let documents = Query.table "bulk_child"
let key t = Query.Key.identity (Query.column t "id" Sql_type.int64)
let folder : folder R.model = R.public (key folders)
let document : document R.model = R.public (key documents)
let foreign = Query.column documents "parent_id" Sql_type.int64
let child = R.required ~name:"bulk_parent_key" ~child:document foreign ~parent:folder
let rejected f = match f () with exception Invalid_argument _ -> () | _ -> failwith "invalid declaration accepted"
let () =
  let slot = Schema.Row_lock.declare folders ~name:"lock_slot" in
  assert (Schema.sql (Schema.Row_lock.grant ~login:"bulk_writer" slot) =
    {|GRANT UPDATE ("lock_slot") ON "public"."bulk_parent" TO "bulk_writer"|});
  rejected (fun () -> Schema.Row_lock.grant ~login:"public" slot);
  rejected (fun () -> R.Change.children child foreign);
  rejected (fun () -> R.Change.children child (Query.column documents "id" Sql_type.int64));
  rejected (fun () -> R.Change.children child (Query.column folders "n" Sql_type.int64));
  let shadow : document R.model = R.public (key folders) in
  let colliding = R.required ~name:"wrong_alias" ~child:shadow (Query.column folders "owner" Sql_type.int64) ~parent:folder in
  rejected (fun () -> R.Change.children colliding (Query.column folders "value" Sql_type.int64));
  let layout = Schema.Tenant_v1.layout ~id:(Query.column documents "id" Sql_type.int64)
    ~tenant:(Query.column documents "tenant_id" Sql_type.int64) ~insert:[]
    ~update:[Schema.Tenant_v1.Field (Query.column documents "n" Sql_type.int64)] in
  assert (Schema.Tenant_v1.permits_update layout (Query.column documents "n" Sql_type.int64));
  assert (not (Schema.Tenant_v1.permits_update layout (Query.column documents "n" Sql_type.bool)));
  assert (not (Schema.Tenant_v1.permits_update layout (Query.column documents "tenant_id" Sql_type.int64)))
