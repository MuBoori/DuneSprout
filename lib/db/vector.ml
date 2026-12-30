module Q = Caqti.Template.Query
module T = Caqti.Template.Row_type
module R = Caqti.Template.Request
module M = Caqti.Template.Row_mult
module A = Query.Adapter

type metric = L2 | Cosine
type mode = Exact | Hnsw
type column = {table : Query.table; key : Identifier.t; name : Identifier.t; dimensions : int}
type value = {dimensions : int; wire : string; squared_norm : float; cutoff : (metric * float) option}
type search = {column : column; metric : metric; mode : mode; limit : int}
type hit = {key : int64; distance : float}
type approval = Approved

let version = "0.8.7"
let source_sha384 = "14abdc52ef6e3847b094485b33013d948762f6bba55913ca626d4aebc2e8ae724b5bbefcea999ead46b9fcd733c02074"
let approve ~version:expected ~source_sha384:digest =
  if expected = version && digest = source_sha384 then Ok Approved else Error Error.Invalid_config

let column ~key ~name ~dimensions =
  let id = A.key_column key and name = Identifier.make name in
  if dimensions < 1 || dimensions > 1024 || name = A.column_name id ||
     Sql_type.Adapter.descriptor (A.column_scalar id) <> Sql_type.Adapter.descriptor Sql_type.int64
  then invalid_arg "invalid vector column declaration";
  {table=A.column_table id; key=A.column_name id; name; dimensions}

let input (column : column) values =
  if Array.length values <> column.dimensions then Error Error.Invalid_data else
  let wire = Buffer.create (column.dimensions * 12) and norm = ref 0. in
  Buffer.add_char wire '[';
  let valid = Array.for_all Fun.id (Array.mapi (fun i value ->
    if not (Float.is_finite value) || Float.abs value > 1e6 then false else begin
      let single = Int32.float_of_bits (Int32.bits_of_float value) in
      norm := !norm +. single *. single;
      if i <> 0 then Buffer.add_char wire ',';
      Printf.bprintf wire "%.9g" single;
      true
    end) values) in
  Buffer.add_char wire ']';
  if valid && !norm <= 1e12 then Ok {dimensions=column.dimensions;wire=Buffer.contents wire;squared_norm= !norm;cutoff=None}
  else Error Error.Invalid_data

let within_distance metric ~max_distance value =
  let maximum = match metric with L2 -> 2e6 | Cosine -> 2. in
  if not (Float.is_finite max_distance) || max_distance < 0. || max_distance > maximum then
    Error Error.Invalid_data
  else match value.cutoff with
    | Some (previous, _) when previous <> metric -> Error Error.Invalid_data
    | Some (_, limit) -> Ok {value with cutoff=Some (metric, min limit max_distance)}
    | None -> Ok {value with cutoff=Some (metric, max_distance)}

let nearest column ~metric ~mode ~limit =
  if limit < 1 || limit > 100 then invalid_arg "vector distance result limit must be 1..100";
  {column;metric;mode;limit}

