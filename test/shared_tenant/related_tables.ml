open Framework_db
module R=Relation
module L=Schema.Tenant_v1
module P=Schema.Shared_tenant_v1
module Q=Query
module S=Sql_type
type folder
type document
let folder=Q.table "test_scoped_folders"
let document=Q.table "test_scoped_documents"
let id t=Q.column t "local_id" S.int64
let tenant t=Q.column t "tenant_id" S.int64
let value t=Q.column t "n" S.int64
let parent=Q.column document "folder_id" (S.option S.int64)
let folder_layout=L.layout ~id:(id folder) ~tenant:(tenant folder) ~insert:[L.Field (value folder)] ~update:[]
let document_layout=L.layout ~id:(id document) ~tenant:(tenant document)
  ~insert:[L.Field parent;L.Field (value document)] ~update:[L.Field (value document)]
let folders : folder R.model=R.tenant ~unique_name:"test_scoped_folders_tenant_id_local_id_key" folder_layout
let documents : document R.model=R.tenant ~unique_name:"test_scoped_documents_tenant_id_local_id_key" document_layout
let link=R.optional ~name:"document_local_folder" ~child:documents parent ~parent:folders
let declaration relation layout extra=
  [Schema.create_table relation ([Schema.id "internal_key";L.tenant_reference (tenant relation);
       Schema.column "local_id" S.int64;Schema.column "n" S.int64]@extra)] @ P.protect layout
type assignment
let assignment=Q.table "test_scoped_assignments"
let folder_ref=Q.column assignment "folder_id" S.int64
let document_ref=Q.column assignment "document_id" S.int64
let kind_type=S.text ~max_bytes:16 ()
let kind=Q.column assignment "kind" kind_type
let assign_layout=L.layout ~id:(id assignment) ~tenant:(tenant assignment)
  ~insert:[L.Field kind;L.Field folder_ref;L.Field document_ref;L.Field (value assignment)] ~update:[]
let assignments : assignment R.model=R.tenant ~unique_name:"test_scoped_assignments_tenant_id_local_id_key" assign_layout
let source=R.required ~name:"assignment_folder" ~child:assignments folder_ref ~parent:folders
let target=R.required ~name:"assignment_document" ~child:assignments document_ref ~parent:documents
let tagged=R.discriminator ~source:assignments kind
let targets=R.polymorphic [
  R.case tagged ~tag:"folder" source (Q.field (value folder)) ~inject:(fun row->"folder/"^Int64.to_string row.value);
  R.case tagged ~tag:"document" target (Q.field (value document)) ~inject:(fun row->"document/"^Int64.to_string row.value)]
let pair=R.junction ~name:"assignment_pair" ~source ~target
let assigned=R.many_to_many pair ~limit:2 ~pivot:(Q.field (value assignment)) (Q.field (value document))
let folder_lock = Schema.Row_lock.declare folder ~name:"relation_lock"
let assignment_lock = Schema.Row_lock.declare assignment ~name:"relation_lock"
let direct_change = R.Change.children link (value document)
let pivot_change = R.Change.related pair (value document)
let history = Schema.Model_v1.declare document
let tracked = Versioned_model.declare documents ~history ~field:(value document)
let actions=declaration folder folder_layout [Schema.Row_lock.column folder_lock] @ declaration document document_layout (Schema.column "folder_id" (S.option S.int64) :: Schema.Model_v1.columns history)
  @ declaration assignment assign_layout [Schema.Row_lock.column assignment_lock;Schema.column "kind" kind_type;Schema.column "folder_id" S.int64;Schema.column "document_id" S.int64]
  @ [Schema.Model_v1.track history;Schema.Foreign_key.add (R.foreign_key link);Schema.Foreign_key.add (R.foreign_key source);
     Schema.Foreign_key.add (R.foreign_key target);Schema.Unique.add (R.junction_unique pair)]
let grants=P.grants folder_layout @ P.grants document_layout @ P.grants assign_layout
  @ [Schema.Model_v1.read_grant ~login:"framework_tenant_shared" history]
  @ List.map (Schema.Row_lock.grant ~login:"framework_tenant_shared") [folder_lock;assignment_lock]
let batch_update = Q.update_batch (Q.Key.identity (id document)) ~params:(S.scalar S.int64)
  [Q.set (value document) (Q.param S.int64)]
let batch_delete = Q.delete_batch (Q.Key.identity (id document))
let children=R.has_many link ~limit:3 (Q.field (value document))
let owner=R.belongs_to link (Q.field (value folder))
let models=[R.Model folders; R.Model documents;R.Model assignments]


let child_value = Q.equal (value document) (Q.param S.int64)
let parents_with = R.where_has link ~params:(S.scalar S.int64) (Q.field (value folder))
  ~where:Q.all ~child_where:child_value ~limit:5
let parents_without = R.where_doesnt_have link ~params:(S.scalar S.int64) (Q.field (value folder))
  ~where:Q.all ~child_where:child_value ~limit:5


let threshold comparison count =
  R.where_has_count ~comparison ~count link ~params:(S.scalar S.int64) (Q.field (value folder))
    ~where:Q.all ~child_where:(Q.compare_value (value document) Ge (Q.param S.int64)) ~limit:5
let one_child = threshold `Eq 1
let two_children = threshold `Ge 2
