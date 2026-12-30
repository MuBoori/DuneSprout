open Framework_db
module S = Schema.Shared_tenant_v1
module L = Schema.Tenant_v1
let table = Query.table "test_shared_notes"
let id = Query.column table "id" Sql_type.int64
let tenant = Query.column table "tenant_id" Sql_type.int64
let value = Query.column table "n" Sql_type.int64
let scalar = Sql_type.scalar Sql_type.int64
let layout = L.layout ~id ~tenant ~insert:[L.Field value] ~update:[L.Field value]
let other = Query.table "test_shared_labels"
let other_id = Query.column other "id" Sql_type.int64
let other_tenant = Query.column other "tenant_id" Sql_type.int64
let other_value = Query.column other "n" Sql_type.int64
let other_layout = L.layout ~id:other_id ~tenant:other_tenant ~insert:[L.Field other_value] ~update:[L.Field other_value]
type branded
let note : branded Relation.model = Relation.tenant ~unique_name:"test_shared_notes_tenant_id_id_key" layout
let history = Schema.Model_v1.declare table
let tracked = Versioned_model.declare note ~history ~field:value
let soft_table = Query.table "test_shared_soft_notes"
let soft_id = Query.column soft_table "local_id" Sql_type.int64
let soft_tenant = Query.column soft_table "tenant_id" Sql_type.int64
let soft_value = Query.column soft_table "n" Sql_type.int64
let soft_json_type = Sql_type.option (Sql_type.jsonb ~max_bytes:256 ())
let soft_json = Query.column soft_table "payload" soft_json_type
let soft_fields = [L.Field soft_value; L.Field soft_json]
let soft_layout = L.layout ~id:soft_id ~tenant:soft_tenant ~insert:soft_fields ~update:soft_fields
type soft_brand
let soft_history = Schema.Model_v1.declare_soft_delete soft_table
let soft_model : soft_brand Relation.model =
  Relation.soft_delete ~history:soft_history (Relation.tenant ~unique_name:"test_shared_soft_notes_tenant_id_local_id_key" soft_layout)
let soft_tracked = Versioned_model.declare soft_model ~history:soft_history ~field:soft_value
let soft_scope value = Versioned_model.scope soft_model ~params:scalar
  ~where:(Query.equal soft_value (Query.param Sql_type.int64)) value
let scoped_soft_tracked = Versioned_model.declare ~default_scope:(soft_scope 11L)
  soft_model ~history:soft_history ~field:soft_value
let soft_projection = Versioned_model.project soft_model
  (Query.pair (Query.field soft_id) (Query.field soft_value))
let json_tracked = Versioned_model.declare_fields soft_model ~history:soft_history
  ~fields:Versioned_model.Fields.(pair (field soft_value) (field soft_json))
let soft_actions = [Schema.create_table soft_table (Schema.column "local_id" Sql_type.int64 ::
  L.tenant_reference soft_tenant :: Schema.column "n" Sql_type.int64 ::
  Schema.column "payload" soft_json_type :: Schema.Model_v1.columns soft_history);
  Schema.Model_v1.track soft_history] @ S.protect soft_layout
let protect ?(extra=[]) relation id owner layout =
  [Schema.create_table relation ([Schema.key_column (Query.Key.identity id);
    L.tenant_reference owner; Schema.column "n" Sql_type.int64] @ extra)] @ S.protect layout
let upsert_table = Query.table "test_shared_upsert"
let upsert_id = Query.column upsert_table "id" Sql_type.int64
let upsert_tenant = Query.column upsert_table "tenant_id" Sql_type.int64
let upsert_key_type = Sql_type.text ~max_bytes:32 ()
let upsert_key = Query.column upsert_table "note_key" upsert_key_type
let upsert_value = Query.column upsert_table "n" Sql_type.int64
let upsert_layout = L.layout ~id:upsert_id ~tenant:upsert_tenant
  ~insert:[L.Field upsert_key; L.Field upsert_value] ~update:[L.Field upsert_value]
let upsert_actions = protect ~extra:[Schema.column "note_key" upsert_key_type]
  upsert_table upsert_id upsert_tenant upsert_layout @
  [L.unique upsert_layout ~name:"test_shared_upsert_key" [L.Field upsert_key]]
