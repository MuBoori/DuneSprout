import pathlib
import subprocess
import sys
import tempfile

includes = []
for value in sys.argv[1:]:
    artifact = pathlib.Path(value).resolve()
    if not artifact.is_file():
        raise SystemExit(f"Missing interface: {artifact}")
    includes += ["-I", str(artifact.parent)]

controls = '''
open Framework_db
let inspect session = Postgres.Catalog.columns session (Identifier.make "notes")
let runtime_binding = Connection_binding.runtime ~name:"notes" ~setting:"NOTES_URL"
let schema_binding = Connection_binding.migration ~name:"schema" ~setting:"MIGRATION_URL"
let _ = Connection_binding.catalog [runtime_binding]
let parent = Query.table "parents"
let doc_type = Sql_type.jsonb ()
let doc = Query.column parent "doc" doc_type
let doc_source = Query.Jsonb.required doc
let _ = Schema.Jsonb_index.make ~name:"docs_gin" ~opclass:Jsonb_ops doc_source
let nullable_doc = Query.column parent "optional_doc" (Sql_type.option doc_type)
let _ = Query.Jsonb.contains doc_source (Query.param doc_type)
let _ = Query.Params.(build (Sql_type.int64 @: last doc_type)) @@
  fun _ _ document -> Query.Jsonb.contains doc_source document
let _ = Query.Jsonb.has_key (Query.Jsonb.optional nullable_doc) (Query.param Sql_type.json_key)
let _ = Schema.Default.column doc (Result.get_ok (Jsonb.of_string "{}"))
let child = Query.table "children"
let id = Query.column parent "id" Sql_type.int64
let key = Query.Key.identity id
let union_branch row = Query.Read.branch parent row ~where:Query.all ~order_by:[] ~limit:3
let integer_branch = union_branch (Query.field id)
let nullable_branch : (unit,int64 option) Query.Read.branch = union_branch (Query.field (Query.column parent "nullable" (Sql_type.option Sql_type.int64)))
let _ = Query.Read.union ~params:Sql_type.unit ~order_by:[Query.Read.Asc 1] ~limit:3
  [integer_branch;integer_branch]
let owner = Query.column child "owner" Sql_type.int64
let before = Query.column child "owner" Sql_type.int32
let _ = Schema.widen_integer before ~to_:owner
let _ = Schema.narrow_integer owner ~to_:before
let _ = Schema.drop_columns id [Schema.Field doc]
let owner_batch = Query.insert_batch child ~params:(Sql_type.scalar Sql_type.int64) [Query.set owner (Query.param Sql_type.int64)]
let tenant_batch = Query.insert_batch child ~params:(Sql_type.pair (Sql_type.scalar Sql_type.int64) (Sql_type.scalar Sql_type.int64))
  [Query.set owner (Query.left (Query.param Sql_type.int64));
   Query.set (Query.column child "value" Sql_type.int64) (Query.right (Sql_type.scalar Sql_type.int64) (Query.param Sql_type.int64))]
let payload = Query.column child "payload" Sql_type.int64
let key_column = Query.column child "local_key" Sql_type.int64
let i64 = Sql_type.scalar Sql_type.int64
let scoped_upsert = Query.upsert_batch child ~params:(Sql_type.pair i64 (Sql_type.pair i64 i64))
  ~conflict:[Query.Upsert.Field owner; Query.Upsert.Field key_column] ~update:[Query.Upsert.Field payload]
  [Query.set owner (Query.left (Query.param Sql_type.int64));
   Query.set key_column (Query.right i64 (Query.left (Query.param Sql_type.int64)));
   Query.set payload (Query.right i64 (Query.right i64 (Query.param Sql_type.int64)))]
let valid_upsert a = Postgres.Shared_tenant.upsert_batch a scoped_upsert [1L,2L]
let optional_owner = Query.column child "optional_owner" (Sql_type.option Sql_type.int64)
let moment = Query.column child "moment" Db_time.scalar
let nullable_moment = Query.column child "nullable_moment" (Sql_type.option Db_time.scalar)
let _ = Schema.Foreign_key.optional_parent moment ~parent:nullable_moment
let _ = Schema.Foreign_key.pair nullable_moment ~parent:nullable_moment
let _ = Schema.Default.set optional_owner (Some 2L)
let _ = Schema.Default.column moment (Result.get_ok (Db_time.of_epoch_ms 0L))
let _ = Schema.Check.make ~name:"bounded" (Schema.Check.and_ (Schema.Check.value owner Ge 0L)
  (Schema.Check.is_not_null optional_owner))
let composite_index = Schema.Index.make ~unique:true ~name:"entry_sort" (Query.asc owner) [Query.desc moment]
let _ = Schema.Index.drop composite_index
let _ = Schema.Index.rename composite_index ~to_:(Schema.Index.make ~unique:true ~name:"entry_sort_next" (Query.asc owner) [Query.desc moment])
let owner_fk = Schema.Foreign_key.required ~name:"owner_fk" owner ~parent:key
let _ = Schema.Foreign_key.with_actions ~on_delete:Cascade ~on_update:No_action owner_fk
let _ = Schema.Foreign_key.add_with_timing ~timing:Initially_deferred owner_fk
let _ = Schema.Foreign_key.set_timing owner_fk Initially_immediate
let _ = Schema.reference owner ~parent:key
let _ = Schema.optional_reference optional_owner ~parent:key
let _ = Schema.time_column ~initial:`Epoch moment
let _ = Schema.key_column (Query.Key.unique moment)
let _ = Query.at_or_before moment (Query.param Db_time.scalar)
let _ = Schema.seed_int64_row child [owner, 1L]
let _ = Query.insert_if_absent child ~conflict:(Query.Key.unique owner)
  ~params:(Sql_type.scalar Sql_type.int64) [Query.set owner (Query.param Sql_type.int64)]
  ~returning:(Query.field owner)
let read = Query.find child ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field owner) ~where:(Query.equal owner (Query.param Sql_type.int64))
let routed = Query.Read.find child ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field owner) ~where:(Query.equal owner (Query.param Sql_type.int64))
let read_route router = Postgres.Read_router.find_opt router routed 1L
let integer_sum = Query.Read.sum parent ~params:Sql_type.unit ~where:Query.all
  ~column:(Query.Integer.required Int64 id)
let read_sum router = Result.map (Option.map Query.Decimal.to_string) (Postgres.Read_router.find router integer_sum ())
let left_join = Query.Read.left_join ~params:Sql_type.unit ~left_on:id ~right_on:owner
  (Query.field id) (Query.field owner) ~left_where:Query.all ~right_where:Query.all
  ~order_by:[Query.Read.Right (Query.asc owner)] ~limit:4
let collect_join router : ((int64 * int64 option) list, Error.t) result =
  Postgres.Read_router.collect router left_join ()
let pages = Query.Keyset.select ~params:Sql_type.unit (Query.field id) ~where:Query.all
  ~sort:id ~tie:key ~direction:Ascending ~size:2
let page session = Postgres.page session pages ()
let numbered = Query.Pagination.select ~params:Sql_type.unit (Query.field id) ~where:Query.all
  ~sort:id ~tie:key ~direction:Descending
let window = Result.get_ok (Query.Pagination.request ~page:1 ~per_page:10)
let counted session = Postgres.paginate session numbered () window
let locked = Query.lock_key key (Query.field id)
let first = Query.first_available ~table:child ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field owner) ~where:(Query.equal owner (Query.param Sql_type.int64))
  ~order_by:[Query.asc owner]
let take_first ~pool work = Postgres.Work.with_access ~pool work (fun a ->
  Postgres.Work.take_first a first 1L)
let tenant_join binding work = Postgres.Work.with_tenant binding work (fun _ -> Ok ())
let veto work = Postgres.Work.rollback_veto work
let guarded ~pool work = Postgres.Work.guard ~pool work (fun () -> Ok ())
let reviewed ~pool work = Postgres.Work.with_access ~pool work (fun a ->
  Result.bind (Postgres.Work.lock a locked 1L) (fun _ -> Postgres.Work.wall_now a))
type author_model
type child_model
let author_model : author_model Relation.model = Relation.public key
let child_model : child_model Relation.model = Relation.public (Query.Key.identity (Query.column child "child_key" Sql_type.int64))
let parent_link = Relation.required ~name:"child_owner" ~child:child_model owner ~parent:author_model
let children = Relation.has_many parent_link ~limit:3 (Query.field owner)
let change_field = Query.column child "title" (Sql_type.text ~max_bytes:24 ())
let parent_filter = Relation.where_has parent_link ~params:(Sql_type.scalar Sql_type.int64)
  (Query.field id) ~where:Query.all ~child_where:(Query.equal owner (Query.param Sql_type.int64)) ~limit:4
let threshold_filter = Relation.where_has_count ~comparison:`Eq ~count:2 parent_link
  ~params:(Sql_type.scalar Sql_type.int64) (Query.field id)
  ~where:Query.all ~child_where:(Query.equal owner (Query.param Sql_type.int64)) ~limit:4
let parent_rows a = Postgres.Relations.select_parents a parent_filter 1L
let change = Relation.Change.children parent_link change_field
let bind_change ~pool = Postgres.Model_changes.bind ~pool change
let update ~pool source targets =
  let binding = Result.get_ok (bind_change ~pool) in
  Postgres.Model_changes.apply binding ~source ~targets ~expected:"draft" ~replacement:"ready"
let tracked=Versioned_model.declare child_model ~history:(Schema.Model_v1.declare child) ~field:change_field
let tracked_record = Versioned_model.declare_fields child_model ~history:(Schema.Model_v1.declare child)
  ~fields:Versioned_model.Fields.(pair (field change_field) (field owner))
let write_record pool =
  let binding = Result.get_ok (Postgres.Versioned.bind ~pool tracked_record) in
  Postgres.Versioned.mutate binding (Versioned_model.Create ("title",2L))
let tracked_repo pool = Result.get_ok (Postgres.Versioned.bind ~pool tracked)
let write_snapshot pool (old:(child_model,string) Versioned_model.snapshot) =
  Postgres.Versioned.mutate (tracked_repo pool) (Versioned_model.Replace (old,"saved"))
let related a = Postgres.Relations.load a children (Relation.key author_model 1L)
let read_owner (a : Postgres.Work.access) = Postgres.Work.find_opt a read 1L
type publishing
type membership
let publish : publishing Sql_type.Enum.t =
  Result.get_ok (Sql_type.Enum.make ~name:"publishing" ~version:1 "draft" ["live"])
let admit : membership Sql_type.Enum.t =
  Result.get_ok (Sql_type.Enum.make ~name:"membership" ~version:1 "draft" [])
let enum_field = Query.column parent "status" (Sql_type.Enum.scalar publish)
let enum_value = Result.get_ok (Sql_type.Enum.of_storage publish "draft")
let other_value = Result.get_ok (Sql_type.Enum.of_storage admit "draft")
let _ = Schema.Default.column enum_field enum_value

type model_a
type model_b
let a : model_a Relation.model = Relation.public key
let b : model_b Relation.model = Relation.public key
let scope_a = Versioned_model.scope a ~params:Sql_type.unit ~where:Query.all ()
let projection_b = Versioned_model.project b (Query.field enum_field)
let version_a = Versioned_model.declare ~default_scope:scope_a a
  ~history:(Schema.Model_v1.declare parent) ~field:enum_field
let ref_a = Relation.key a 1L
let _ = Postgres.Versioned.find ~scope:scope_a

'''

