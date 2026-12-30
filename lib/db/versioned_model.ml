module Q = Caqti.Template.Query
module T = Caqti.Template.Row_type
module A = Query.Adapter
module R = Relation.Adapter
let ( let* ) = Result.bind

type 'm revision = int64
type ('m,'v) snapshot = {
  model:unit ref; key:'m Relation.key; value:'v; incarnation:string; revision:int64;
  created_at:Db_time.t; updated_at:Db_time.t; deleted_at:Db_time.t option;
}
let key row = row.key
let value row = row.value
let revision row = row.revision
let revision_number n = n
let created_at row = row.created_at
let updated_at row = row.updated_at
let deleted_at row = row.deleted_at

module Fields = struct
  type column = Column : 'a Query.column -> column
  type 'a t = {columns:column list; row:'a Query.row; accepts:'a -> bool}

  let field column =
    {columns=[Column column];row=Query.field column;
     accepts=Sql_type.Adapter.accepts (A.column_scalar column)}

  let pair left right =
    {columns=left.columns @ right.columns;row=Query.pair left.row right.row;
     accepts=(fun (l,r) -> left.accepts l && right.accepts r)}
end

type visibility = Live | With_deleted | Only_deleted

type ('m,'v) change = Create of 'v | Replace of ('m,'v) snapshot * 'v | Delete of ('m,'v) snapshot
type ('m,'v) event = Created of ('m,'v) snapshot | Replaced of ('m,'v) snapshot * ('m,'v) snapshot | Deleted of ('m,'v) snapshot
type ('scope,'m,'v) hooks = {
  before:'scope -> ('m,'v) change -> (unit,Error.t) result;
  after:'scope -> ('m,'v) event -> (unit,Error.t) result;
}
let no_hooks = {before=(fun _ _ -> Ok ()); after=(fun _ _ -> Ok ())}