module Adapter = struct
  let version = version
  let table c = c.table
  let name c = c.name
  let dimensions (c:column) = c.dimensions
  let search_column plan = plan.column
  let operator_class = function L2 -> "vector_l2_ops" | Cosine -> "vector_cosine_ops"
  let qualify id = "v." ^ Identifier.quoted id
  let accepts plan (value:value) =
    Option.fold ~none:true ~some:(fun (metric,_) -> metric=plan.metric) value.cutoff &&
    value.dimensions = plan.column.dimensions && (plan.metric = L2 || value.squared_norm >= 1e-12)

  (* This guard runs before preparing a statement that refers to a native
     extension object. The administrator separately approves the binary. *)
  let check = R.create R.Direct
    (T.t6 T.string T.string T.string T.int T.string (T.option T.string),T.bool,M.one) (fun _ -> Q.concat [
    Q.lit "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_extension e ";
    Q.lit {|JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace AND n.nspname='fw_vector'
      JOIN pg_catalog.pg_type t ON t.typnamespace=n.oid AND t.typname='vector'
      JOIN pg_catalog.pg_class c ON c.oid=pg_catalog.to_regclass(|}; Q.param 0;
    Q.lit {|) AND c.relkind='r'
      JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid AND a.attname=|}; Q.param 1;
    Q.lit {| AND a.attnum>0 AND NOT a.attisdropped AND a.attnotnull AND a.atttypid=t.oid
      JOIN pg_catalog.pg_attribute k ON k.attrelid=c.oid AND k.attname=|}; Q.param 2;
    Q.lit {| AND k.attnum>0 AND NOT k.attisdropped AND k.attnotnull AND k.atttypid='pg_catalog.int8'::regtype
      WHERE a.atttypmod=|}; Q.param 3; Q.lit " AND e.extname='vector' AND e.extversion="; Q.param 4;
    Q.lit {| AND EXISTS (
      SELECT FROM pg_catalog.pg_index i
      JOIN pg_catalog.pg_class idx ON idx.oid=i.indexrelid
      JOIN pg_catalog.pg_am am ON am.oid=idx.relam AND am.amname='btree'
      JOIN pg_catalog.pg_opclass ops ON ops.opcmethod=am.oid AND ops.opcname='int8_ops'
        AND ops.opcnamespace='pg_catalog'::regnamespace
      LEFT JOIN pg_catalog.pg_attribute tenant ON tenant.attrelid=c.oid AND tenant.attname=|}; Q.param 5;
    Q.lit {| AND tenant.attnum>0 AND NOT tenant.attisdropped AND tenant.attnotnull
        AND tenant.atttypid='pg_catalog.int8'::regtype
      WHERE i.indrelid=c.oid AND i.indisunique AND i.indisvalid AND i.indisready
        AND i.indislive AND i.indimmediate AND i.indpred IS NULL AND i.indexprs IS NULL
        AND i.indclass[0]=ops.oid
        AND ((i.indnkeyatts=1 AND i.indkey[0]=k.attnum)
          OR (i.indnkeyatts=2 AND i.indclass[1]=ops.oid AND tenant.attnum<>k.attnum AND
            ((i.indkey[0]=tenant.attnum AND i.indkey[1]=k.attnum) OR
             (i.indkey[1]=tenant.attnum AND i.indkey[0]=k.attnum)))))
      AND SESSION_USER=CURRENT_USER
      AND NOT pg_catalog.pg_has_role(CURRENT_USER,e.extowner,'USAGE')
      AND NOT pg_catalog.pg_has_role(CURRENT_USER,n.nspowner,'USAGE')
      AND pg_catalog.has_schema_privilege(CURRENT_USER,n.oid,'USAGE')
      AND NOT pg_catalog.has_schema_privilege(CURRENT_USER,n.oid,'CREATE')
      AND EXISTS (SELECT FROM pg_catalog.pg_depend d WHERE d.classid='pg_catalog.pg_type'::regclass
        AND d.objid=t.oid AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.refobjid=e.oid AND d.deptype='e')
      AND 2=(SELECT count(*) FROM pg_catalog.pg_operator o JOIN pg_catalog.pg_depend d
        ON d.classid='pg_catalog.pg_operator'::regclass AND d.objid=o.oid
        AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.refobjid=e.oid AND d.deptype='e'
        WHERE o.oprnamespace=n.oid AND o.oprleft=t.oid AND o.oprright=t.oid
          AND o.oprresult='pg_catalog.float8'::regtype AND o.oprname IN ('<->','<=>'))
      AND EXISTS (SELECT FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_depend d
        ON d.classid='pg_catalog.pg_proc'::regclass AND d.objid=p.oid
        AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.refobjid=e.oid AND d.deptype='e'
        WHERE p.pronamespace=n.oid AND p.proname='vector_norm' AND p.pronargs=1 AND p.proargtypes[0]=t.oid
          AND p.prorettype='pg_catalog.float8'::regtype))|}])

  let pin_table (col : column) =
    R.create R.Dynamic (T.unit,T.int64,M.zero_or_more) (fun _ ->
      Q.lit ("SELECT " ^ Identifier.quoted col.key ^ " FROM ONLY " ^ A.table_sql col.table ^ " LIMIT 0"))

  let evidence (Approved : approval) col ~tenant =
    check,(A.table_sql col.table,Identifier.name col.name,Identifier.name col.key,col.dimensions,version,
      Option.map Identifier.name tenant)

  let request plan ~tenant (value:value) =
    let col = plan.column in
    let embedding = qualify col.name and key = qualify col.key in
    let distance =
      let op = match plan.metric with L2 -> "<->" | Cosine -> "<=>" in
      Q.concat [Q.lit (embedding ^ " OPERATOR(fw_vector." ^ op ^ ") CAST(");
        Q.param 0; Q.lit " AS fw_vector.vector)"] in
    let norm = "fw_vector.vector_norm(" ^ embedding ^ ")" in
    let filtered = norm ^ " <= 1000000" ^
      (match plan.metric with L2 -> "" | Cosine -> " AND " ^ norm ^ " >= 0.000001") in
    let tenant_filter, tenant_value = match tenant with
      | None -> Q.concat [Q.param 1; Q.lit "::pg_catalog.int8 IS NULL"], None
      | Some (tenant_column, value) ->
          Q.concat [Q.lit (qualify tenant_column ^ "="); Q.param 1], Some value in
    let order = match plan.mode with
      | Exact -> Q.concat [Q.lit "((";distance;Q.lit ") + 0::pg_catalog.float8), ";Q.lit key]
      | Hnsw -> distance in
    let radius = match value.cutoff with
      | None -> Q.concat [Q.param 2; Q.lit "::pg_catalog.float8 IS NULL"]
      | Some _ -> Q.concat [Q.lit "("; distance; Q.lit ") OPERATOR(pg_catalog.<=) ";
          Q.param 2; Q.lit "::pg_catalog.float8"] in
    let query = Q.concat [
      Q.lit ("SELECT " ^ key ^ ", "); distance;
      Q.lit (" FROM ONLY " ^ A.table_sql col.table ^ " v WHERE " ^ filtered ^ " AND ");
      tenant_filter; Q.lit " AND "; radius; Q.lit " ORDER BY "; order; Q.lit (" LIMIT " ^ string_of_int plan.limit)] in
    let row = T.t2 T.int64 T.float in
    R.create R.Dynamic (T.t3 (T.redacted T.string) (T.option T.int64) (T.option T.float),row,M.zero_or_more) (fun _ -> query),
      (value.wire,tenant_value,Option.map snd value.cutoff)

  let results plan value rows =
    let keys = List.map fst rows in
    let in_range (_,distance) = Float.is_finite distance && distance >= 0. &&
      (plan.metric = L2 || distance <= 2.) &&
      Option.fold ~none:true ~some:(fun (_,limit) -> distance <= limit) value.cutoff in
    if List.length keys <= plan.limit && List.length (List.sort_uniq Int64.compare keys) = List.length keys &&
       List.for_all in_range rows then Ok (List.map (fun (key,distance) -> {key;distance}) rows)
    else Error Error.Invalid_data
end