let search_keys = Query.Read.select upsert_table ~params:(Sql_type.pair scalar (Sql_type.scalar upsert_key_type))
  (Query.field upsert_value)
  ~where:(Query.and_ (Query.equal upsert_tenant (Query.left (Query.param Sql_type.int64)))
    (Query.Full_text.matches (Query.Full_text.required ~config:Simple upsert_key) ~mode:All_words
      (Query.right scalar (Query.param upsert_key_type))))
  ~order_by:[Query.asc upsert_id] ~limit:8
let write_upsert ~inject_tenant =
  let key = Sql_type.scalar upsert_key_type in
  Query.upsert_batch upsert_table ~params:(Sql_type.pair scalar (Sql_type.pair key scalar))
    ~conflict:[Query.Upsert.Field upsert_tenant;Query.Upsert.Field upsert_key]
    ~update:[Query.Upsert.Field upsert_value]
    (let injected = Query.left (Query.param Sql_type.int64) in
     let supplied = Query.right scalar (Query.right key (Query.param Sql_type.int64)) in
     [Query.set upsert_tenant (if inject_tenant then injected else supplied);
      Query.set upsert_key (Query.right scalar (Query.left (Query.param upsert_key_type)));
      Query.set upsert_value (if inject_tenant then supplied else injected)])
let upsert = write_upsert ~inject_tenant:true
let forged_tenant_upsert = write_upsert ~inject_tenant:false
let migration = Framework_migrate.Migration.create ~version:"20261205000001" ~name:"install_shared_tenant_test"
  ~up:(S.authority @ Schema.Model_v1.authority @ protect ~extra:(Schema.Model_v1.columns history) table id tenant layout @ [Schema.Model_v1.track history] @ protect other other_id other_tenant other_layout @ Related_tables.actions @ soft_actions) ~down:None
let upsert_migration = Framework_migrate.Migration.create ~version:"20261205000002"
  ~name:"install_shared_upsert_test" ~up:upsert_actions ~down:None
let partition_table = Query.table "test_shared_partitioned"
let partition_id = Query.column partition_table "id" Sql_type.int64
let partition_tenant = Query.column partition_table "tenant_id" Sql_type.int64
let partition_value = Query.column partition_table "n" Sql_type.int64
let partition_layout = L.partitioned_layout ~id:partition_id ~tenant:partition_tenant
  ~insert:[L.Field partition_value] ~update:[L.Field partition_value]
let partition_key = Query.Key.identity partition_id
let partition_update = Query.update_batch ~target:`Partitioned_parent partition_key ~params:scalar
  [Query.set partition_value (Query.param Sql_type.int64)]
let partition_delete = Query.delete_batch ~target:`Partitioned_parent partition_key
let other_rows = Query.Read.select other ~params:(Sql_type.pair scalar Sql_type.unit) (Query.field other_value)
  ~where:(Query.equal other_tenant (Query.left (Query.param Sql_type.int64))) ~order_by:[Query.asc other_id] ~limit:32
let all = Query.Read.select table ~params:(Sql_type.pair scalar Sql_type.unit) (Query.field value)
  ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64))) ~order_by:[Query.asc id] ~limit:32
let pages = Query.Keyset.select ~params:(Sql_type.pair scalar Sql_type.unit) (Query.field value)
  ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64))) ~sort:value ~tie:(Query.Key.identity id)
  ~direction:Ascending ~size:1
let put = Query.update table ~params:(Sql_type.pair scalar scalar)
  [Query.set value (Query.right scalar (Query.param Sql_type.int64))]
  ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64)))
let add_values = Query.insert_batch table ~params:(Sql_type.pair scalar scalar)
  [Query.set tenant (Query.left (Query.param Sql_type.int64));
   Query.set value (Query.right scalar (Query.param Sql_type.int64))]
let swapped_batch = Query.insert_batch table ~params:(Sql_type.pair scalar scalar)
  [Query.set value (Query.left (Query.param Sql_type.int64));
   Query.set tenant (Query.right scalar (Query.param Sql_type.int64))]
let related inner = Query.Read.select_related ~presence:Exists ~outer:id ~inner
  ~params:(Sql_type.pair scalar Sql_type.unit) (Query.field value)
  ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64)))
  ~inner_where:Query.all ~order_by:[Query.asc value] ~limit:4
