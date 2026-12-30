module A = Query.Adapter
module S = Schema
module F = Schema.Foreign_key
module T = Caqti.Template.Row_type
module Q = Caqti.Template.Query
type local = {layout:S.Tenant_v1.t; tenant:int64 Query.column; unique:S.Unique.t}
type 'm model = { token:unit ref; id:int64 Query.Key.t; table:Query.table; local:local option; soft_delete:bool }
type packed = Model : 'm model -> packed
type origin = {route:unit ref; database:A.page_scope option; tenant:int64 option; actor:int64 option}
type 'm key = {owner:unit ref; raw:int64; origin:origin option}
let key m raw = {owner=m.token;raw;origin=None}
let id k = k.raw
let id_column m = A.key_column m.id
let public id =
  let col = A.key_column id in
  if Sql_type.Adapter.descriptor (A.column_scalar col) <> Sql_type.Adapter.descriptor Sql_type.int64 then
    invalid_arg "model identifier must be a non-null bigint";
  {token=ref ();id;table=A.column_table col;local=None;soft_delete=false}
let tenant ~unique_name layout =
  let table = S.Tenant_v1.table layout in
  let tenant = Query.column table (S.Tenant_v1.tenant_name layout) Sql_type.int64 in
  let id = Query.column table (S.Tenant_v1.identity_name layout) Sql_type.int64 in
  let unique = S.Unique.make ~name:unique_name tenant [S.Unique.Field id] in
  {token=ref ();id=Query.Key.unique id;table;local=Some {layout;tenant;unique};soft_delete=false}

let soft_delete ~history model =
  if model.table <> S.Model_v1.table history || not (S.Model_v1.soft_delete history) then
    invalid_arg "soft deletion requires matching model history";
  {model with token=ref ();soft_delete=true}

type link = Required of int64 Query.column | Optional of int64 option Query.column
type ('p,'c) reference = {parent:'p model; child:'c model; link:link; fk:F.t; declaration:unit ref}
let link_name = function Required c -> A.column_name c | Optional c -> A.column_name c
let link_table = function Required c -> A.column_table c | Optional c -> A.column_table c
let reference ~name ~child link ~parent =
  if link_table link <> child.table then invalid_arg "foreign key is on a different child model";
  let fk = match parent.local,child.local with
    | None,None -> (match link with Required c -> F.required ~name c ~parent:parent.id
                                 | Optional c -> F.optional ~name c ~parent:parent.id)
    | Some p,Some c ->
        let parent_id = id_column parent in
        let rest = match link with Required col -> F.pair col ~parent:parent_id
                                 | Optional col -> F.optional_child col ~parent:parent_id in
        F.composite ~name ~parent:p.unique (F.pair c.tenant ~parent:p.tenant) [rest]
    | _ -> invalid_arg "models require the same visibility" in
  {parent;child;link;fk;declaration=ref ()}
let required ~name ~child col ~parent = reference ~name ~child (Required col) ~parent
let optional ~name ~child col ~parent = reference ~name ~child (Optional col) ~parent
let foreign_key r = r.fk
type ('p,'c) unique_reference = {reference:('p,'c) reference; unique:S.Unique.t}
let unique ~name reference =
  let (S.Unique.Field field) = match reference.link with Required c -> S.Unique.Field c | Optional c -> S.Unique.Field c in
  let unique = match reference.child.local with
    | None -> S.Unique.make ~name field []
    | Some c -> S.Unique.make ~name c.tenant [S.Unique.Field field] in
  {reference;unique}
let uniqueness r = r.unique

