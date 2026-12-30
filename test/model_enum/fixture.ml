open Framework_db
module E = Sql_type.Enum
module V = Versioned_model
module P = Postgres
type status
let get = function Ok value -> value | Error error -> failwith (Error.message error)
let state : status E.t = get (E.make ~version:1 ~name:"article_status" "draft" ["published"])
let unrelated : status E.t = get (E.make ~version:1 ~name:"unrelated" "draft" [])
let cast descriptor value = get (E.of_storage descriptor value)
let draft = cast state "draft"
let published = cast state "published"
let table = Query.table "enum_articles"
let id_column = Query.column table "id" Sql_type.int64
let identity = Query.Key.identity id_column
type article
let model : article Relation.model = Relation.public identity
let history = Schema.Model_v1.declare table
let scalar = E.scalar state
let field = Query.column table "status" scalar
let optional = Query.column table "review" (Sql_type.option scalar)
let tracked = V.declare model ~history ~field
let reviewed = V.declare model ~history ~field:optional
let state_scope value =
  V.scope model ~params:(Sql_type.scalar scalar) ~where:(Query.equal field (Query.param scalar)) value
let based = V.declare ~default_scope:(state_scope draft) model ~history ~field
let projected = V.project model (Query.pair (Query.field id_column) (Query.field optional))
let json_type = Sql_type.option (Sql_type.jsonb ~max_bytes:128 ())
let metadata = Query.column table "metadata" json_type
module Fields = V.Fields

type article_edit = {status:status E.value; review:status E.value option; metadata:Jsonb.t option}
let edit_values edit = edit.status,(edit.review,edit.metadata)
let multi = V.declare_fields ~default_scope:(state_scope draft) model ~history
  ~fields:(Fields.pair (Fields.field field) (Fields.pair (Fields.field optional) (Fields.field metadata)))
let actions = Schema.Model_v1.authority @
  [Schema.create_table table ([Schema.key_column identity; Schema.Default.column field draft;
    Schema.Default.column optional None; Schema.Default.column metadata None] @ Schema.Model_v1.columns history); Schema.Model_v1.track history]

let pure () =
  assert (E.of_storage state "DRAFT" = Error Error.Invalid_data);
  assert (E.of_storage state "unlisted" = Error Error.Invalid_data);
  assert (E.make ~version:1 ~name:"invalid" "draft" ["draft"] = Error Error.Invalid_config);
  assert (E.make ~version:1 ~name:"invalid" "x" (List.init 32 (fun i -> string_of_int i)) = Error Error.Invalid_config);
  assert (E.make ~version:1 ~name:"invalid" (String.make 65 'a') [] = Error Error.Invalid_config);
  let foreign = cast unrelated "draft" in
  assert (not (Sql_type.Adapter.accepts scalar foreign));
  let rejects fields =
    match V.declare_fields model ~history ~fields with
    | exception Invalid_argument _ -> () | _ -> assert false in
  rejects (Fields.pair (Fields.field field) (Fields.field field));
  rejects (Fields.pair (Fields.field field) (Fields.field id_column));
  rejects (Fields.pair (Fields.field field)
    (Fields.field (Query.column (Query.table "unregistered") "foreign" scalar)));
  rejects (Fields.pair (Fields.field field)
    (Fields.field (Query.column table "fw_revision" Sql_type.int64)));
  let wide name = Fields.field (Query.column table name (Sql_type.text ~max_bytes:65536 ())) in
  rejects (Fields.pair (wide "large_a") (wide "large_b"));
  let module L = Schema.Tenant_v1 in
  let tenant_column = Query.column table "tenant_id" Sql_type.int64 in
  let layout = L.layout ~id:id_column ~tenant:tenant_column
    ~insert:[L.Field field;L.Field optional] ~update:[L.Field field] in
  let scoped : article Relation.model = Relation.tenant ~unique_name:"article_tenant_key" layout in
  (match V.declare_fields scoped ~history ~fields:(Fields.pair (Fields.field field) (Fields.field optional)) with
   | exception Invalid_argument _ -> () | _ -> assert false);
  assert (E.to_storage draft = "draft");
  let nested = Sql_type.pair Sql_type.unit (Sql_type.scalar (Sql_type.option scalar)) in
  let wire = get (Sql_type.Adapter.cursor_encode ~limit:128 nested ((),Some draft)) in
  assert (Sql_type.Adapter.cursor_decode ~limit:128 nested wire = Ok ((),Some draft));
  let updated : status E.t = get (E.make ~version:2 ~name:"article_status" "draft" ["published"]) in
  let updated = Sql_type.pair Sql_type.unit (Sql_type.scalar (Sql_type.option (E.scalar updated))) in
  assert (Sql_type.Adapter.cursor_shape nested <> Sql_type.Adapter.cursor_shape updated);
  assert (Sql_type.Adapter.cursor_decode ~limit:128 updated wire = Error Error.Invalid_data);
  assert (Sql_type.Adapter.cursor_encode ~limit:128 nested ((),Some foreign) = Error Error.Invalid_data);
  let shape descriptor = Sql_type.scalar (E.scalar descriptor) in
  let changed : status E.t = get (E.make ~version:1 ~name:"article_status" "draft" ["deleted"]) in
  let reordered : status E.t = get (E.make ~version:1 ~name:"article_status" "published" ["draft"]) in
  assert (Sql_type.Adapter.cursor_shape (shape state) <> Sql_type.Adapter.cursor_shape (shape changed));
  assert (Sql_type.Adapter.cursor_shape (shape state) = Sql_type.Adapter.cursor_shape (shape reordered));
  assert (Sql_type.Adapter.cursor_encode ~limit:1 nested ((),Some draft) = Error Error.Invalid_data);
  let tampered = String.sub wire 0 (String.length wire - 5) ^ "other" in
  assert (Sql_type.Adapter.cursor_decode ~limit:128 nested tampered = Error Error.Invalid_data)