let join ~cross =
  let inner, output = if cross then other_id, other_value else id, value in
  Query.Read.left_join ~params:(Sql_type.pair scalar Sql_type.unit) ~left_on:id ~right_on:inner
    (Query.field value) (Query.field output)
    ~left_where:(Query.equal tenant (Query.left (Query.param Sql_type.int64)))
    ~right_where:Query.all ~order_by:[Query.Read.Left (Query.asc value)] ~limit:4
let union ~cross =
  let choose table tenant value =
    Query.Read.branch table (Query.field value)
      ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64)))
      ~order_by:[Query.asc value] ~limit:1 in
  let first = choose table tenant value in
  let second = if cross then choose other other_tenant other_value else choose table tenant value in
  Query.Read.union_all ~params:(Sql_type.pair scalar Sql_type.unit)
    ~order_by:[Query.Read.Asc 1] ~limit:2 [first;second]
let union_same = union ~cross:false
let union_cross = union ~cross:true
let aggregate_filter =
  Query.and_ (Query.equal tenant (Query.left (Query.param Sql_type.int64)))
    (Query.equal value (Query.right scalar (Query.param Sql_type.int64)))
let count = Query.Read.count table ~params:(Sql_type.pair scalar scalar) ~where:aggregate_filter
let exists = Query.Read.exists table ~params:(Sql_type.pair scalar scalar) ~where:aggregate_filter
let other_count = Query.Read.count other ~params:(Sql_type.pair scalar Sql_type.unit)
  ~where:(Query.equal other_tenant (Query.left (Query.param Sql_type.int64)))
let either_filter =
  Query.or_ (Query.equal tenant (Query.left (Query.param Sql_type.int64)))
    (Query.equal value (Query.right scalar (Query.param Sql_type.int64)))
let either_count = Query.Read.count table ~params:(Sql_type.pair scalar scalar) ~where:either_filter
let maximum = Query.Read.extreme table ~params:(Sql_type.pair scalar scalar)
  ~column:value ~which:Maximum ~where:either_filter
let sum, average =
  let column = Query.Integer.required Int64 value in
  let params = Sql_type.pair scalar scalar in
  Query.Read.sum table ~params ~column ~where:either_filter,
  Query.Read.avg table ~params ~column ~where:either_filter
let other_sum = Query.Read.sum other ~params:(Sql_type.pair scalar Sql_type.unit)
  ~column:(Query.Integer.required Int64 other_value)
  ~where:(Query.equal other_tenant (Query.left (Query.param Sql_type.int64)))
let distinct_values = Query.Read.count_column table ~params:(Sql_type.pair scalar scalar)
  ~column:value ~distinct:true ~where:either_filter
let value_groups = Query.Read.group_count table ~params:(Sql_type.pair scalar Sql_type.unit)
  ~by:(Query.field value) ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64))) ~limit:8
let qualifying_groups = Query.Read.group_count_having table ~params:(Sql_type.pair scalar scalar)
  ~by:(Query.field value) ~where:(Query.equal tenant (Query.left (Query.param Sql_type.int64)))
  ~comparison:`Ge ~threshold:(Query.right scalar (Query.param Sql_type.int64)) ~limit:8

let vector_table = Query.table "test_shared_vectors"
let vector_id = Query.column vector_table "id" Sql_type.int64
let vector_tenant = Query.column vector_table "tenant_id" Sql_type.int64
let vector_label = Query.column vector_table "n" Sql_type.int64
let vector_layout = L.layout ~id:vector_id ~tenant:vector_tenant
  ~insert:[L.Field vector_label] ~update:[L.Field vector_label]
let vector_column = Vector.column ~key:(Query.Key.identity vector_id) ~name:"embedding" ~dimensions:3
let vector_approval () = Result.get_ok (Vector.approve ~version:"0.8.7"
  ~source_sha384:"14abdc52ef6e3847b094485b33013d948762f6bba55913ca626d4aebc2e8ae724b5bbefcea999ead46b9fcd733c02074")
let vector_actions = protect ~extra:[Schema.Vector.column vector_column]
  vector_table vector_id vector_tenant vector_layout @ S.grants vector_layout