fixtures = [
    ("named_parameter_rejects_wrong_scalar",
     "let bad = Query.Params.(build (Sql_type.int64 @: last doc_type)) @@ fun _ number _ -> Query.Jsonb.contains doc_source number",
     "Jsonb.t"),
    ("named_parameter_rejects_wrong_input",
     "let bad = Query.Params.(build (Sql_type.int64 @: last doc_type)) @@ fun (params : string Sql_type.t) _ _ -> params",
     "string"),
    ("catalog_presence_raw_column", 'let bad s = Postgres.Catalog.has_column s (Identifier.make "notes") "body"', "Identifier.t"),
    ("catalog_set_raw_column", 'let bad s = Postgres.Catalog.has_columns s (Identifier.make "notes") ["body"]', "Identifier.t"),
    ("catalog_page_raw_cursor", 'let bad s = Postgres.Catalog.columns_page ~after:"body" s (Identifier.make "notes")', "Column_cursor.t"),
    ("catalog_page_migration", 'let bad (s:Postgres.migration Postgres.session) = Postgres.Catalog.columns_page s (Identifier.make "notes")', "Postgres.runtime"),
    ("catalog_set_migration", 'let bad (s:Postgres.migration Postgres.session) = Postgres.Catalog.has_columns s (Identifier.make "notes") []', "Postgres.runtime"),
    ("catalog_presence_migration", 'let bad (s:Postgres.migration Postgres.session) = Postgres.Catalog.has_table s (Identifier.make "notes")', "Postgres.runtime"),
    ("catalog_raw_after", 'let bad s = Postgres.Catalog.tables ~after:"notes" s', "Identifier.t"),
    ("catalog_list_migration", 'let bad (s:Postgres.migration Postgres.session) = Postgres.Catalog.tables s', "Postgres.runtime"),
    ("catalog_raw_name", 'let bad session = Postgres.Catalog.columns session "notes"', "Identifier.t"),
    ("catalog_index_page_raw_cursor", 'let bad s = Postgres.Catalog.indexes_page ~after:"idx" s (Identifier.make "notes")', "Index_cursor.t"),
    ("catalog_index_page_migration", 'let bad (s:Postgres.migration Postgres.session) = Postgres.Catalog.indexes_page s (Identifier.make "notes")', "Postgres.runtime"),
    ("catalog_index_raw_name", 'let bad s = Postgres.Catalog.has_index s (Identifier.make "notes") "notes_body_idx"', "Identifier.t"),
    ("catalog_index_migration", 'let bad (s:Postgres.migration Postgres.session) = Postgres.Catalog.has_index s (Identifier.make "notes") (Identifier.make "notes_body_idx")', "Postgres.runtime"),
    ("catalog_migration_authority", 'let bad (s:Postgres.migration Postgres.session) = inspect s', "Postgres.runtime"),
    ("model_scope_wrong_brand", """let bad = Versioned_model.declare ~default_scope:scope_a b
       ~history:(Schema.Model_v1.declare parent) ~field:enum_field""", "model_b"),
    ("model_projection_wrong_brand", "let bad binding = Postgres.Versioned.find_projected binding projection_b ref_a", "model_a"),
    ("model_scope_requires_typed_predicate", 'let bad = Versioned_model.scope a ~params:Sql_type.unit ~where:"TRUE" ()', "predicate"),
    ("model_projection_cannot_mutate", 'let bad binding = let _ = Postgres.Versioned.find_projected binding projection_b in Versioned_model.Delete projection_b', "snapshot"),
    ("enum_default_requires_domain", 'let bad = Schema.Default.column enum_field "draft"', "Enum.value"),
    ("enum_default_rejects_other_brand", 'let bad = Schema.Default.column enum_field other_value', "membership"),
    ("enum_filter_rejects_storage_type", 'let bad = Query.equal enum_field (Query.param (Sql_type.text ()))', "Enum.value"),
    ("enum_cannot_create_untyped_value", 'let bad : publishing Sql_type.Enum.value = "draft"', "Enum.value"),
    ("expression_text_input", "let bad = Query.Expression.lower (Query.Expression.column id)", "string"),
    ("expression_coalesce_requires_nullable", "let bad = Query.Expression.coalesce (Query.Expression.column id) ~fallback:(Query.Expression.column id)", "option"),
    ("join_requires_matching_key_types", 'let bad = Query.Read.inner_join ~params:Sql_type.unit ~left_on:id ~right_on:(Query.column child "wrong" Sql_type.bool)', "int64"),
    ("left_join_returns_optional_side", "let bad router : ((int64 * int64) list, Error.t) result = Postgres.Read_router.collect router left_join ()", "option"),
    ("related_key_type", "let bad = Query.Read.select_related ~presence:Exists ~outer:id ~inner:(Query.column child \"label\" (Sql_type.text ()))", "int64"),
    ("full_text_requires_text", "let bad = Query.Full_text.required ~config:Simple id", "string"),
    ("full_text_requires_bound_terms", "let bad c = Query.Full_text.matches c ~mode:Phrase (Query.param Sql_type.int64)", "string"),
    ("batch_delete_requires_change_access", "let bad (a:Postgres.Shared_tenant.read Postgres.Shared_tenant.access) = Postgres.Shared_tenant.delete_batch a (Query.delete_batch key) [1L]", "change"),
    ("batch_update_requires_change_access", "let bad (a:Postgres.Shared_tenant.read Postgres.Shared_tenant.access) spec = Postgres.Shared_tenant.update_batch a spec [1L] ()", "change"),
    ("batch_delete_requires_key_type", "let bad session = Postgres.delete_batch session (Query.delete_batch key) [true]", "int64"),
    ("upsert_requires_change_access","let bad (a:Postgres.Shared_tenant.read Postgres.Shared_tenant.access) = valid_upsert a","change"),
    ("upsert_requires_typed_rows","let bad a = Postgres.Shared_tenant.upsert_batch a scoped_upsert [1L,true]","int64"),
    ("union_rejects_nullable_shape_mismatch", "let bad = Query.Read.union ~params:Sql_type.unit ~order_by:[] ~limit:3 [integer_branch;nullable_branch]", "option"),
    ("union_requires_read_branches", "let bad q = Query.Read.union ~params:Sql_type.unit ~order_by:[] ~limit:3 [(q : (unit,unit,[`Zero]) Query.t)]", "Query.Read.branch"),
    ("batch_requires_typed_rows","let bad s = Postgres.insert_batch s owner_batch [true]","int64"),
    ("batch_requires_change_access","let bad (a:Postgres.Shared_tenant.read Postgres.Shared_tenant.access) = Postgres.Shared_tenant.insert_batch a tenant_batch [1L]","change"),
    ("jsonb_index_requires_jsonb_source", 'let bad = Schema.Jsonb_index.make ~name:"bad" ~opclass:Jsonb_ops id', "Jsonb.source"),
    ("jsonb_index_opclass_is_closed", 'let bad = Schema.Jsonb_index.make ~name:"bad" ~opclass:"jsonb_ops" doc_source', "opclass"),
    ("jsonb_operand_requires_document", "let bad = Query.Jsonb.contains doc_source (Query.param (Sql_type.text ()))", "Jsonb.t"),
    ("jsonb_key_requires_typed_key", "let bad = Query.Jsonb.has_key doc_source (Query.param (Sql_type.text ()))", "Jsonb.key"),
    ("jsonb_nullable_requires_wrapper", "let bad = Query.Jsonb.required nullable_doc", "option"),
    ("like_rejects_raw_pattern", 'let bad c = Query.Text.like c ["%"]', "part"),
    ("like_requires_bound_text", "let bad c = Query.Text.like c [Literal (Query.param Sql_type.int64)]", "string"),
    ("literal_text_requires_text_column", "let bad = Query.Text.required id", "string"),
    ("literal_text_requires_string_parameter",
     'let bad = Query.Text.matches (Query.Text.required (Query.column parent "body" (Sql_type.text ()))) ~mode:Prefix (Query.param Sql_type.int64)',
     "string"),
    ("jsonb_column_requires_jsonb", "let bad = Query.Jsonb.required id", "Jsonb.t"),
    ("jsonb_default_requires_value", "let bad = Schema.Default.column doc \"{}\"", "Jsonb.t"),
    ("count_having_requires_int64", "let bad = Query.Read.group_count_having parent ~by:(Query.field id) ~where:Query.all ~params:(Sql_type.scalar Sql_type.bool) ~comparison:`Eq ~threshold:(Query.param Sql_type.bool) ~limit:1", "int64"),
    ("range_columns_require_same_type", "let bad = Query.between_columns id ~lower:id ~upper:doc", "int64"),
    ("integer_aggregate_rejects_jsonb", "let bad = Query.Integer.required Int64 doc", "int64"),
    ("integer_aggregate_rejects_nullable_required", "let bad = Query.Integer.required Int64 optional_owner", "option"),
    ("integer_aggregate_rejects_time", "let bad = Query.Integer.required Int64 moment", "int64"),
    ("integer_aggregate_decimal_is_opaque", 'let bad : Query.Decimal.t = "1"', "Query.Decimal.t"),
    ("column_comparison_requires_same_type", "let bad = Query.compare_columns id `Eq doc", "int64"),
    ("range_requires_matching_bounds", "let bad = Query.between id ~lower:(Query.left (Query.param Sql_type.int64)) ~upper:(Query.right (Sql_type.scalar Sql_type.int64) (Query.param Sql_type.bool))", "int64"),
    ("null_test_requires_optional", "let bad = Query.is_null id", "option"),
    ("versioned_source_brand","let bad p (s:(author_model,string) Versioned_model.snapshot)=write_snapshot p s","child_model"),
    ("versioned_revision_brand","let bad (r:author_model Versioned_model.revision):child_model Versioned_model.revision=r","child_model"),
    ("versioned_requires_snapshot","let bad p=Postgres.Versioned.mutate (tracked_repo p) (Versioned_model.Delete 1L)","Versioned_model.snapshot"),
    ("soft_delete_requires_snapshot","let bad p=Postgres.Versioned.restore (tracked_repo p) (Relation.key child_model 1L)","Versioned_model.snapshot"),
    ("force_delete_preserves_model_brand","let bad p (s:(author_model,string) Versioned_model.snapshot)=Postgres.Versioned.force_delete (tracked_repo p) s","child_model"),
    ("versioned_record_requires_declared_field_order", """let bad p =
      let b = Result.get_ok (Postgres.Versioned.bind ~pool:p tracked_record) in
      Postgres.Versioned.mutate b (Versioned_model.Create (2L,"title"))""", "string"),
    ("versioned_record_requires_all_declared_fields", """let bad p =
      let b = Result.get_ok (Postgres.Versioned.bind ~pool:p tracked_record) in
      Postgres.Versioned.mutate b (Versioned_model.Create "title")""", "int64"),
    ("versioned_payload_type","let bad p=Postgres.Versioned.mutate (tracked_repo p) (Versioned_model.Create true)","string"),
    ("relation_changes_require_writer","let bad (a : Postgres.Relations.access) = Postgres.Model_changes.apply a","Model_changes.binding"),
    ("bulk_target_model","let bad ~pool = update ~pool (Relation.key author_model 1L) [Relation.key author_model 2L]","child_model"),
    ("bulk_field_type","let bad ~pool = Postgres.Model_changes.apply (Result.get_ok (bind_change ~pool)) ~expected:1L","string"),
    ("relation_read_cannot_write","let bad (a:Postgres.Relations.access) = Postgres.Shared_tenant.exec a","Shared_tenant.change"),
    ("relation_source_brand","let bad a = Postgres.Relations.load a children (Relation.key child_model 1L)","author_model"),
    ("relation_requires_capability","let bad (s:Postgres.runtime Postgres.session) = Postgres.Relations.eager s children []","Relations.access"),
    ("parent_filter_requires_reference", "let bad = Relation.where_doesnt_have children", "reference"),
    ("parent_filter_requires_capability", "let bad (s:Postgres.runtime Postgres.session) = Postgres.Relations.select_parents s parent_filter 1L", "Relations.access"),
    ("parent_filter_rejects_wrong_bound_value", 'let bad a = Postgres.Relations.select_parents a parent_filter "invalid"', "int64"),
    ("threshold_comparison_is_closed", "let bad = Relation.where_has_count ~comparison:`Between ~count:2 parent_link", "Eq"),
    ("threshold_requires_reference", "let bad = Relation.where_has_count ~comparison:`Eq ~count:2 children", "reference"),
    ("threshold_is_a_selector", "let bad access = Postgres.Relations.load access threshold_filter (Relation.key author_model 1L)", "Relation.t"),
    ("parent_filter_preserves_parent_brand", "let bad a : ((child_model, int64) Relation.item list, Error.t) result = parent_rows a", "author_model"),
    ("relation_requires_unique","let bad=Relation.has_one parent_link (Query.field owner)","unique_reference"),
    ("offset_requires_request", "let bad s = Postgres.paginate s numbered () (1,10)", "Pagination.request"),
    ("offset_requires_key", "let bad = Query.Pagination.select ~params:Sql_type.unit (Query.field id) ~where:Query.all ~sort:id ~tie:id ~direction:Ascending", "Key.t"),
    ("offset_rejects_keyset", "let bad s = Postgres.simple_paginate s pages () window", "Pagination.t"),
    ("offset_worker_scope", "let bad (s:Postgres.runtime Postgres.session) = Postgres.Work.paginate s numbered () window", "Work.access"),
    ("page_requires_unique", "let bad = Query.Keyset.select ~params:Sql_type.unit (Query.field id) ~where:Query.all ~sort:id ~tie:id ~direction:Ascending ~size:2", "Key.t"),
    ("page_requires_cursor", "let bad s = Postgres.page ~after:(1L,2L) s pages ()", "Keyset.cursor"),
    ("page_rejects_write", "let bad s = Postgres.page s (Query.delete parent ~params:Sql_type.unit ~where:Query.all) ()", "Keyset.t"),
    ("page_rejects_session_as_access", "let bad (a:Postgres.runtime Postgres.session) = Postgres.Work.page a pages ()", "Work.access"),
    ("aggregate_tenant_rejects_insert", """let bad access = Postgres.Shared_tenant.find access
      (Query.insert child ~params:(Sql_type.pair (Sql_type.scalar Sql_type.int64) Sql_type.unit)
        [Query.set owner (Query.left (Query.param Sql_type.int64))] ~returning:(Query.field owner)) ()""", "Query.Read.t"),
    ("aggregate_router_rejects_insert", """let bad router = Postgres.Read_router.find router
      (Query.insert child ~params:(Sql_type.scalar Sql_type.int64)
        [Query.set owner (Query.param Sql_type.int64)] ~returning:(Query.field owner)) 1L""", "Query.Read.t"),
    ("router_admission_rejects_insert", """let bad router = Postgres.Read_router.collect_if router
      ~admission:(Query.insert_if_absent child ~conflict:(Query.Key.unique owner)
        ~params:(Sql_type.scalar Sql_type.int64) [Query.set owner (Query.param Sql_type.int64)]
        ~returning:(Query.field owner)) ~params:1L ~admit:Option.is_some left_join ()""", "Query.Read.t"),
    ("router_rejects_write", """let bad router = Postgres.Read_router.find_opt router
      (Query.insert_if_absent child ~conflict:(Query.Key.unique owner) ~params:(Sql_type.scalar Sql_type.int64)
        [Query.set owner (Query.param Sql_type.int64)] ~returning:(Query.field owner)) 1L""", "Query.Read.t"),
    ("mixed_database_roles", "let bad = Connection_binding.catalog [runtime_binding; schema_binding]", "Postgres.migration"),
    ("tenant_join_raw_session", 'let bad binding session = Postgres.Work.with_tenant binding session (fun a -> Postgres.find_opt a read 1L)', "Postgres.session"),
    ("tenant_join_raw_access", 'let bad binding work = Postgres.Work.with_tenant binding work (fun a -> Postgres.Work.find_opt a read 1L)', "Work.access"),
    ("tenant_join_needs_work", 'let bad binding (s : Postgres.runtime Postgres.session) = tenant_join binding s', "Unit_of_work.t"),
    ("veto_access", 'let bad (a : Postgres.Work.access) = veto a', "Unit_of_work.t"),
    ("guard_session", 'let bad ~pool (s : Postgres.runtime Postgres.session) = guarded ~pool s', "Unit_of_work.t"),
    ("guard_access", 'let bad ~pool (a : Postgres.Work.access) = guarded ~pool a', "Unit_of_work.t"),
    ("locked_ordinary", 'let bad s = Postgres.find_opt s locked 1L', "Query.t"),
    ("locked_exec", 'let bad s = Postgres.exec s locked 1L', "Query.t"),
    ("locked_request", 'let bad = Query.Adapter.request locked', "Query.t"),
    ("ordinary_lock", 'let bad a = Postgres.Work.lock a read 1L', "locked_read"),
    ("runtime_lock", 'let bad (s : Postgres.runtime Postgres.session) = Postgres.Work.lock s locked 1L', "Work.access"),
    ("first_ordinary", 'let bad s = Postgres.find_opt s first 1L', "Query.t"),
    ("first_request", 'let bad = Query.Adapter.request first', "Query.t"),
    ("runtime_take_first", 'let bad (s : Postgres.runtime Postgres.session) = Postgres.Work.take_first s first 1L', "Work.access"),
    ("runtime_clock", 'let bad (s : Postgres.runtime Postgres.session) = Postgres.Work.wall_now s', "Work.access"),
    ("forged_clock", 'let bad : Db_time.t = 1L', "Db_time.t"),
    ("work_is_opaque", 'let bad (s : Postgres.runtime Postgres.session) : Postgres.Work.access = s', "Work.access"),
    ("work_no_transaction", 'let bad (a : Postgres.Work.access) = Postgres.transaction a (fun () -> Ok ())', "Postgres.session"),
    ("work_multiplicity", 'let bad a = Postgres.Work.find a read 1L', "Zero"),
    ("wrong_parameter", 'let bad = Query.equal id (Query.param (Sql_type.text ()))', "int64"),
    ("raw_query", 'let bad : (unit, unit, [`Zero]) Query.t = "DELETE FROM notes"', "Query.t"),
    ("missing_predicate", 'let bad = Query.Adapter.request (Query.delete child ~params:Sql_type.unit)', "where:"),
    ("retry_runtime_ddl", 'let bad pool = Postgres.Retry.run ~pool ~isolation:Postgres.Serializable ~max_attempts:2 (fun session -> Postgres.schema session (Schema.drop_table child))', "Postgres.migration"),
    ("tenant_forged_binding", 'let bad = Postgres.Tenant.run 1L (fun _ -> Ok ())', "Tenant.binding"),
    ("tenant_session", 'let bad (a:Postgres.Tenant.access) = Postgres.transaction a (fun () -> Ok ())', "Postgres.session"),
    ("tenant_unscoped_param", 'let bad (a:Postgres.Tenant.access) = Postgres.Tenant.find_opt a read 1L', "int64 *"),
    ("online_index_is_not_transactional_action",
     "let bad = Postgres.schema (failwith \"session\") (Schema.Index.Online.create_sql composite_index)", "Schema.action"),
    ("runtime_ddl", 'let bad (s : Postgres.runtime Postgres.session) = Postgres.schema s (Schema.drop_table child)', "Postgres.migration"),
    ("time_integer", 'let bad = Query.at_or_before moment (Query.param Sql_type.int64)', "int64"),
    ("time_column_nullable", 'let bad = Schema.time_column nullable_moment', "option"),
    ("time_default", 'let bad = Schema.time_column ~initial:`Now moment', "Epoch"),
    ("tighten_requires_nullable", "let bad = Schema.set_not_null owner ~to_:owner", "option"),
    ("relax_requires_matching_scalar", "let bad = Schema.drop_not_null moment ~to_:optional_owner", "epoch_ms"),
    ("narrow_requires_bigint", "let bad = Schema.narrow_integer before ~to_:before", "int64"),
    ("narrow_preserves_nullability", "let bad = Schema.narrow_optional_integer owner ~to_:before", "option"),
    ("widen_requires_integer", 'let bad = Schema.widen_integer owner ~to_:owner', "int32"),
    ("widen_target_requires_bigint", 'let bad = Schema.widen_integer before ~to_:before', "int64"),
    ("widen_preserves_nullability", 'let bad = Schema.widen_optional_integer before ~to_:optional_owner', "option"),
    ("rename_column_type", 'let bad = Schema.rename_column owner ~to_:optional_owner', "option"),
    ("composite_type", "let bad = Schema.Foreign_key.pair owner ~parent:moment", "int64"),
    ("composite_optional_parent", "let bad = Schema.Foreign_key.optional_parent moment ~parent:optional_owner", "epoch_ms"),
    ("composite_optional_child", "let bad = Schema.Foreign_key.optional_child owner ~parent:id", "option"),
    ("fk_parent_type", 'let bad = Schema.reference owner ~parent:(Query.Key.unique moment)', "int64"),
    ("staged_optional_fk", 'let bad = Schema.Foreign_key.optional ~name:"fk" owner ~parent:key', "option"),
    ("fk_action_closed", 'let bad = Schema.Foreign_key.with_actions ~on_delete:"CASCADE" ~on_update:Restrict owner_fk', "referential_action"),
    ("fk_action_requires_fk", 'let bad = Schema.Foreign_key.with_actions ~on_delete:Restrict ~on_update:Set_default composite_index', "Foreign_key.t"),
    ("fk_timing_closed", 'let bad = Schema.Foreign_key.set_timing owner_fk "DEFERRED"', "timing"),
    ("fk_timing_requires_fk", 'let bad = Schema.Foreign_key.set_timing composite_index Initially_deferred', "Foreign_key.t"),
    ("staged_fk_key", 'let bad = Schema.Foreign_key.required ~name:"fk" owner ~parent:id', "Query.Key.t"),
    ("fk_required", 'let bad = Schema.reference optional_owner ~parent:key', "option"),
    ("fk_optional", 'let bad = Schema.optional_reference owner ~parent:key', "option"),
    ("seed_type", 'let bad = Schema.seed_int64_row child [moment, 1L]', "int64"),
    ("wrong_default_type", 'let bad = Schema.Default.set owner "0"', "int64"),
    ("wrong_time_literal", 'let bad = Schema.Default.column moment 0L', "epoch_ms"),
    ("index_rename_requires_target", 'let bad = Schema.Index.rename composite_index ~to_:"new_index"', "Index.t"),
    ("index_rename_requires_source", 'let bad = Schema.Index.rename "old_index" ~to_:composite_index', "Index.t"),
    ("index_raw_order", 'let bad = Schema.Index.make ~name:"entry_sort" "id DESC" []', "Query.order"),
    ("index_requires_order", 'let bad = Schema.Index.make ~name:"entry_sort" id []', "Query.order"),
    ("group_drop_raw_column", 'let bad = Schema.drop_columns "id" []', "Query.column"),
    ("group_drop_raw_field", 'let bad = Schema.drop_columns id [Schema.Field "doc"]', "Query.column"),
    ("group_drop_runtime", 'let bad (s:Postgres.runtime Postgres.session) = Postgres.schema s (Schema.drop_columns id [Schema.Field doc])', "Postgres.migration"),
    ("index_drop_requires_definition", 'let bad = Schema.Index.drop "entry_sort"', "Index.t"),
    ("index_runtime_ddl", 'let bad (s:Postgres.runtime Postgres.session) = Postgres.schema s (Schema.Index.add composite_index)', "Postgres.migration"),
    ("check_raw_expression", 'let bad = Schema.Check.make ~name:"bad" "x = 1"', "expression"),
    ("check_parameter", 'let bad = Schema.Check.value owner Eq (Query.param Sql_type.int64)', "int64"),
    ("check_wrong_column", 'let bad = Schema.Check.columns owner Eq moment', "epoch_ms"),
    ("check_required_null", 'let bad = Schema.Check.is_null owner', "option"),
    ("identity_type", 'let bad = Query.Key.identity moment', "int64"),
]


def compile_fixture(directory, name, source):
    path = pathlib.Path(directory) / f"{name}.ml"
    path.write_text(source)
    return subprocess.run(["ocamlfind", "ocamlc", "-package", "caqti", *includes, "-c", str(path)],
                          cwd=directory, capture_output=True, text=True)


with tempfile.TemporaryDirectory(prefix="framework-db-types-") as directory:
    result = compile_fixture(directory, "controls", controls)
    if result.returncode:
        raise SystemExit(f"Database API positive controls failed: {result.stderr}")
    for name, source, expected in fixtures:
        result = compile_fixture(directory, name, controls + source)
        if result.returncode == 0 or expected not in result.stderr.partition('Error:')[2]:
            raise SystemExit(f"Expected typed database rejection for {name}: {result.stderr}")
print(f"Verified database API positive controls and {len(fixtures)} compilation rejections.")