let repo env action =
  let config = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  let outcome = P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let states = get (P.Versioned.bind ~pool tracked) in
    let reviews = get (P.Versioned.bind ~pool reviewed) in
    let read binding id = P.Versioned.find binding (Relation.key model id) in
    let value binding id = V.value (Option.get (get (read binding id))) in
    let created ?work binding submitted = match get (P.Versioned.mutate ?work binding (V.Create submitted)) with
      | V.Created row -> row | _ -> assert false in
    let key row = Relation.id (V.key row) in
    let replace binding old value = P.Versioned.mutate binding (V.Replace (old,value)) in
    let change_for id = Option.get (get (read states id)) in
    (match action with
    | "valid" ->
        assert (value states 1L = draft);
        assert (value reviews 1L = None);
        let row = created states published in
        let next = match get (replace states row draft) with
          | V.Replaced (_,row) -> row | _ -> assert false in
        assert (V.value next = draft && V.revision_number (V.revision next) = 2L);
        assert (replace states row published = Error Error.Conflict);
        assert (P.Versioned.mutate states (V.Create (cast unrelated "draft")) = Error Error.Invalid_data);
        let first = created reviews None in
        let next = match get (replace reviews first (Some published)) with
          | V.Replaced (_,row) -> row | _ -> assert false in
        assert (V.value next = Some published);
        let next = match get (replace reviews next None) with
          | V.Replaced (_,row) -> row | _ -> assert false in
        assert (V.value next = None && value reviews (key next) = None);
        (match get (P.Versioned.mutate reviews (V.Delete next)) with
         | V.Deleted row -> assert (V.value row = None) | _ -> assert false)
    | "multifield" ->
        let repo = get (P.Versioned.bind ~pool multi) in
        let submitted = {status=published;review=Some draft;
          metadata=Some (get (Jsonb.of_string "{\"z\":1.00,\"a\":2}"))} in
        let row = created repo (edit_values submitted) in
        let status,(review,stored_metadata) = V.value row in
        assert (status=published && review=Some draft);
        assert (stored_metadata<>None && V.revision_number (V.revision row)=1L);
        assert (P.Versioned.find repo (V.key row) = Ok None);
        let revised = {submitted with status=draft;review=None} in
        let live = match get (replace repo row (edit_values revised)) with
          | V.Replaced (_, live) -> live | _ -> assert false in
        assert (V.revision_number (V.revision live)=2L);
        assert (replace repo row (edit_values submitted) = Error Error.Conflict);
        assert (P.Versioned.find repo (V.key live) = Ok (Some live));
        assert (P.Versioned.find ~scope:(state_scope published) repo (V.key live) = Ok None);
        let rejected = {submitted with review=Some (cast unrelated "draft")} in
        assert (P.Versioned.mutate repo (V.Create (edit_values rejected)) = Error Error.Invalid_data);
        ignore (get (P.Versioned.mutate repo (V.Delete live)));
        let single = get (P.Versioned.bind ~pool (V.declare model ~history ~field:metadata)) in
        let row = created single submitted.metadata in
        assert (V.value row <> None);
        ignore (get (P.Versioned.mutate single (V.Delete row)))
    | "multifield-mismatch" ->
        let repo = get (P.Versioned.bind ~pool multi) in
        let row = Option.get (get (read repo 1L)) in
        let supplied = {status=published;review=Some published;metadata=Some (get (Jsonb.of_string "{\"x\":1}"))} in
        assert (replace repo row (edit_values supplied) = Error Error.Conflict);
        assert (read repo 1L = Ok (Some row))
    | "scopes" ->
        let binding = get (P.Versioned.bind ~pool based) in
        let id = Relation.key model 1L in
        let found = Option.get (get (P.Versioned.find binding id)) in
        assert (V.value found = draft);
        assert (get (P.Versioned.find_projected binding projected id) = Some (1L,None));
        assert (P.Versioned.find ~scope:(state_scope published) binding id = Ok None);
        assert (P.Versioned.find_projected ~scope:(state_scope published) binding projected id = Ok None);
        let same_brand : article Relation.model = Relation.public identity in
        let foreign = V.scope same_brand ~params:Sql_type.unit ~where:Query.all () in
        assert (P.Versioned.find ~scope:foreign binding id = Error Error.Invalid_data);
        let wrong_projection = V.project same_brand (Query.field field) in
        assert (P.Versioned.find_projected binding wrong_projection id = Error Error.Invalid_data);
        let wide = List.init 31 (fun _ -> Query.all) |> List.fold_left Query.and_ Query.all in
        let wide_scope = V.scope model ~params:Sql_type.unit ~where:wide () in
        let wide_model = V.declare ~default_scope:wide_scope model ~history ~field in
        let wide_binding = get (P.Versioned.bind ~pool wide_model) in
        assert (P.Versioned.find ~scope:wide_scope wide_binding id = Error Error.Invalid_config);
        let foreign_field = Query.column (Query.table "unregistered") "label" scalar in
        (match V.project model (Query.field foreign_field) with
         | exception Invalid_argument _ -> () | _ -> assert false);
        (match V.scope model ~params:(Sql_type.scalar scalar)
            ~where:(Query.equal foreign_field (Query.param scalar)) draft with
         | exception Invalid_argument _ -> () | _ -> assert false);
        let updated = match get (replace binding found published) with
          | V.Replaced (_,row) -> row | _ -> assert false in
        assert (V.value updated = published && V.revision_number (V.revision updated) = Int64.succ (V.revision_number (V.revision found)));
        assert (P.Versioned.find binding id = Ok None);
        assert (P.Versioned.find_projected binding projected id = Ok None);
        assert (value states 1L = published);
        ignore (get (replace binding updated draft))
    | "projected-corruption" ->
        let binding = get (P.Versioned.bind ~pool based) in
        let id = Relation.key model 1L in
        let staged = ref None in
        assert (value binding 1L = draft);
        let transaction = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
          let row = created ~work states published in
          staged := Some (V.key row);
          (* Reading just the business status still works. Choosing the
             corrupted optional review must veto this same work unit. *)
          let found = Option.get (get (P.Versioned.find ~work binding id)) in
          assert (V.value found = draft);
          assert (P.Versioned.find_projected ~work ~scope:(state_scope draft) binding projected id
            = Error Error.Invalid_data);
          Ok ()) in
        assert (transaction = Error Error.Rollback_only);
        assert (P.Versioned.find states (Option.get !staged) = Ok None);
        assert (value binding 1L = draft)
    | "cursor" ->
        let module Portable = P.Portable_adapter in
        let layout field = Query.Keyset.select ~params:Sql_type.unit
          (Query.pair (Query.field id_column) (Query.field field))
          ~where:Query.all ~sort:field ~tie:identity ~direction:Ascending ~size:1 in
        let page = layout field in
        let context,wire = get (Portable.public pool page () (fun source ->
          let rows,next = get (Portable.read source None) in
          assert (rows = [1L,draft]);
          Ok (Portable.context source,Option.get next))) in
        let rows,_ = get (Portable.public pool page () (fun source -> Portable.read source (Some wire))) in
        assert (rows = [2L,draft]);
        let newer : status E.t = get (E.make ~name:"article_status" ~version:2 "draft" ["published"]) in
        let other = layout (Query.column table "status" (E.scalar newer)) in
        let other_context = get (Portable.public pool other () (fun source ->
          assert (Portable.read source (Some wire) = Error Error.Invalid_data);
          Ok (Portable.context source))) in
        assert (other_context <> context)
    | "unknown" ->
        assert (read states 1L = Error Error.Invalid_data);
        assert (read reviews 1L = Error Error.Invalid_data)
    | "changed" -> assert (replace states (change_for 1L) published = Error Error.Conflict)
    | "corrupt" -> assert (replace states (change_for 1L) published = Error Error.Invalid_data)
    | _ -> invalid_arg "fixture action");
    Ok ()) in
  get outcome

let () =
  pure ();
  match Sys.argv.(1) with
  | "ddl" -> List.iter (fun action -> print_endline (Schema.sql action ^ ";")) actions
  | action -> Eio_main.run (fun env -> repo env action)