type 'v row = int64 * 'v * (string * int64 * int64 * int64 * int64 option)
type ('p,'v) request = ('p,'v row,[`Zero|`One|`Many]) Caqti.Template.Request.t
type filter = Filter : 'p Sql_type.t * 'p * int * (int -> Q.t) -> filter
type 'm read_scope = {owner:'m Relation.model;filter:filter}
type ('m,'r) projection = {source:'m Relation.model;columns:string;codec:'r Sql_type.t}
type lookup = {relation:string;id_expr:string;tenant_identifier:string option;soft_delete:bool}

let within_read_budget params leaves = leaves <= 61 && Sql_type.Adapter.width params <= 62
let scope owner ~params ~where values =
  let leaves,query = A.model_predicate ~table:(R.table owner) ~params where in
  if not (within_read_budget params leaves) then invalid_arg "model scope exceeds the read budget";
  {owner;filter=Filter (params,values,leaves,query)}

let project source row =
  let columns,codec,_ = A.relation_projection ~table:(R.table source)
    ~alias:(Identifier.make "t") ~rows:2 row in
  {source;columns=String.concat "," columns;codec}

let compose_filters (Filter (left,lv,ll,lf)) (Filter (right,rv,rl,rf)) =
  let width = Sql_type.Adapter.width left in
  Filter (Sql_type.pair left right,(lv,rv),ll+rl,
    fun offset -> Q.concat [Q.parens (lf offset);Q.lit " AND ";Q.parens (rf (offset+width))])

type ('m,'v) t = {
  model:'m Relation.model; identity:unit ref; accepts:'v -> bool;
  default_scope:'m read_scope option;
  lookup:lookup; columns:string; row:'v row T.t;
  read:visibility -> (int64 * int64 option,'v) request;
  lock:(int64 * int64 option,'v) request;
  create:(int64 option * 'v,'v) request;
  replace:(int64 * int64 option * string * int64 * 'v,'v) request;
  delete:(int64 * int64 option * string * int64,'v) request;
  receipt_equal:('v * 'v,bool,[`Zero|`One|`Many]) Caqti.Template.Request.t option;
  soft:((int64 * int64 option * string * int64,'v) request *
        (int64 * int64 option * string * int64,'v) request) option;
}

type write_column = {name:string; sql_type:string; text:bool; jsonb:bool}

let declare_fields ?default_scope model ~history ~(fields : _ Fields.t) =
  Option.iter (fun scope ->
    if scope.owner != model then invalid_arg "default scope belongs to another model") default_scope;
  let table = R.table model and id = R.identity model in
  let soft_delete = Schema.Model_v1.soft_delete history in
  if soft_delete <> R.soft_deleted_model model then invalid_arg "model and history must agree on soft deletion";
  if table <> Schema.Model_v1.table history || Schema.Model_v1.reserved (A.column_name id) then
    invalid_arg "versioned model requires identity and history on one table";
  if List.compare_length_with fields.columns 26 > 0 then
    invalid_arg "versioned model accepts at most 26 writable fields";
  let layout = R.layout model in
  let write_column (Fields.Column field) =
    let name = A.column_name field in
    if table <> A.column_table field || A.column_name id = name || Schema.Model_v1.reserved name then
      invalid_arg "versioned model requires distinct identity, metadata and business fields on one table";
    Option.iter (fun layout ->
      if not (Schema.Tenant_v1.permits_update layout field && Schema.Tenant_v1.permits_insert layout field)
      then invalid_arg "versioned field requires registered insert and update permission") layout;
    let scalar = A.column_scalar field in
    let sql_type = match Sql_type.Adapter.ddl scalar with
      | "TEXT" -> "pg_catalog.text"
      | "JSONB" -> "pg_catalog.jsonb"
      | built_in -> built_in in
    {name=Identifier.quoted name;sql_type;text=Option.is_some (Sql_type.Adapter.text_bound scalar);
     jsonb=Option.is_some (Sql_type.Adapter.jsonb_bound scalar)} in
  let business = List.map write_column fields.columns in
  let names = List.map (fun column -> column.name) business in
  if List.length (List.sort_uniq String.compare names) <> List.length names then
    invalid_arg "duplicate versioned model field";
  let tenant_column = Option.map (fun layout ->
    let name = Identifier.make (Schema.Tenant_v1.tenant_name layout) in
    if Schema.Model_v1.reserved name then invalid_arg "tenant column collides with model metadata";
    Identifier.quoted name) layout in
  let output, field_codec, wire = A.relation_projection ~table ~alias:(Identifier.make "t") ~rows:2 fields.row in
  let wire_bytes = Sql_type.Adapter.wire_bytes in
  let metadata_wire = 5 * wire_bytes Sql_type.int64 + wire_bytes (Sql_type.text ~max_bytes:36 ()) in
  if wire + metadata_wire > 1048576 / 2 then invalid_arg "versioned model result exceeds wire budget";
  let codec = Sql_type.Adapter.caqti field_codec in
  (* PostgreSQL can normalize JSONB spelling. Use one comparison for the
     submitted and returned records, with byte equality for text fields. *)
  let receipt_equal =
    if not (List.exists (fun field -> field.jsonb) business) then None else
      let side offset =
        let fields = List.mapi (fun i field ->
          let collation = if field.text then " COLLATE pg_catalog.\"C\"" else "" in
          Q.concat [Q.lit "CAST("; Q.param (offset+i); Q.lit (" AS " ^ field.sql_type ^ ")" ^ collation)])
          business in
        Q.parens (Q.concat ~sep:"," fields) in
      let comparison = Q.concat [Q.lit "SELECT ";side 0;Q.lit " IS NOT DISTINCT FROM ";side (List.length names)] in
      Some (Caqti.Template.Request.create Caqti.Template.Request.Direct
        (T.t2 codec codec,T.bool,Caqti.Template.Row_mult.zero_or_more) (fun _ -> comparison)) in
  let relation = A.table_sql table in
  let id_sql = "t." ^ Identifier.quoted (A.column_name id) in
  let marker = Identifier.quoted A.soft_delete_column in
  let deletion = "t." ^ marker in
  let live = if soft_delete then " AND " ^ deletion ^ " IS NULL" else "" in
  let tombstone = " AND " ^ deletion ^ " IS NOT NULL" in
  let projection = String.concat "," ([Sql_type.Adapter.projection Sql_type.int64 id_sql] @ output @ [
    "left(t.fw_incarnation,37)"; "t.fw_revision"; "t.fw_created_ms"; "t.fw_updated_ms";
    (if soft_delete then deletion else "NULL::bigint")]) in
  let row = T.t3 T.int64 codec (T.t5 (T.redacted T.string) T.int64 T.int64 T.int64 (T.option T.int64)) in
  let request params fragments = Caqti.Template.Request.create Caqti.Template.Request.Dynamic
    (params,row,Caqti.Template.Row_mult.zero_or_more) (fun _ -> Q.concat fragments) in
  let optional_tenant = T.option T.int64 in
  let scope = match tenant_column with None -> "args.tenant IS NULL" | Some c -> "t." ^ c ^ "=args.tenant" in
  let keys = [Q.lit "WITH args AS (SELECT "; Q.param 0; Q.lit "::bigint AS id,"; Q.param 1; Q.lit "::bigint AS tenant"] in
  let predicate = id_sql ^ "=args.id AND " ^ scope in
  let snapshot_predicate = predicate ^ " AND t.fw_incarnation COLLATE pg_catalog.\"C\"=args.incarnation AND t.fw_revision=args.revision" in
  let previous = keys @ [Q.lit ","; Q.param 2; Q.lit "::text AS incarnation,"; Q.param 3; Q.lit "::bigint AS revision"] in
  let select visibility lock =
    request (T.t2 T.int64 optional_tenant) (keys @ [Q.lit (") SELECT " ^ projection ^ " FROM " ^ relation ^
      " t CROSS JOIN args WHERE " ^ predicate ^ visibility ^ " LIMIT 2" ^ lock)]) in
  let active = select live "" and any = select "" "" in
  let deleted = select (if soft_delete then tombstone else " AND false") "" in
  let read = function Live -> active | With_deleted -> any | Only_deleted -> deleted in
  let slot i = "fw_value_" ^ string_of_int i in
  let bind_values offset = List.mapi (fun i field -> Q.concat [
    Q.lit ","; Q.param (offset+i); Q.lit ("::" ^ field.sql_type ^ " AS " ^ slot i)]) business in
  let values = List.mapi (fun i _ -> "args." ^ slot i) business in
  let columns, inputs, guard = match tenant_column with
    | None -> names,values,"args.tenant IS NULL"
    | Some c -> c::names,"args.tenant"::values,"args.tenant IS NOT NULL" in
  let create = request (T.t2 optional_tenant codec)
    ([Q.lit "WITH args AS (SELECT "; Q.param 0; Q.lit "::bigint AS tenant"] @ bind_values 1 @
      [Q.lit (") INSERT INTO " ^ relation ^ " AS t (" ^ String.concat "," columns ^ ") SELECT " ^
         String.concat "," inputs ^ " FROM args WHERE " ^ guard ^ " RETURNING " ^ projection)]) in
  let opaque = T.redacted T.string in
  let assignments = List.map2 (fun name value -> name ^ "=" ^ value) names values in
  let replace = request (T.t5 T.int64 optional_tenant opaque T.int64 codec)
    (previous @ bind_values 4 @ [Q.lit (") UPDATE " ^ relation ^ " AS t SET " ^
      String.concat "," assignments ^ " FROM args WHERE " ^ snapshot_predicate ^ live ^ " RETURNING " ^ projection)]) in
  let delete = request (T.t4 T.int64 optional_tenant opaque T.int64)
    (previous @ [Q.lit (") DELETE FROM " ^ relation ^ " AS t USING args WHERE " ^ snapshot_predicate ^
      " RETURNING " ^ projection)]) in
  let soft = if not soft_delete then None else
    let mark value state = request (T.t4 T.int64 optional_tenant opaque T.int64)
      (previous @ [Q.lit (") UPDATE " ^ relation ^ " AS t SET " ^ marker ^ "=" ^ value ^
        " FROM args WHERE " ^ snapshot_predicate ^ state ^ " RETURNING " ^ projection)]) in
    Some (mark "greatest(t.fw_updated_ms,floor(extract(epoch FROM pg_catalog.clock_timestamp()) * 1000)::bigint)" live,
          mark "NULL" tombstone) in
  let lookup = {relation;id_expr=id_sql;tenant_identifier=tenant_column;soft_delete} in
  {model;identity=ref ();accepts=fields.accepts;default_scope;lookup;columns=projection;row;
   read;lock=select "" " FOR UPDATE OF t";create;replace;delete;receipt_equal;soft}

let declare ?default_scope model ~history ~field =
  declare_fields ?default_scope model ~history ~fields:(Fields.field field)

module Adapter = struct
  type io = {rows:'p 'r. ('p,'r,[`Zero|`One|`Many]) Caqti.Template.Request.t -> 'p -> ('r list,Error.t) result}
  type scope = {database:A.page_scope;actor:int64 option;tenant:int64 option}
  let scope ~database ~actor ~tenant = {database;actor;tenant}
  let layout d = R.layout d.model
  let valid_uuid text =
    String.length text=36 && String.to_seqi text |> Seq.for_all (fun (i,c) ->
      match i with 8|13|18|23 -> c='-' | _ -> match c with '0'..'9'|'a'..'f' -> true | _ -> false)
  let decode_snapshot scope d = function
    | [] -> Ok None
    | [id,value,(incarnation,revision,created,updated,deleted)] when revision>0L && valid_uuid incarnation && created<=updated ->
        let* created_at = Db_time.of_epoch_ms created in
        let* updated_at = Db_time.of_epoch_ms updated in
        let* deleted_at = match deleted with
          | None -> Ok None
          | Some stamp when created<=stamp && stamp<=updated -> Result.map Option.some (Db_time.of_epoch_ms stamp)
          | Some _ -> Error Error.Invalid_data in
        let key = R.scoped_key d.model scope.database ~actor:scope.actor ~tenant:scope.tenant id in
        Ok (Some {key;model=d.identity;value;incarnation;revision;created_at;updated_at;deleted_at})
    | _ -> Error Error.Invalid_data
  let read_rows io scope d query params =
    let* rows = io.rows query params in
    decode_snapshot scope d rows

  let filter d explicit =
    match explicit with
    | Some given when given.owner != d.model -> Error Error.Invalid_data
    | _ ->
        let result = match d.default_scope,explicit with
          | None,None -> Filter (Sql_type.unit,(),0,fun _ -> Q.lit "TRUE")
          | Some scope,None | None,Some scope -> scope.filter
          | Some base,Some extra -> compose_filters base.filter extra.filter in
        let Filter (params,_,leaves,_) = result in
        if not (within_read_budget params leaves) then Error Error.Invalid_config
        else Ok result

  let read_projection io scope (lookup : lookup) visibility columns row key (Filter (params,values,_,where)) =
    let tenant = match lookup.tenant_identifier with
      | None -> [Q.param 1;Q.lit "::pg_catalog.int8 IS NULL"]
      | Some col -> [Q.lit ("t." ^ col ^ "=");Q.param 1] in
    let visibility = match visibility,lookup.soft_delete with
      | Live,true -> " AND t.fw_deleted_ms IS NULL"
      | Only_deleted,true -> " AND t.fw_deleted_ms IS NOT NULL"
      | Only_deleted,false -> " AND FALSE"
      | Live,false | With_deleted,_ -> "" in
    let input = T.t3 T.int64 (T.option T.int64) (Sql_type.Adapter.caqti params) in
    let request = Caqti.Template.Request.create Caqti.Template.Request.Dynamic
      (input,row,Caqti.Template.Row_mult.zero_or_more) (fun _ -> Q.concat (
      [Q.lit ("SELECT " ^ columns ^ " FROM " ^ lookup.relation ^ " t WHERE " ^ lookup.id_expr ^ "=");
       Q.param 0;Q.lit " AND "] @ tenant @ [Q.lit (visibility ^ " AND ");Q.parens (where 2);Q.lit " LIMIT 2"])) in
    io.rows request (Relation.id key,scope.tenant,values)

  let eligible d scope key =
    R.key_in_scope d.model scope.database ~actor:scope.actor ~tenant:scope.tenant key
  let find_unfiltered io scope d visibility key =
    if not (eligible d scope key) then Error Error.Invalid_data
    else read_rows io scope d (d.read visibility) (Relation.id key,scope.tenant)

  let find ?scope:extra io scope d visibility key =
    match d.default_scope,extra with
      | None,None -> find_unfiltered io scope d visibility key
      | _ when not (eligible d scope key) -> Error Error.Invalid_data
      | _ ->
          let* where = filter d extra in
          let* rows = read_projection io scope d.lookup visibility d.columns d.row key where in
          decode_snapshot scope d rows

  let find_projected ?scope:extra io scope d projection key =
    if projection.source != d.model || not (eligible d scope key) then Error Error.Invalid_data else
    let* where = filter d extra in
    let row = Sql_type.Adapter.caqti projection.codec in
    let* rows = read_projection io scope d.lookup Live projection.columns row key where in
    match rows with [] -> Ok None | [row] -> Ok (Some row) | _ -> Error Error.Invalid_data
  let same (a:(_,_) snapshot) (b:(_,_) snapshot) = a.model == b.model && Relation.id a.key = Relation.id b.key &&
    a.incarnation = b.incarnation && a.revision=b.revision && a.value=b.value &&
    Db_time.compare a.created_at b.created_at=0 && Db_time.compare a.updated_at b.updated_at=0 &&
    a.deleted_at = b.deleted_at
  let one = function Some x -> Ok x | None -> Error Error.Conflict
  let lock io scope d (old : (_,_) snapshot) =
    if d.identity != old.model || not (eligible d scope old.key) then Error Error.Invalid_data else
    let* row = read_rows io scope d d.lock (Relation.id old.key,scope.tenant) in
    match row with None -> Error Error.Not_found | Some r when same old r -> Ok () | Some _ -> Error Error.Conflict
  let params scope old = Relation.id old.key,scope.tenant,old.incarnation,old.revision
  let transitioned old row =
    Relation.id row.key=Relation.id old.key && row.incarnation=old.incarnation &&
    old.revision < Int64.max_int && row.revision=Int64.succ old.revision &&
    Db_time.compare row.created_at old.created_at=0 && Db_time.compare row.updated_at old.updated_at>=0
  (* JSONB can rewrite the input spelling in RETURNING. Keep the SQL
     comparison local to the submitted and returned business fields. *)
  let receipt_value io d actual expected =
    if actual=expected then Ok true else
    match d.receipt_equal with
    | None -> Ok false
    | Some request ->
        let* rows = io.rows request (actual,expected) in
        match rows with [equal] -> Ok equal | _ -> Error Error.Invalid_data
  let confirm io scope d row expected =
    let* final = find_unfiltered io scope d With_deleted row.key in
    match expected,final with
    | false,None -> Ok ()
    | true,Some actual when same row actual -> Ok ()
    | _ -> Error Error.Conflict
  let write_marker io scope d old request ~deleted =
    if old.revision = Int64.max_int then Error Error.Conflict else
    let* result = read_rows io scope d request (params scope old) in
    let* row = one result in
    if transitioned old row && row.value=old.value && Option.is_some row.deleted_at=deleted then Ok row
    else Error Error.Conflict
  let remove io scope d old =
    let* result = read_rows io scope d d.delete (params scope old) in
    let* row = one result in
    if same row old then Ok row else Error Error.Conflict
  let mutate_once io scope d hooks context change =
    let* () = match change with
      | Create value | Replace (_,value) when not (d.accepts value) -> Error Error.Invalid_data
      | Create _ | Replace _ | Delete _ -> Ok () in
    let* () = match change with
      | Create _ -> Ok ()
      | Replace (old,_) | Delete old ->
          let* () = lock io scope d old in
          if Option.is_some old.deleted_at then Error Error.Conflict else Ok () in
    let* () = hooks.before context change in
    let* event = match change with
      | Create value ->
          let* result = read_rows io scope d d.create (scope.tenant,value) in
          let* row = one result in
          if row.revision<>1L || row.deleted_at<>None || Db_time.compare row.updated_at row.created_at<>0 then
            Error Error.Conflict else
          let* agrees = receipt_value io d row.value value in
          if agrees then Ok (Created row) else Error Error.Conflict
      | Replace (old,value) ->
          if old.revision=Int64.max_int then Error Error.Conflict else
          let* result = read_rows io scope d d.replace (Relation.id old.key,scope.tenant,old.incarnation,old.revision,value) in
          let* row = one result in
          if not (transitioned old row) || row.deleted_at<>None then Error Error.Conflict else
          let* agrees = receipt_value io d row.value value in
          if agrees then Ok (Replaced (old,row)) else Error Error.Conflict
      | Delete old ->
          let* row = match d.soft with
            | None -> remove io scope d old
            | Some (mark,_) -> write_marker io scope d old mark ~deleted:true in
          Ok (Deleted row) in
    let* () = hooks.after context event in
    let row, present = match event with
      | Created r | Replaced (_,r) -> r,true
      | Deleted r -> r,Option.is_some d.soft in
    let* () = confirm io scope d row present in
    Ok event

  type activity = Running | Rejected | Closed
  let activity : activity Atomic.t Eio.Fiber.key = Eio.Fiber.create_key ()
  let guard callback =
    match Eio.Fiber.get activity with
    | Some outer when Atomic.get outer <> Closed ->
        ignore (Atomic.compare_and_set outer Running Rejected);
        Error Error.Concurrent_use
    | _ ->
        let current=Atomic.make Running in
        Eio.Fiber.with_binding activity current (fun () ->
          match callback current with
          | result ->
              let previous=Atomic.exchange current Closed in
              (match result,previous with Ok _,Rejected -> Error Error.Rollback_only | _ -> result)
          | exception exn -> Atomic.set current Closed; raise exn)
  let mutate io scope declaration hooks context change = guard (fun current ->
    let checked hook ctx input =
      let* ()=hook ctx input in
      if Atomic.get current=Rejected then Error Error.Rollback_only else Ok () in
    let guarded={before=checked hooks.before;after=checked hooks.after} in
    mutate_once io scope declaration guarded context change)
  let restore io scope d old = guard (fun _ ->
    match d.soft with
    | None -> Error Error.Invalid_config
    | Some (_,unmark) ->
        let* () = lock io scope d old in
        if old.deleted_at=None then Error Error.Conflict else
        let* row = write_marker io scope d old unmark ~deleted:false in
        let* () = confirm io scope d row true in
        Ok row)
  let force_delete io scope d old = guard (fun _ ->
    if Option.is_none d.soft then Error Error.Invalid_config else
    let* () = lock io scope d old in
    let* row = remove io scope d old in
    confirm io scope d row false)
end