type ('m,'r) item = {key:'m key;value:'r}
type 'a page = {items:'a list;has_more:bool}
type ('m,'r,'v) shape =
  | One : ('m,'r,('m,'r) item option) shape
  | Many : int -> ('m,'r,('m,'r) item page) shape
  | Count : ('m,int64,int64) shape
type 'r statement = ((string * int64 option * string option),int64 * (int64 * 'r),[`Zero | `One | `Many]) Caqti.Template.Request.t
type ('p,'v) t = Edge : {
  source:'p model; target:'c model; touched:packed list; shape:('c,'r,'v) shape;
  request:'r statement; count_request:int64 statement; tag:string option
} -> ('p,'v) t

let maximum_parents = 32
let limit : type a b c. (a,b,c) shape -> int = function One | Count -> 1 | Many n -> n
let quoted = Identifier.quoted
let column m = quoted (A.column_name (id_column m))
let qualified alias col = alias ^ "." ^ quoted col
let id_sql alias m = alias ^ "." ^ column m
let scope alias m =
  let tenant = match m.local with
    | None -> ""
    | Some l -> " AND " ^ qualified alias (A.column_name l.tenant) ^ "=args.tenant" in
  if m.soft_delete then tenant ^ " AND " ^ qualified alias A.soft_delete_column ^ " IS NULL"
  else tenant
let projection m alias row = A.relation_projection ~table:m.table ~alias:(Identifier.make alias) ~rows:1 row

let build ?tag ~source ~target ~touched ~from ~where shape (fields,codec,wire) =
  let n = limit shape in
  if n<1 || n>16 then invalid_arg "relationship page size must be 1 through 16";
  let max_rows = maximum_parents*(n+1)+1 in
  if List.compare_length_with fields 30>0 || wire+2*Sql_type.Adapter.wire_bytes Sql_type.int64>1048576/max_rows
  then invalid_arg "relationship result exceeds wire budget";
  let labels = List.mapi (fun i _ -> "f" ^ string_of_int i) fields in
  let selection = String.concat "," (List.map2 (fun field label -> field ^ " AS " ^ label) fields labels) in
  let source_key=Sql_type.Adapter.projection Sql_type.int64 (id_sql "s" source) in
  let target_key=Sql_type.Adapter.projection Sql_type.int64 (id_sql "t" target) in
  let roots=" FROM args CROSS JOIN LATERAL pg_catalog.unnest(args.keys) WITH ORDINALITY AS k(id,ord) JOIN " ^
    A.table_sql source.table ^ " s ON " ^ id_sql "s" source ^ "=k.id" ^ scope "s" source in
  let related=" FROM " ^ from ^ " WHERE " ^ where in
  let request row sql = Caqti.Template.Request.create Caqti.Template.Request.Dynamic
    (T.t3 (T.redacted T.string) (T.option T.int64) (T.option (T.redacted T.string)),T.t2 T.int64 (T.t2 T.int64 row),Caqti.Template.Row_mult.zero_or_more)
    (fun _ -> Q.concat [Q.lit "WITH args AS (SELECT ";Q.param 0;Q.lit "::bigint[] AS keys,";
                        Q.param 1;Q.lit "::bigint AS tenant,";Q.param 2;Q.lit "::text AS kind) ";Q.lit sql]) in
  let read=request (Sql_type.Adapter.caqti codec)
    ("SELECT " ^ source_key ^ ",r.related," ^ String.concat "," (List.map ((^) "r.") labels) ^
     roots ^ " CROSS JOIN LATERAL (SELECT " ^ target_key ^ " AS related," ^ selection ^ related ^
     " ORDER BY " ^ id_sql "t" target ^ " LIMIT " ^ string_of_int (n+1) ^
     ") r ORDER BY k.ord,r.related LIMIT " ^ string_of_int max_rows) in
  let count_request=request T.int64 ("SELECT " ^ source_key ^ ",0::bigint,(SELECT count(*)" ^ related ^ ")" ^
    roots ^ " ORDER BY k.ord LIMIT " ^ string_of_int (maximum_parents+1)) in
  Edge {source;target;touched;shape;request=read;count_request;tag}

let direct ?filter ~source ~target source_column target_column shape row =
  let tag,extra = match filter with None -> None,"" | Some (alias,column,tag) ->
    Some tag," AND " ^ qualified alias column ^ "::pg_catalog.text COLLATE pg_catalog.\"C\"=args.kind COLLATE pg_catalog.\"C\"" in
  build ?tag ~source ~target ~touched:[Model source;Model target] ~from:(A.table_sql target.table ^ " t")
    ~where:(qualified "t" target_column ^ "=" ^ qualified "s" source_column ^ scope "t" target ^ extra)
    shape (projection target "t" row)
let has_many ref ~limit row = direct ~source:ref.parent ~target:ref.child (A.column_name (id_column ref.parent))
  (link_name ref.link) (Many limit) row
let has_one r row =
  let ref = r.reference in direct ~source:ref.parent ~target:ref.child (A.column_name (id_column ref.parent))
    (link_name ref.link) One row
let belongs_to ref row = direct ~source:ref.child ~target:ref.parent (link_name ref.link)
  (A.column_name (id_column ref.parent)) One row

type ('p,'m,'r) parent_filter = Parent_filter : {
  parent:'m model;
  child:'c model;
  request:('bound, int64 * 'r, [`Zero | `One | `Many]) Caqti.Template.Request.t;
  bind:int64 option -> 'p -> ('bound,Error.t) result;
  limit:int
} -> ('p,'m,'r) parent_filter

let parent_filter ~matching reference ~params row ~where ~child_where ~limit =
  let parent = reference.parent and child = reference.child in
  let outer = id_column parent in
  let inner = match reference.link with Required field -> `Required field | Optional field -> `Optional field in
  let live model where =
    if model.soft_delete then
      let deleted = Query.column model.table (Identifier.name A.soft_delete_column)
        (Sql_type.option Db_time.scalar) in
      Query.and_ where (Query.is_null deleted)
    else where in
  let compile params ~where ~child_where bind =
    let read = A.relation_select ~matching ~outer ~inner ~params (Query.pair (Query.field outer) row)
      ~where:(live parent where) ~inner_where:(live child child_where) ~limit in
    Parent_filter {parent;child;request=A.request (A.read_statement read);bind;limit} in
  match parent.local,child.local with
  | None,None ->
      compile params ~where ~child_where (fun tenant input ->
        if Option.is_none tenant then Ok input else Error Error.Invalid_config)
  | Some parent_scope,Some child_scope ->
      let where,child_where = A.relation_filters_left ~params ~where ~inner_where:child_where in
      let tenant = Query.right params (Query.param Sql_type.int64) in
      let scoped (scope : local) where = Query.and_ where (Query.equal scope.tenant tenant) in
      compile (Sql_type.pair params (Sql_type.scalar Sql_type.int64))
        ~where:(scoped parent_scope where) ~child_where:(scoped child_scope child_where)
        (fun tenant input -> match tenant with
          | Some tenant -> Ok (input,tenant)
          | None -> Error Error.Invalid_config)
  | _ -> invalid_arg "models require the same visibility"

let where_has reference = parent_filter ~matching:(`Presence Query.Read.Exists) reference
let where_doesnt_have reference = parent_filter ~matching:(`Presence Query.Read.Absent) reference
let where_has_count ~comparison ~count reference =
  parent_filter ~matching:(`Count (comparison,count)) reference

type ('p,'c,'j) junction = {left:('p,'j) reference;right:('c,'j) reference;pair:S.Unique.t}
let junction ~name ~source ~target =
  if source.child.token!=target.child.token || link_name source.link=link_name target.link
  then invalid_arg "junction requires two distinct references on one model";
  let field = function Required c -> S.Unique.Field c | Optional c -> S.Unique.Field c in
  let S.Unique.Field first=field source.link in
  let pair = match source.child.local with
    | None -> S.Unique.make ~name first [field target.link]
    | Some local -> S.Unique.make ~name local.tenant [field source.link;field target.link] in
  {left=source;right=target;pair}
let junction_unique j = j.pair
let reverse j = {left=j.right;right=j.left;pair=j.pair}
let many_to_many j ~limit ~pivot row =
  let source=j.left.parent and target=j.right.parent and join=j.left.child in
  let pivot_fields,pivot_type,pivot_wire=projection join "j" pivot in
  let fields,row_type,wire=projection target "t" row in
  build ~source ~target ~touched:[Model source;Model join;Model target]
    ~from:(A.table_sql join.table ^ " j JOIN " ^ A.table_sql target.table ^ " t ON " ^
           id_sql "t" target ^ "=" ^ qualified "j" (link_name j.right.link))
    ~where:(qualified "j" (link_name j.left.link) ^ "=" ^ id_sql "s" source ^ scope "j" join ^ scope "t" target)
    (Many limit) (fields@pivot_fields,Sql_type.pair row_type pivot_type,wire+pivot_wire)
let count (Edge e) = Edge {source=e.source;target=e.target;touched=e.touched;shape=Count;
  request=e.count_request;count_request=e.count_request;tag=e.tag}

type 's discriminator = {source_model:'s model;kind:Identifier.t;bound:int;discriminator:unit ref}
let discriminator ~source col =
  match Sql_type.Adapter.text_bound (A.column_scalar col) with
  | Some bound when A.column_table col=source.table && not (Sql_type.Adapter.nullable (A.column_scalar col)) ->
      {source_model=source;kind=A.column_name col;bound;discriminator=ref ()}
  | _ -> invalid_arg "polymorphic discriminator must be bounded text on the source model"
type ('s,'v) case = Case : {
  discriminator:'s discriminator; tag:string; declaration:unit ref;
  forward:('s,('d,'r) item option) t; inject:('d,'r) item -> 'v
} -> ('s,'v) case
let case discriminator ~tag reference row ~inject =
  ignore (Identifier.make tag);
  if String.length tag>discriminator.bound || reference.child.token!=discriminator.source_model.token
  then invalid_arg "polymorphic case does not belong to this discriminator";
  let forward=direct ~filter:("s",discriminator.kind,tag) ~source:reference.child ~target:reference.parent
    (link_name reference.link) (A.column_name (id_column reference.parent)) One row in
  Case {discriminator;tag;declaration=reference.declaration;forward;inject}
type ('s,'v) polymorphic = ('s,'v) case list
let polymorphic cases = match cases with
  | [] -> invalid_arg "polymorphic relationship requires a case"
  | Case first::_ ->
      if List.compare_length_with cases 8>0 then invalid_arg "polymorphic relationship exceeds eight cases";
      let tags=List.map (fun (Case c)->c.tag) cases in
      if List.length tags<>List.length (List.sort_uniq String.compare tags) ||
         List.exists (fun (Case c)->c.discriminator.discriminator!=first.discriminator.discriminator) cases
      then invalid_arg "polymorphic relationship requires 1..8 distinct cases on one discriminator";
      cases
let matching_children cases ~tag reference ~limit row =
  let kind=List.find_map (fun (Case c)->
    if c.tag=tag && c.declaration==reference.declaration then Some c.discriminator.kind else None) cases in
  match kind with
  | None -> invalid_arg "inverse relationship requires its registered tag and foreign key"
  | Some kind ->
      direct ~filter:("t",kind,tag) ~source:reference.parent ~target:reference.child
        (A.column_name (id_column reference.parent)) (link_name reference.link) (Many limit) row

let shape_items : type m r v. (m,r,v) shape -> (m,r) item list -> (v,Error.t) result = fun shape rows ->
  match shape,rows with
  | Count,[] -> Ok 0L
  | Count,[{value;_}] when value>=0L -> Ok value
  | Count,_ -> Error Error.Invalid_data
  | One,[] -> Ok None
  | One,[item] -> Ok (Some item)
  | One,_ -> Error Error.Invalid_data
  | Many n,items -> Ok {items=List.take n items;has_more=List.compare_length_with items n>0}

module Adapter = struct
  let soft_deleted_model model = model.soft_delete
  let table model = model.table
  let identity = id_column
  let layout model = Option.map (fun local -> local.layout) model.local
  let key_in_scope model database ~actor ~tenant key =
    key.owner == model.token && match key.origin with
    | None -> true
    | Some origin -> Option.equal (==) origin.database (Some database) &&
        origin.actor = actor && origin.tenant = tenant
  let scoped_key model database ~actor ~tenant raw =
    {owner=model.token;raw;origin=Some {route=model.token;database=Some database;actor;tenant}}
  type allowlist = {models:packed list;route:unit ref}
  let validate tenant models =
    if models=[] || List.compare_length_with models 16>0 then Error Error.Invalid_config else
    let tables = List.map (fun (Model m) -> m.table) models in
    if List.length (List.sort_uniq compare tables)<>List.length tables ||
       not (List.for_all (fun (Model m) -> Option.is_some m.local=tenant) models)
    then Error Error.Invalid_config else Ok {models;route=ref ()}
  let public_models = validate false
  let tenant_models models = Result.map (fun list -> list,
    List.filter_map (fun (Model m) -> Option.map (fun l -> l.layout) m.local) list.models) (validate true models)
  type 'a query = Read : ('p,'r,[`Zero | `One | `Many]) Caqti.Template.Request.t *
    'p * ('r list -> ('a,Error.t) result) -> 'a query
  let permits list model = List.exists (fun (Model declared) -> declared.token == model.token) list.models
  let prepare_read list ~database ~tenant ~actor (Edge edge) parents =
    if not (List.for_all (fun (Model m)->permits list m) edge.touched) || Option.is_some edge.source.local<>Option.is_some tenant
    then Error Error.Invalid_config else
    if List.compare_length_with parents maximum_parents>0 ||
       List.exists (fun k -> k.owner!=edge.source.token || match k.origin with
         | None -> false | Some o -> o.route!=list.route || not (Option.equal (==) o.database database) || o.tenant<>tenant || o.actor<>actor) parents then Error Error.Invalid_data else
    let ids = List.map id parents in
    if List.length (List.sort_uniq Int64.compare ids)<>List.length ids then Error Error.Invalid_data else
    if parents=[] then Ok None else
    let origin=Some {route=list.route;database;tenant;actor} in
    let finish rows =
      let groups=Hashtbl.create (List.length parents) in
      List.iter (fun k -> Hashtbl.add groups k.raw (ref (0,[]))) parents;
      let rec add = function
        | [] -> Ok ()
        | (parent,(target,value))::tl ->
            match Hashtbl.find_opt groups parent with
            | None -> Error Error.Invalid_data
            | Some group ->
                let count, prior = !group in
                if count>=limit edge.shape+1 || (match prior with x::_ -> x.key.raw>=target | [] -> false)
                then Error Error.Invalid_data else
                (group := (count+1,{key={owner=edge.target.token;raw=target;origin};value}::prior);add tl) in
      let rec collect acc = function
        | [] -> Ok (List.rev acc)
        | k::rest -> let _,items = !(Hashtbl.find groups k.raw) in
            Result.bind (shape_items edge.shape (List.rev items)) (fun v -> collect ((k,v)::acc) rest) in
      Result.bind (add rows) (fun () -> collect [] parents) in
    let encoded = "{" ^ String.concat "," (List.map Int64.to_string ids) ^ "}" in
    Ok (Some (Read (edge.request,(encoded,tenant,edge.tag),finish)))
  let ( let* ) = Result.bind
  let prepare_parents list ~database ~tenant ~actor (Parent_filter filter) values =
    if not (permits list filter.parent && permits list filter.child) then Error Error.Invalid_config else
    let* values = filter.bind tenant values in
    let finish rows =
      if List.compare_length_with rows filter.limit > 0 then Error Error.Invalid_data else
      let origin = Some {route=list.route;database;tenant;actor} in
      let rec read previous acc = function
        | [] -> Ok (List.rev acc)
        | (raw,value)::rest ->
            if Option.fold ~none:false ~some:(fun old -> raw <= old) previous then Error Error.Invalid_data else
            let item = {key={owner=filter.parent.token;raw;origin};value} in
            read (Some raw) (item::acc) rest in
      read None [] rows in
    Ok (Read (filter.request,values,finish))
  let prepare_parents_for_database list ~database = prepare_parents list ~database:(Some database)

  let prepare list = prepare_read list ~database:None
  let prepare_for_database list ~database = prepare_read list ~database:(Some database)
  let prepare_tags models ~database ~tenant ~actor cases keys =
    let rec collect acc = function
      | [] -> Ok (List.rev acc)
      | Case c::rest ->
          Result.bind (prepare_read models ~database ~tenant ~actor c.forward keys) (function
            | None -> collect acc rest
            | Some (Read (q,p,finish)) ->
                let project rows = Result.map (List.map (fun (key,item)->key,Option.map c.inject item)) (finish rows) in
                collect (Read (q,p,project)::acc) rest) in
    collect [] cases
  let prepare_cases models = prepare_tags models ~database:None
  let prepare_cases_for_database models ~database = prepare_tags models ~database:(Some database)
  let combine keys branches =
    let found=Hashtbl.create (List.length keys) in
    let rec merge = function
      | [] -> Ok ()
      | (_,None)::rest -> merge rest
      | (k,Some v)::rest -> if Hashtbl.mem found k.raw then Error Error.Invalid_data else
          (Hashtbl.add found k.raw v;merge rest) in
    let rec collect = function
      | [] -> Ok (List.map (fun k->k,Hashtbl.find_opt found k.raw) keys)
      | rows::rest -> Result.bind (merge rows) (fun ()->collect rest) in
    collect branches

end

module Change = struct
  type outcome = Changed of int | Already_at_value of int
  type key_params = int64 * string * int64 option
  type 'v args = int64 * string * int64 option * 'v * 'v
  type ('s,'t,'v) t = {
    source:'s model; target:'t model; layouts:S.Tenant_v1.t list option;
    lock:(key_params,int64,[`Zero | `One | `Many]) Caqti.Template.Request.t;
    state:('v args,(int * int * int),[`One]) Caqti.Template.Request.t;
    update:('v args,unit,[`Zero]) Caqti.Template.Request.t;
  }
  let protected_layouts source target through field =
    let models = Model source :: Model target :: through in
    let rec collect layouts seen = function
      | [] -> List.rev layouts
      | Model model :: rest ->
          match List.assoc_opt model.table seen with
          | Some token when token != model.token ->
              invalid_arg "a physical relation table requires a single model declaration"
          | Some _ -> collect layouts seen rest
          | None ->
              let layouts = match model.local with None -> layouts | Some local -> local.layout :: layouts in
              collect layouts ((model.table,model.token) :: seen) rest in
    let layouts = collect [] [] models in
    match target.local with
    | None -> None
    | Some local ->
        if not (S.Tenant_v1.permits_update local.layout field) then
          invalid_arg "field is outside the target update layout";
        Some layouts

  let build ~source ~target ~through ~root ~match_target ~joins ~join_keys field =
    let table = A.column_table field and name = A.column_name field in
    if table <> target.table || name = A.column_name (id_column target) ||
       name = A.soft_delete_column || List.mem (table,name) join_keys then
      invalid_arg "change field must belong to the target and preserve relationship keys";
    let layouts = protected_layouts source target through field in
    let scalar = A.column_scalar field in
    let codec = Sql_type.Adapter.caqti (Sql_type.scalar scalar) in
    let args = Q.concat [
      Q.lit "WITH args AS (SELECT "; Q.param 0; Q.lit "::bigint AS source,";
      Q.param 1; Q.lit "::bigint[] AS targets,"; Q.param 2; Q.lit "::bigint AS tenant"] in
    let cast = "::" ^ Sql_type.Adapter.ddl scalar in
    let args_values = Q.concat [args; Q.lit ","; Q.param 3; Q.lit (cast ^ " AS expected,");
      Q.param 4; Q.lit (cast ^ " AS replacement) ")] in
    let params = T.t3 T.int64 (T.redacted T.string) (T.option T.int64) in
    let value_params = T.t5 T.int64 (T.redacted T.string) (T.option T.int64) codec codec in
    let source_predicate = id_sql "s" source ^ "=args.source" ^ scope "s" source ^ joins in
    let target_predicate = id_sql "t" target ^ "=ANY(args.targets)" ^ scope "t" target in
    let from = " FROM args CROSS JOIN " ^ root ^ " JOIN " ^ A.table_sql target.table ^
      " t ON " ^ match_target ^ " WHERE " ^ source_predicate ^ " AND " ^ target_predicate in
    let request params row mult sql = Caqti.Template.Request.create Caqti.Template.Request.Dynamic
      (params,row,mult) (fun _ -> sql) in
    let share = match through with [] -> "s" | _ -> "s,j" in
    let lock = request params T.int64 Caqti.Template.Row_mult.zero_or_more
      (Q.concat [args; Q.lit (") SELECT " ^ Sql_type.Adapter.projection Sql_type.int64 (id_sql "t" target) ^
        from ^ " ORDER BY " ^ id_sql "t" target ^ " LIMIT 33 FOR SHARE OF " ^ share ^ " FOR UPDATE OF t")]) in
    let compare_value variable =
      let collate = match Sql_type.Adapter.text_bound scalar with
        | None -> "" | Some _ -> {| COLLATE pg_catalog."C"|} in
      qualified "t" name ^ collate ^ " IS NOT DISTINCT FROM args." ^ variable ^ collate in
    let state = request value_params (T.t3 T.int T.int T.int) Caqti.Template.Row_mult.one
      (Q.concat [args_values; Q.lit ("SELECT count(*),count(*) FILTER (WHERE " ^ compare_value "expected" ^
        "),count(*) FILTER (WHERE " ^ compare_value "replacement" ^ ")" ^ from)]) in
    let update = request value_params T.unit Caqti.Template.Row_mult.zero
      (Q.concat [args_values; Q.lit ("UPDATE " ^ A.table_sql target.table ^ " t SET " ^ quoted name ^
        "=args.replacement FROM args WHERE " ^ target_predicate ^ " AND " ^ compare_value "expected" ^
        " AND EXISTS (SELECT FROM " ^ root ^ " WHERE " ^ source_predicate ^ " AND " ^ match_target ^ ")")]) in
    {source;target;layouts;lock;state;update}

  let children reference field =
    let source = reference.parent and target = reference.child in
    let link = link_name reference.link in
    build ~source ~target ~through:[] ~root:(A.table_sql source.table ^ " s")
      ~match_target:(qualified "t" link ^ "=" ^ id_sql "s" source) ~joins:""
      ~join_keys:[target.table,link] field

  let related junction field =
    let source = junction.left.parent and target = junction.right.parent and pivot = junction.left.child in
    let left = link_name junction.left.link and right = link_name junction.right.link in
    build ~source ~target ~through:[Model pivot]
      ~root:(A.table_sql source.table ^ " s JOIN " ^ A.table_sql pivot.table ^ " j ON " ^ qualified "j" left ^ "=" ^ id_sql "s" source)
      ~match_target:(id_sql "t" target ^ "=" ^ qualified "j" right) ~joins:(scope "j" pivot)
      ~join_keys:[pivot.table,left;pivot.table,right] field
  module Adapter = struct
    type ('s,'t,'v) change = ('s,'t,'v) t
    type 'v plan = {
      requested:int64 list;
      lock:(key_params,int64,[`Zero | `One | `Many]) Caqti.Template.Request.t;
      keys:key_params;
      state:('v args,(int * int * int),[`One]) Caqti.Template.Request.t;
      update:('v args,unit,[`Zero]) Caqti.Template.Request.t;
      values:'v args;
    }
    let layouts change=change.layouts
    let prepare change ~database ~actor ~tenant ~source ~targets ~expected ~replacement =
      let authorized model key = Adapter.key_in_scope model database ~actor ~tenant key in
      if targets=[] || List.compare_length_with targets 32>0 || not (authorized change.source source) ||
         not (List.for_all (authorized change.target) targets) then Error Error.Invalid_data
      else if Option.is_some change.layouts<>Option.is_some tenant then Error Error.Invalid_config else
      let ids=List.map id targets in
      let requested=List.sort_uniq Int64.compare ids in
      if List.length requested<>List.length ids then Error Error.Invalid_data else
      let encoded="{" ^ String.concat "," (List.map Int64.to_string requested) ^ "}" in
      Ok {requested;lock=change.lock;keys=(source.raw,encoded,tenant);state=change.state;update=change.update;
          values=(source.raw,encoded,tenant,expected,replacement)}
  end
end
