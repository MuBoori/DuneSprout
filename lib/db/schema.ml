module A = Query.Adapter
module S = Sql_type.Adapter

type column = {name : Identifier.t; definition : string; primary : bool; owner_table : Query.table option}
type action = string

let identity ?owner_table name =
  {name; definition = "BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY"; primary = true; owner_table}
let id name = identity (Identifier.make name)

let scalar_column ?owner_table ?(unique = false) ?default name scalar =
  let nullability = if S.nullable scalar then "" else " NOT NULL" in
  let bound = match S.jsonb_bound scalar, S.text_bound scalar with
    | Some limit, _ -> Printf.sprintf " CHECK (pg_catalog.octet_length(CAST(%s AS TEXT)) <= %d)"
        (Identifier.quoted name) limit
    | _, Some limit -> Printf.sprintf " CHECK (octet_length(%s) <= %d)" (Identifier.quoted name) limit
    | None, None when S.is_time scalar ->
        Printf.sprintf " CHECK (%s BETWEEN 0 AND %Ld)" (Identifier.quoted name) S.maximum_epoch_ms
    | None, None -> "" in
  let ddl, membership = match S.enum_literals scalar with
    | None -> S.ddl scalar, ""
    | Some labels -> "TEXT COLLATE pg_catalog.\"C\"", " CHECK (" ^ Identifier.quoted name ^
        " IN (" ^ String.concat ", " labels ^ "))" in
  let default = match default with Some literal -> " DEFAULT " ^ literal | None -> "" in
  {name; primary = false; owner_table;
   definition = ddl ^ nullability ^ default ^ (if unique then " UNIQUE" else "") ^ bound ^ membership}

let column ?unique name scalar =
  if S.is_time scalar then invalid_arg "time requires a table-owned column";
  scalar_column ?unique (Identifier.make name) scalar

let owned_column ?unique ?default column =
  scalar_column ~owner_table:(A.column_table column) ?unique ?default
    (A.column_name column) (A.column_scalar column)
let key_column key =
  let column = A.key_column key in
  if A.is_identity key then identity ~owner_table:(A.column_table column) (A.column_name column)
  else owned_column ~unique:true column

let require_scalar column scalar =
  if S.descriptor (A.column_scalar column) <> S.descriptor scalar then
    invalid_arg "unexpected column scalar descriptor"
let quoted_column column = Identifier.quoted (A.column_name column)

module Default = struct
  let literal field value =
    Option.value ~default:"NULL" (S.schema_literal (A.column_scalar field) value)

  let column ?unique field value = owned_column ?unique ~default:(literal field value) field
  let incarnation column =
    require_scalar column (Sql_type.text ~max_bytes:36 ());
    owned_column ~default:"pg_catalog.gen_random_uuid()::pg_catalog.text" column
  let alter field clause = "ALTER TABLE " ^ A.table_sql (A.column_table field) ^
    " ALTER COLUMN " ^ quoted_column field ^ clause
  let set field value = alter field (" SET DEFAULT " ^ literal field value)
  let drop field = alter field " DROP DEFAULT"
end

module Check = struct
  type comparison = Eq | Ne | Lt | Le | Gt | Ge
  type expression = { table : Query.table; sql : string; leaves : int }
  type t = { name : Identifier.t; predicate : expression }

  let operator = function Eq -> " = " | Ne -> " <> " | Lt -> " < " | Le -> " <= " | Gt -> " > " | Ge -> " >= "
  let leaf field suffix = {table = A.column_table field; sql = quoted_column field ^ suffix; leaves = 1}
  let value field comparison literal =
    match S.schema_literal (A.column_scalar field) literal with
    | None -> invalid_arg "use an explicit NULL test in a CHECK"
    | Some sql -> leaf field (operator comparison ^ sql)
  let columns left comparison right =
    if A.column_table left <> A.column_table right then invalid_arg "CHECK spans tables";
    require_scalar right (A.column_scalar left);
    leaf left (operator comparison ^ quoted_column right)
  let is_null field = leaf field " IS NULL"
  let is_not_null field = leaf field " IS NOT NULL"
  let combine op left right =
    if left.table <> right.table then invalid_arg "CHECK spans tables";
    let leaves = left.leaves + right.leaves in
    if leaves > 64 || String.length left.sql + String.length right.sql + String.length op + 2 > 1_048_576
    then invalid_arg "CHECK exceeds the expression budget";
    {table = left.table; sql = "(" ^ left.sql ^ op ^ right.sql ^ ")"; leaves}
  let and_ = combine " AND "
  let or_ = combine " OR "
  let make ~name predicate = {name = Identifier.make name; predicate}
  let alter c clause = "ALTER TABLE " ^ A.table_sql c.predicate.table ^ clause ^ Identifier.quoted c.name
  let add ?(validation = `Immediately) c =
    let suffix = match validation with `Immediately -> "" | `After_backfill -> " NOT VALID" in
    alter c " ADD CONSTRAINT " ^ " CHECK (" ^ c.predicate.sql ^ ")" ^ suffix
  let validate c = alter c " VALIDATE CONSTRAINT "
  let drop c = alter c " DROP CONSTRAINT " ^ " RESTRICT"
end

let references_clause parent =
  let target = A.key_column parent in
  require_scalar target Sql_type.int64;
  " REFERENCES " ^ A.table_sql (A.column_table target)
    ^ " (" ^ Identifier.quoted (A.column_name target) ^ ")"

let foreign_key scalar child parent =
  require_scalar child scalar;
  let column = owned_column child in
  {column with definition = column.definition ^ references_clause parent ^ " ON DELETE RESTRICT ON UPDATE RESTRICT NOT DEFERRABLE"}

let distinct names = List.length names = List.length (List.sort_uniq String.compare names)
let describe_column column = A.column_name column, S.descriptor (A.column_scalar column)
let quoted_columns columns = String.concat ", " (List.map Identifier.quoted columns)

module Unique = struct
  type field = Field : 'a Query.column -> field
  type t = {table : Query.table; name : Identifier.t; columns : (Identifier.t * S.descriptor) list;
    nulls : [ `Distinct | `Not_distinct ]}

  let make ?(nulls = `Distinct) ~name first rest =
    if List.compare_length_with rest 31 > 0 then invalid_arg "unique constraint exceeds 32 columns";
    let table = A.column_table first in
    let describe (Field column) =
      if A.column_table column <> table then invalid_arg "unique constraint spans tables";
      describe_column column in
    let columns = describe_column first :: List.map describe rest in
    if not (distinct (List.map (fun (name, _) -> Identifier.name name) columns)) then invalid_arg "duplicate unique column";
    {table; name = Identifier.make name; columns; nulls}

  let add key =
    let nulls = match key.nulls with `Distinct -> "DISTINCT" | `Not_distinct -> "NOT DISTINCT" in
    "ALTER TABLE " ^ A.table_sql key.table ^ " ADD CONSTRAINT " ^ Identifier.quoted key.name ^
    " UNIQUE NULLS " ^ nulls ^ " (" ^ quoted_columns (List.map fst key.columns) ^ ")"
  let drop key =
    "ALTER TABLE " ^ A.table_sql key.table ^ " DROP CONSTRAINT " ^ Identifier.quoted key.name ^ " RESTRICT"
end

module Foreign_key = struct
  type timing = Not_deferrable | Initially_immediate | Initially_deferred
  let timing_sql = function
    | Not_deferrable -> " NOT DEFERRABLE"
    | Initially_immediate -> " DEFERRABLE INITIALLY IMMEDIATE"
    | Initially_deferred -> " DEFERRABLE INITIALLY DEFERRED"

  type referential_action = Restrict | No_action | Cascade | Set_null | Set_default
  let action_sql = function
    | Restrict -> "RESTRICT" | No_action -> "NO ACTION" | Cascade -> "CASCADE"
    | Set_null -> "SET NULL" | Set_default -> "SET DEFAULT"

  type t = {
    table : Query.table; name : Identifier.t; definition : string; nullable_children : bool;
    on_delete : referential_action; on_update : referential_action;
  }
  let declare ~table ~name ~definition ~nullable_children =
    {table; name = Identifier.make name; definition; nullable_children; on_delete = Restrict; on_update = Restrict}
  let with_actions ~on_delete ~on_update fk =
    if (on_delete = Set_null || on_update = Set_null) && not fk.nullable_children then
      invalid_arg "SET NULL requires every child column of the foreign key to be nullable";
    {fk with on_delete; on_update}
  let make scalar ~name child ~parent =
    require_scalar child scalar;
    let definition = " FOREIGN KEY (" ^ Identifier.quoted (A.column_name child) ^ ")"
      ^ references_clause parent in
    declare ~table:(A.column_table child) ~name ~definition ~nullable_children:(S.nullable scalar)
  let required ~name child ~parent = make Sql_type.int64 ~name child ~parent
  let optional ~name child ~parent = make (Sql_type.option Sql_type.int64) ~name child ~parent
  type part = Part : 'a Query.column * 'b Query.column -> part
  let pair child ~parent =
    require_scalar child (A.column_scalar parent); Part (child, parent)
  let optional_child child ~parent =
    require_scalar child (Sql_type.option (A.column_scalar parent)); Part (child, parent)
  let optional_parent child ~parent =
    require_scalar parent (Sql_type.option (A.column_scalar child)); Part (child, parent)

  let composite ~name ~(parent : Unique.t) (Part (first, _) as start) rest =
    if List.compare_length_with rest 31 > 0 then invalid_arg "foreign key exceeds 32 columns";
    let table = A.column_table first in
    let columns (Part (child, target)) =
      if A.column_table child <> table || A.column_table target <> parent.table then
        invalid_arg "foreign key column belongs to the wrong table";
      A.column_name child, describe_column target in
    let parts = start :: rest in
    let children, targets = List.split (List.map columns parts) in
    if not (distinct (List.map Identifier.name children)) || targets <> parent.columns then invalid_arg "invalid foreign key columns";
    let definition = " FOREIGN KEY (" ^ quoted_columns children ^ ") REFERENCES " ^
      A.table_sql parent.table ^ " (" ^ quoted_columns (List.map fst targets) ^
      ")" in
    let nullable_children = List.for_all (fun (Part (child, _)) -> S.nullable (A.column_scalar child)) parts in
    declare ~table ~name ~definition ~nullable_children

  let alter fk operation = "ALTER TABLE " ^ A.table_sql fk.table ^ operation ^ Identifier.quoted fk.name
  let add_with_timing ?(validation = `Immediately) ~timing fk =
    let suffix = match validation with `Immediately -> "" | `After_backfill -> " NOT VALID" in
    alter fk " ADD CONSTRAINT " ^ fk.definition ^ " ON DELETE " ^ action_sql fk.on_delete ^
      " ON UPDATE " ^ action_sql fk.on_update ^ timing_sql timing ^ suffix
  let add ?validation fk = add_with_timing ?validation ~timing:Not_deferrable fk
  let set_timing fk timing = alter fk " ALTER CONSTRAINT " ^ timing_sql timing
  let validate fk = alter fk " VALIDATE CONSTRAINT "
  let drop fk = alter fk " DROP CONSTRAINT "
end

let reference child ~parent = foreign_key Sql_type.int64 child parent
let optional_reference child ~parent = foreign_key (Sql_type.option Sql_type.int64) child parent
let time_column ?initial column =
  require_scalar column Db_time.scalar;
  owned_column ?default:(Option.map (fun `Epoch -> "0") initial) column

let optional_time_column column =
  require_scalar column (Sql_type.option Db_time.scalar);
  owned_column column

let render_column table column =
  (match column.owner_table with
   | Some owner when owner <> table -> invalid_arg "column belongs to a different table"
   | _ -> ());
  Identifier.quoted column.name ^ " " ^ column.definition
let validate_columns columns =
  if columns = [] || List.compare_length_with columns 32 > 0 ||
     not (distinct (List.map (fun c -> Identifier.name c.name) columns)) ||
     List.length (List.filter (fun c -> c.primary) columns) > 1 then invalid_arg "invalid table columns"

let create_table table columns =
  validate_columns columns;
  "CREATE TABLE " ^ A.table_sql table ^ " (" ^ String.concat ", " (List.map (render_column table) columns) ^ ")"

module Owner_scoped = struct
  let owner_id table = Query.column table "owner_id" Sql_type.int64
  let row_id table = Query.column table "id" Sql_type.int64
  let number = Sql_type.scalar Sql_type.int64
  let keys = Sql_type.pair number number
  let id_param = Query.param Sql_type.int64
  let owned table = Query.equal (owner_id table) id_param
  let count table = Query.count table ~params:number ~where:(owned table)
  let select table fields ~limit =
    Query.select table ~params:number (Query.pair (Query.field (row_id table)) fields)
      ~where:(owned table) ~order_by:[Query.asc (row_id table)] ~limit
  let find table fields =
    Query.find table ~params:keys fields
      ~where:(Query.and_ (Query.equal (owner_id table) (Query.left id_param))
        (Query.equal (row_id table) (Query.right number id_param)))

  let writable column =
    match Identifier.name (A.column_name column) with
    | "id" | "owner_id" -> invalid_arg "owner-scoped identity is not writable"
    | _ -> A.column_scalar column

  let insert column =
    let table = A.column_table column and scalar = writable column in
    Query.insert table ~params:(Sql_type.pair number (Sql_type.scalar scalar))
      [Query.set (owner_id table) (Query.left id_param);
       Query.set column (Query.right number (Query.param scalar))]
      ~returning:(Query.field (row_id table))

  let insert_pair first second =
    let table = A.column_table first in
    if table <> A.column_table second || A.column_name first = A.column_name second then
      invalid_arg "owner-scoped insert requires distinct columns of one table";
    let a = writable first and b = writable second in
    let left = Sql_type.scalar a in
    Query.insert table ~params:(Sql_type.pair number (Sql_type.pair left (Sql_type.scalar b)))
      [Query.set (owner_id table) (Query.left id_param);
       Query.set first (Query.right number (Query.left (Query.param a)));
       Query.set second (Query.right number (Query.right left (Query.param b)))]
      ~returning:(Query.field (row_id table))

  let compare_and_set column =
    let table = A.column_table column and scalar = writable column in
    let codec = Sql_type.scalar scalar and value = Query.param scalar in
    Query.update table ~params:(Sql_type.pair keys (Sql_type.pair codec codec))
      [Query.set column (Query.right keys (Query.right codec value))]
      ~where:(Query.and_
        (Query.equal (owner_id table) (Query.left (Query.left id_param)))
        (Query.and_ (Query.equal (row_id table) (Query.left (Query.right number id_param)))
           (Query.equal column (Query.right keys (Query.left value)))))

  let key table =
    let name = "owner_key_" ^ Identifier.name (A.table_identifier table) in
    Unique.make ~name (owner_id table) [Field (row_id table)]

  let create ?(belongs_to = []) ?(optional = []) table fields =
    let owner = owner_id table in
    let account = Query.Key.identity (row_id (Query.table "fw_accounts")) in
    let link nullable (name, parent) =
      let target = row_id parent in
      let field, part =
        if nullable then
          let child = Query.column table name (Sql_type.option Sql_type.int64) in
          owned_column child, Foreign_key.optional_child child ~parent:target
        else
          let child = Query.column table name Sql_type.int64 in
          owned_column child, Foreign_key.pair child ~parent:target
      in
      let scope = Foreign_key.pair owner ~parent:(owner_id parent) in
      field, Foreign_key.add (Foreign_key.composite ~name:("owner_fk_" ^ name)
        ~parent:(key parent) scope [part])
    in
    let columns, constraints =
      List.split (List.map (link false) belongs_to @ List.map (link true) optional)
    in
    create_table table (id "id" :: reference owner ~parent:account :: columns @ fields)
    :: Unique.add (key table) :: constraints
end

let drop_table table = "DROP TABLE " ^ A.table_sql table
let rename_table table ~to_ =
  if table = to_ then invalid_arg "table rename requires a new name";
  "ALTER TABLE " ^ A.table_sql table ^ " RENAME TO " ^ Identifier.quoted (A.table_identifier to_)

let rename_column column ~to_ =
  let table = A.column_table column in
  if table <> A.column_table to_ then invalid_arg "column rename requires the same table";
  if A.column_name column = A.column_name to_ then invalid_arg "column rename requires a new name";
  require_scalar to_ (A.column_scalar column);
  "ALTER TABLE " ^ A.table_sql table ^ " RENAME COLUMN " ^ Identifier.quoted (A.column_name column)
    ^ " TO " ^ Identifier.quoted (A.column_name to_)

let add_columns table first rest =
  let columns = first :: rest in
  validate_columns columns;
  let addition column = "ADD COLUMN " ^ render_column table column in
  "ALTER TABLE " ^ A.table_sql table ^ " " ^ String.concat ", " (List.map addition columns)

let add_column table column = add_columns table column []

type field = Unique.field = Field : 'a Query.column -> field

let drop_columns first rest =
  if List.compare_length_with rest 31 > 0 then invalid_arg "too many columns to drop";
  let table = A.column_table first in
  let name (Field column) =
    if A.column_table column <> table then invalid_arg "column belongs to a different table";
    A.column_name column in
  let names = A.column_name first :: List.map name rest in
  if not (distinct (List.map Identifier.name names)) then invalid_arg "duplicate column to drop";
  let clause id = "DROP COLUMN " ^ Identifier.quoted id ^ " RESTRICT" in
  "ALTER TABLE " ^ A.table_sql table ^ " " ^ String.concat ", " (List.map clause names)

let drop_column column = drop_columns column []
let alter_nullability ~required ~optional clause =
  let table = A.column_table required and name = A.column_name required in
  if table <> A.column_table optional || name <> A.column_name optional then
    invalid_arg "nullability change requires the same column";
  require_scalar optional (Sql_type.option (A.column_scalar required));
  "ALTER TABLE " ^ A.table_sql table ^ " ALTER COLUMN " ^ Identifier.quoted name ^ clause
let set_not_null optional ~to_:required = alter_nullability ~required ~optional " SET NOT NULL"
let drop_not_null required ~to_:optional = alter_nullability ~required ~optional " DROP NOT NULL"

let convert_integer direction ~source ~target column ~to_ =
  let tag, operation, before, after, default_guard = match direction with
    | `Widen -> "widen", "widening", "int4", "int8", ""
    | `Narrow -> "narrow", "narrowing", "int8", "int4", " AND NOT attribute.atthasdef" in
  let table = A.column_table column in
  let name = A.column_name column in
  if table <> A.column_table to_ || name <> A.column_name to_ then
    invalid_arg ("integer " ^ operation ^ " requires the same column");
  require_scalar column source;
  require_scalar to_ target;
  let relation = A.table_sql table in
  Printf.sprintf {|DO $fw_integer_%s$
BEGIN
  LOCK TABLE ONLY %s IN ACCESS EXCLUSIVE MODE;
  IF NOT EXISTS (
    SELECT FROM pg_catalog.pg_class AS relation
    JOIN pg_catalog.pg_attribute AS attribute ON attribute.attrelid = relation.oid
    WHERE relation.oid = pg_catalog.to_regclass('%s')
      AND relation.relkind = 'r' AND NOT relation.relispartition
      AND attribute.attname = '%s' AND attribute.attnum > 0 AND NOT attribute.attisdropped
      AND attribute.atttypid = 'pg_catalog.%s'::pg_catalog.regtype
      AND attribute.attnotnull = %s AND attribute.attidentity = '' AND attribute.attgenerated = ''%s
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_inherits
        WHERE inhparent = relation.oid OR inhrelid = relation.oid)
  ) THEN
    RAISE EXCEPTION 'integer %s requires the declared standalone integer column' USING ERRCODE = '55000';
  END IF;
  ALTER TABLE ONLY %s ALTER COLUMN %s TYPE pg_catalog.%s;
END
$fw_integer_%s$|} tag relation relation (Identifier.name name) before
    (if S.nullable source then "FALSE" else "TRUE") default_guard operation relation
    (Identifier.quoted name) after tag

let widen_integer = convert_integer `Widen ~source:Sql_type.int32 ~target:Sql_type.int64
let widen_optional_integer = convert_integer `Widen
  ~source:(Sql_type.option Sql_type.int32) ~target:(Sql_type.option Sql_type.int64)

let narrow_integer = convert_integer `Narrow ~source:Sql_type.int64 ~target:Sql_type.int32
let narrow_optional_integer = convert_integer `Narrow
  ~source:(Sql_type.option Sql_type.int64) ~target:(Sql_type.option Sql_type.int32)

module Index = struct
  type t = { table : Query.table; name : Identifier.t; terms : string list; unique : bool }

  let make ?(unique = false) ~name first rest =
    if List.compare_length_with rest 31 > 0 then invalid_arg "index exceeds 32 columns";
    let table, first_name, first_sql = A.index_key first in
    let term order =
      let owner, column, sql = A.index_key order in
      if owner <> table then invalid_arg "index spans tables";
      Identifier.name column, sql in
    let names, terms = List.split ((Identifier.name first_name, first_sql) :: List.map term rest) in
    if not (distinct names) then invalid_arg "duplicate index column";
    {table; name = Identifier.make name; terms; unique}

  let add index =
    "CREATE " ^ (if index.unique then "UNIQUE " else "") ^ "INDEX " ^ Identifier.quoted index.name ^
    " ON " ^ A.table_sql index.table ^ " USING btree (" ^ String.concat ", " index.terms ^ ")"
  let qualified name = "\"public\"." ^ Identifier.quoted name

  let matching_oid index ~table ~name ~partitioned =
    (* Terms are checked quoted identifiers with fixed SQL directions. *)
    let terms = String.concat ", " (List.map (Printf.sprintf "'%s'") index.terms) in
    let kind = if partitioned then "c.relkind IN ('i', 'I') AND NOT c.relispartition" else "c.relkind = 'i'" in
    Printf.sprintf {|  SELECT i.indexrelid INTO original_oid
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
    JOIN pg_catalog.pg_am am ON am.oid = c.relam
   WHERE i.indexrelid = pg_catalog.to_regclass('%s') AND i.indrelid = pg_catalog.to_regclass('%s')
     AND %s AND am.amname = 'btree'
     AND i.indisvalid AND i.indisready AND i.indislive AND i.indisunique = %b
     AND NOT i.indnullsnotdistinct AND i.indnatts = i.indnkeyatts AND i.indnkeyatts = %d
     AND i.indpred IS NULL AND i.indexprs IS NULL
     AND ARRAY(
       SELECT '"' || a.attname || '" ' || CASE i.indoption[k.n] WHEN 0 THEN 'ASC' WHEN 3 THEN 'DESC' END
         FROM pg_catalog.generate_series(0, i.indnkeyatts - 1) k(n)
         JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[k.n]
         JOIN pg_catalog.pg_opclass op ON op.oid = i.indclass[k.n] AND op.opcdefault
        WHERE a.attcollation = i.indcollation[k.n] ORDER BY k.n
     ) = ARRAY[%s]
     AND NOT EXISTS (SELECT FROM pg_catalog.pg_constraint con
                      WHERE con.conrelid = i.indrelid AND con.conindid = i.indexrelid
                        AND con.contype IN ('p', 'u', 'x'));|} name table kind index.unique (List.length index.terms) terms

  let drop index =
    let table = A.table_sql index.table and name = qualified index.name in
    let lookup = matching_oid index ~table ~name ~partitioned:true in
    (* The transactional rename acquires the index lock before the OID
       is rechecked, including when another transaction reused the name. *)
    Printf.sprintf {|DO $fw_index_drop$
DECLARE original_oid pg_catalog.oid; locked_name text;
BEGIN
  LOCK TABLE ONLY %s IN SHARE UPDATE EXCLUSIVE MODE;
%s
  IF original_oid IS NULL THEN
    RAISE EXCEPTION 'index drop requires the declared standalone index' USING ERRCODE = '55000';
  END IF;
  locked_name := 'fw_btree_drop_' || original_oid::text;
  EXECUTE pg_catalog.format('ALTER INDEX %s RENAME TO %%I', locked_name);
  IF original_oid IS DISTINCT FROM pg_catalog.to_regclass(pg_catalog.format('"public".%%I', locked_name))::pg_catalog.oid THEN
    RAISE EXCEPTION 'index identity changed during drop' USING ERRCODE = '55000';
  END IF;
  EXECUTE pg_catalog.format('DROP INDEX "public".%%I RESTRICT', locked_name);
END $fw_index_drop$|} table lookup name

  let rename index ~to_ =
    if index.name = to_.name then invalid_arg "index rename requires a new name";
    if index.table <> to_.table || index.unique <> to_.unique || index.terms <> to_.terms then
      invalid_arg "index rename must preserve the owning table and ordered keys";
    let table = A.table_sql index.table in
    let old_name = qualified index.name and new_name = qualified to_.name in
    let lookup = matching_oid index ~table ~name:old_name ~partitioned:false in
    Printf.sprintf {|DO $fw_index$
DECLARE original_oid pg_catalog.oid;
BEGIN
  LOCK TABLE ONLY %s IN SHARE UPDATE EXCLUSIVE MODE;
%s
  IF original_oid IS NULL THEN
    RAISE EXCEPTION 'index rename requires the declared standalone index' USING ERRCODE = '55000';
  END IF;
  ALTER INDEX %s RENAME TO %s;
  IF original_oid IS DISTINCT FROM pg_catalog.to_regclass('%s')::pg_catalog.oid THEN
    RAISE EXCEPTION 'index identity changed during rename' USING ERRCODE = '55000';
  END IF;
END $fw_index$|} table lookup old_name (Identifier.quoted to_.name) new_name

  module Online = struct
    let name index = Identifier.name index.name
    let lock_table_sql index =
      "LOCK TABLE ONLY " ^ A.table_sql index.table ^ " IN SHARE UPDATE EXCLUSIVE MODE"

    let guard_table_sql index =
      "LOCK TABLE ONLY " ^ A.table_sql index.table ^ " IN ACCESS SHARE MODE"

    let create_sql index =
      "CREATE " ^ (if index.unique then "UNIQUE " else "") ^ "INDEX CONCURRENTLY " ^
      Identifier.quoted index.name ^ " ON " ^ A.table_sql index.table ^
      " USING btree (" ^ String.concat ", " index.terms ^ ")"

    let observe_sql index =
      let table = A.table_sql index.table and named = qualified index.name in
      (* The terms are checked identifiers with fixed directions. *)
      let terms = String.concat ", " (List.map (Printf.sprintf "'%s'") index.terms) in
      Printf.sprintf {|WITH target AS (
  SELECT p.oid, p.relowner
    FROM pg_catalog.pg_class p
   WHERE p.oid = pg_catalog.to_regclass('%s') AND p.relkind = 'r' AND p.relpersistence = 'p'
     AND NOT p.relispartition
     AND p.relowner = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = session_user)
     AND current_user = session_user
     AND NOT EXISTS (SELECT FROM pg_catalog.pg_inherits WHERE inhparent = p.oid OR inhrelid = p.oid)
), expected AS (
  SELECT i.indexrelid, i.indisvalid AND i.indisready AND i.indislive AS usable
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
    JOIN pg_catalog.pg_am am ON am.oid = c.relam
    JOIN target t ON t.oid = i.indrelid AND t.relowner = c.relowner
   WHERE i.indexrelid = pg_catalog.to_regclass('%s')
     AND c.relkind = 'i' AND NOT c.relispartition AND c.relpersistence = 'p'
     AND c.reltablespace = 0 AND c.reloptions IS NULL
     AND am.amname = 'btree' AND am.amhandler = 'pg_catalog.bthandler'::pg_catalog.regproc
     AND i.indisunique = %b AND i.indimmediate
     AND NOT i.indisprimary AND NOT i.indisexclusion AND NOT i.indisreplident AND NOT i.indisclustered
     AND NOT i.indnullsnotdistinct AND i.indnatts = i.indnkeyatts AND i.indnkeyatts = %d
     AND i.indpred IS NULL AND i.indexprs IS NULL
     AND NOT EXISTS (SELECT FROM pg_catalog.pg_attribute a
       WHERE a.attrelid = i.indexrelid AND a.attnum > 0 AND a.attoptions IS NOT NULL)
     AND ARRAY(
       SELECT '"' || a.attname || '" ' || CASE i.indoption[k.n] WHEN 0 THEN 'ASC' WHEN 3 THEN 'DESC' END
         FROM pg_catalog.generate_series(0, i.indnkeyatts - 1) k(n)
         JOIN pg_catalog.pg_attribute a ON a.attrelid = i.indrelid AND a.attnum = i.indkey[k.n]
         JOIN pg_catalog.pg_opclass op ON op.oid = i.indclass[k.n] AND op.opcdefault
           AND op.opcmethod = am.oid AND op.opcnamespace = 'pg_catalog'::pg_catalog.regnamespace
        WHERE a.attcollation = i.indcollation[k.n] AND NOT a.attisdropped ORDER BY k.n
     ) = ARRAY[%s]
     AND NOT EXISTS (SELECT FROM pg_catalog.pg_constraint con WHERE con.conindid = i.indexrelid)
)
SELECT COALESCE((SELECT oid::bigint FROM target), 0::bigint),
       COALESCE(pg_catalog.to_regclass('%s')::pg_catalog.oid::bigint, 0::bigint),
       COALESCE((SELECT CASE WHEN usable THEN 2 ELSE 1 END FROM expected), 0)|}
        table named index.unique (List.length index.terms) terms named
  end

end

module Vector = struct
  module V = Vector
  module A = V.Adapter
  let provision (_ : V.approval) =
    ["CREATE SCHEMA fw_vector";
     "REVOKE ALL ON SCHEMA fw_vector FROM PUBLIC";
     "CREATE EXTENSION vector WITH SCHEMA fw_vector VERSION '" ^ A.version ^ "'"]
  let grant_usage ~login =
    if String.starts_with ~prefix:"pg_" login || List.mem login ["public";"current_user";"current_role";"session_user"] then
      invalid_arg "vector schema grant requires a named login";
    "GRANT USAGE ON SCHEMA fw_vector TO " ^ Identifier.quoted (Identifier.make login)
  let column spec =
    let name = A.name spec in
    {name;primary=false;owner_table=Some (A.table spec);
     definition=Printf.sprintf "fw_vector.vector(%d) NOT NULL CHECK (fw_vector.vector_norm(%s) <= 1000000)"
       (A.dimensions spec) (Identifier.quoted name)}
  let hnsw ~name ~metric spec =
    "CREATE INDEX " ^ Identifier.quoted (Identifier.make name) ^
    " ON " ^ Query.Adapter.table_sql (A.table spec) ^
    " USING hnsw (" ^ Identifier.quoted (A.name spec) ^ " fw_vector." ^ A.operator_class metric ^ ")"
  let drop_hnsw ~name ~metric spec =
    let table = Query.Adapter.table_sql (A.table spec) in
    let index = "\"public\"." ^ Identifier.quoted (Identifier.make name) in
    Printf.sprintf {|DO $fw_hnsw_drop$
DECLARE original_oid pg_catalog.oid; locked_name text;
BEGIN
  LOCK TABLE ONLY %s IN SHARE UPDATE EXCLUSIVE MODE;
  SELECT i.indexrelid INTO original_oid
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class c ON c.oid=i.indexrelid
    JOIN pg_catalog.pg_class parent ON parent.oid=i.indrelid
    JOIN pg_catalog.pg_am am ON am.oid=c.relam AND am.amname='hnsw'
    JOIN pg_catalog.pg_opclass ops ON ops.oid=i.indclass[0] AND ops.opcmethod=am.oid
    JOIN pg_catalog.pg_attribute a ON a.attrelid=parent.oid AND a.attnum=i.indkey[0]
    JOIN pg_catalog.pg_type typ ON typ.oid=a.atttypid AND typ.typname='vector'
    JOIN pg_catalog.pg_extension e ON e.extname='vector' AND e.extversion='%s'
    JOIN pg_catalog.pg_namespace n ON n.oid=e.extnamespace AND n.nspname='fw_vector'
   WHERE i.indexrelid=pg_catalog.to_regclass('%s') AND i.indrelid=pg_catalog.to_regclass('%s')
     AND c.relkind='i' AND NOT c.relispartition AND parent.relkind='r'
     AND i.indisvalid AND i.indisready AND i.indislive AND NOT i.indisunique
     AND i.indnatts=1 AND i.indnkeyatts=1 AND i.indoption[0]=0 AND i.indcollation[0]=0
     AND i.indpred IS NULL AND i.indexprs IS NULL AND c.reloptions IS NULL
     AND a.attnum>0 AND NOT a.attisdropped AND a.attnotnull AND a.attname='%s' AND a.atttypmod=%d
     AND ops.opcnamespace=n.oid AND ops.opcname='%s' AND ops.opcintype=typ.oid AND typ.typnamespace=n.oid
     AND EXISTS (SELECT FROM pg_catalog.pg_depend d
       WHERE d.classid='pg_catalog.pg_am'::regclass AND d.objid=am.oid
         AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.refobjid=e.oid AND d.deptype='e')
     AND EXISTS (SELECT FROM pg_catalog.pg_depend d
       WHERE d.classid='pg_catalog.pg_opclass'::regclass AND d.objid=ops.oid
         AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.refobjid=e.oid AND d.deptype='e')
     AND EXISTS (SELECT FROM pg_catalog.pg_depend d
       WHERE d.classid='pg_catalog.pg_type'::regclass AND d.objid=typ.oid
         AND d.refclassid='pg_catalog.pg_extension'::regclass AND d.refobjid=e.oid AND d.deptype='e');
  IF original_oid IS NULL THEN
    RAISE EXCEPTION 'HNSW rollback requires the declared standalone pgvector index' USING ERRCODE = '55000';
  END IF;
  locked_name := 'fw_hnsw_drop_' || original_oid::text;
  EXECUTE pg_catalog.format('ALTER INDEX %s RENAME TO %%I', locked_name);
  IF original_oid IS DISTINCT FROM pg_catalog.to_regclass(pg_catalog.format('"public".%%I', locked_name))::pg_catalog.oid THEN
    RAISE EXCEPTION 'HNSW index identity changed during rollback' USING ERRCODE = '55000';
  END IF;
  EXECUTE pg_catalog.format('DROP INDEX "public".%%I RESTRICT', locked_name);
END $fw_hnsw_drop$|} table A.version index table (Identifier.name (A.name spec))
      (A.dimensions spec) (A.operator_class metric) index

end

module Full_text_index = struct
  type t = {name : Identifier.t; source : Query.Full_text.t}
  let make ~name source = {name=Identifier.make name; source}
  let add index =
    let table, vector = A.full_text_vector index.source in
    "CREATE INDEX " ^ Identifier.quoted index.name ^ " ON " ^ A.table_sql table ^ " USING gin (" ^ vector ^ ")"
  let drop index =
    let table, _ = A.full_text_vector index.source in
    let column, config = A.full_text_identity index.source in
    let table = A.table_sql table in
    let name = "\"public\"." ^ Identifier.quoted index.name in
    (* Rename takes a lock on the index until commit. The OID check also
       catches a concurrent replacement while the rename waited for its lock. *)
    Printf.sprintf {|DO $fw_fts_drop$
DECLARE
  original_oid pg_catalog.oid;
  locked_name text;
  saved_path text := pg_catalog.current_setting('search_path');
BEGIN
  LOCK TABLE ONLY %s IN SHARE UPDATE EXCLUSIVE MODE;
  PERFORM pg_catalog.set_config('search_path', 'pg_catalog, pg_temp', true);
  SELECT i.indexrelid INTO original_oid
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
    JOIN pg_catalog.pg_am am ON am.oid = c.relam
    JOIN pg_catalog.pg_opclass op ON op.oid = i.indclass[0]
    JOIN pg_catalog.pg_namespace ns ON ns.oid = op.opcnamespace
   WHERE i.indexrelid = pg_catalog.to_regclass('%s')
     AND i.indrelid = pg_catalog.to_regclass('%s')
     AND c.relkind IN ('i', 'I') AND NOT c.relispartition
     AND am.amname = 'gin' AND op.opcname = 'tsvector_ops'
     AND op.opcdefault AND op.opcmethod = am.oid AND ns.nspname = 'pg_catalog'
     AND i.indisvalid AND i.indisready AND i.indislive AND NOT i.indisunique
     AND i.indnatts = 1 AND i.indnkeyatts = 1 AND i.indkey[0] = 0
     AND i.indpred IS NULL AND i.indexprs IS NOT NULL
     AND pg_catalog.pg_get_expr(i.indexprs, i.indrelid) =
       pg_catalog.format('to_tsvector(%%L::regconfig, %%I)', '%s'::pg_catalog.regconfig::text, '%s')
     AND NOT EXISTS (SELECT FROM pg_catalog.pg_constraint con WHERE con.conindid = i.indexrelid);
  PERFORM pg_catalog.set_config('search_path', saved_path, true);
  IF original_oid IS NULL THEN
    RAISE EXCEPTION 'drop requires the declared full-text GIN index' USING ERRCODE = '55000';
  END IF;
  locked_name := 'fw_fts_drop_' || original_oid::text;
  EXECUTE pg_catalog.format('ALTER INDEX %s RENAME TO %%I', locked_name);
  IF original_oid IS DISTINCT FROM pg_catalog.to_regclass(pg_catalog.format('"public".%%I', locked_name))::pg_catalog.oid THEN
    RAISE EXCEPTION 'full-text index identity changed during drop' USING ERRCODE = '55000';
  END IF;
  EXECUTE pg_catalog.format('DROP INDEX "public".%%I RESTRICT', locked_name);
END $fw_fts_drop$|} table name table config (Identifier.name column) name

end

module Jsonb_index = struct
  type opclass = Jsonb_ops | Jsonb_path_ops
  type t = {name : Identifier.t; source : Query.Jsonb.source; opclass : opclass}

  let make ~name ~opclass source = {name=Identifier.make name; source; opclass}
  let opclass_name = function Jsonb_ops -> "jsonb_ops" | Jsonb_path_ops -> "jsonb_path_ops"
  let source index =
    let table, column, nullable = A.jsonb_identity index.source in
    A.table_sql table, column, not nullable

  let matching_column ~table ~column ~required =
    Printf.sprintf {|parent.oid = pg_catalog.to_regclass('%s')
      AND parent.relkind = 'r' AND NOT parent.relispartition
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_inherits
        WHERE inhrelid = parent.oid OR inhparent = parent.oid)
      AND a.attnum > 0 AND NOT a.attisdropped AND a.attname = '%s'
      AND a.atttypid = 'pg_catalog.jsonb'::pg_catalog.regtype AND a.attnotnull = %b|}
      table (Identifier.name column) required

  let add index =
    let table, column, required = source index in
    Printf.sprintf {|DO $fw_jsonb_index_add$
BEGIN
  LOCK TABLE ONLY %s IN SHARE MODE;
  IF NOT EXISTS (
    SELECT FROM pg_catalog.pg_class parent
    JOIN pg_catalog.pg_attribute a ON a.attrelid = parent.oid
    WHERE %s
  ) THEN
    RAISE EXCEPTION 'JSONB index requires the declared standalone column' USING ERRCODE = '55000';
  END IF;
  CREATE INDEX %s ON %s USING gin (%s pg_catalog.%s);
END
$fw_jsonb_index_add$|} table (matching_column ~table ~column ~required)
      (Identifier.quoted index.name) table (Identifier.quoted column) (opclass_name index.opclass)

  let drop index =
    let table, column, required = source index in
    let name = Index.qualified index.name in
    let matching_index ~at ~into = Printf.sprintf {|  SELECT i.indexrelid INTO %s
    FROM pg_catalog.pg_index i
    JOIN pg_catalog.pg_class c ON c.oid = i.indexrelid
    JOIN pg_catalog.pg_class parent ON parent.oid = i.indrelid
    JOIN pg_catalog.pg_attribute a ON a.attrelid = parent.oid AND a.attnum = i.indkey[0]
    JOIN pg_catalog.pg_am am ON am.oid = c.relam
    JOIN pg_catalog.pg_opclass op ON op.oid = i.indclass[0] AND op.opcmethod = am.oid
    JOIN pg_catalog.pg_namespace ns ON ns.oid = op.opcnamespace
    WHERE i.indexrelid = pg_catalog.to_regclass(%s)
      AND %s
      AND c.relkind = 'i' AND NOT c.relispartition AND c.relowner = parent.relowner
      AND c.reloptions IS NULL AND am.amname = 'gin'
      AND ns.nspname = 'pg_catalog' AND op.opcname = '%s' AND op.opcintype = a.atttypid
      AND i.indisvalid AND i.indisready AND i.indislive AND NOT i.indisunique
      AND i.indnatts = 1 AND i.indnkeyatts = 1 AND i.indoption[0] = 0 AND i.indcollation[0] = 0
      AND i.indpred IS NULL AND i.indexprs IS NULL
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_constraint con WHERE con.conindid = i.indexrelid);|}
      into at (matching_column ~table ~column ~required) (opclass_name index.opclass) in
    (* The rename locks the index. Verify its definition and OID again before
       dropping it, so a replacement or concurrent alteration aborts atomically. *)
    Printf.sprintf {|DO $fw_jsonb_index_drop$
DECLARE original_oid pg_catalog.oid; locked_oid pg_catalog.oid; locked_name text;
BEGIN
  LOCK TABLE ONLY %s IN SHARE UPDATE EXCLUSIVE MODE;
%s
  IF original_oid IS NULL THEN
    RAISE EXCEPTION 'drop requires the declared standalone JSONB GIN index' USING ERRCODE = '55000';
  END IF;
  locked_name := 'fw_jsonb_drop_' || original_oid::text;
  EXECUTE pg_catalog.format('ALTER INDEX %s RENAME TO %%I', locked_name);
%s
  IF original_oid IS DISTINCT FROM locked_oid THEN
    RAISE EXCEPTION 'JSONB GIN index identity or definition changed during drop' USING ERRCODE = '55000';
  END IF;
  EXECUTE pg_catalog.format('DROP INDEX "public".%%I RESTRICT', locked_name);
END
$fw_jsonb_index_drop$|} table (matching_index ~at:("'" ^ name ^ "'") ~into:"original_oid") name
      (matching_index ~at:{|pg_catalog.format('"public".%I', locked_name)|} ~into:"locked_oid")
end

let create_index ?(unique = false) ~name table columns =
  if columns = [] || List.compare_length_with columns 32 > 0 then invalid_arg "invalid index columns";
  let name = Identifier.make name and columns = List.map Identifier.make columns in
  if not (distinct (List.map Identifier.name columns)) then invalid_arg "invalid index columns";
  "CREATE " ^ (if unique then "UNIQUE " else "") ^ "INDEX " ^ Identifier.quoted name ^ " ON " ^
    A.table_sql table ^ " (" ^ String.concat ", " (List.map Identifier.quoted columns) ^ ")"
let drop_index name = "DROP INDEX \"public\"." ^ Identifier.quoted (Identifier.make name)

let seed_int64_row table assignments =
  if assignments = [] || List.compare_length_with assignments 8 > 0 then invalid_arg "seed requires 1..8 columns";
  let names, values = List.split (List.map (fun (column, value) ->
    require_scalar column Sql_type.int64;
    if A.column_table column <> table || value < 0L then invalid_arg "invalid seed column or value";
    Identifier.quoted (A.column_name column), Int64.to_string value) assignments) in
  if not (distinct names) then invalid_arg "duplicate seed column";
  "INSERT INTO " ^ A.table_sql table ^ " (" ^ String.concat ", " names ^ ") VALUES (" ^ String.concat ", " values ^ ")"
let sql action = action

module Model_v1 = struct
  type t = {table:Query.table; soft_delete:bool}
  let declare table = {table;soft_delete=false}
  let declare_soft_delete table = {table;soft_delete=true}
  let table history = history.table
  let soft_delete history = history.soft_delete
  let deleted = Identifier.name A.soft_delete_column
  let names = ["fw_incarnation";"fw_revision";"fw_created_ms";"fw_updated_ms"]
  let names_for history = if history.soft_delete then names @ [deleted] else names
  let reserved name = name = A.soft_delete_column || List.mem (Identifier.name name) names
  let columns history =
    let column name scalar = owned_column (Query.column history.table name scalar) in
    let revision = column "fw_revision" Sql_type.int64 in
    [column "fw_incarnation" (Sql_type.text ~max_bytes:36 ());
     {revision with definition=revision.definition ^ " CHECK (fw_revision > 0)"};
     column "fw_created_ms" Db_time.scalar; column "fw_updated_ms" Db_time.scalar] @
    (if history.soft_delete then
      let marker = column deleted (Sql_type.option Db_time.scalar) in
      [{marker with definition=marker.definition ^ " CHECK (" ^ deleted ^
        " BETWEEN fw_created_ms AND fw_updated_ms)"}]
     else [])
  let authority = [
    {|CREATE FUNCTION public.fw_model_track_v1() RETURNS trigger
      LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog AS $fw$
      DECLARE stamp bigint := floor(extract(epoch FROM clock_timestamp()) * 1000)::bigint;
      BEGIN
        IF TG_OP='INSERT' THEN
          NEW.fw_incarnation := gen_random_uuid()::text;
          NEW.fw_revision := 1;
          NEW.fw_created_ms := stamp;
          NEW.fw_updated_ms := stamp;
        ELSE
          IF (NEW.fw_incarnation,NEW.fw_revision,NEW.fw_created_ms,NEW.fw_updated_ms)
             IS DISTINCT FROM (OLD.fw_incarnation,OLD.fw_revision,OLD.fw_created_ms,OLD.fw_updated_ms)
          THEN RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='model metadata is immutable'; END IF;
          IF OLD.fw_revision = 9223372036854775807
          THEN RAISE EXCEPTION USING ERRCODE='23514', MESSAGE='model revision exhausted'; END IF;
          NEW.fw_revision := OLD.fw_revision + 1;
          NEW.fw_updated_ms := greatest(stamp,OLD.fw_updated_ms);
        END IF;
        RETURN NEW;
      END $fw$|};
    "REVOKE ALL ON FUNCTION public.fw_model_track_v1() FROM PUBLIC"]
  let track history =
    "CREATE TRIGGER fw_model_track_v1 BEFORE INSERT OR UPDATE ON " ^ A.table_sql history.table ^
    " FOR EACH ROW EXECUTE FUNCTION public.fw_model_track_v1()"
  let grant login history permission =
    if String.starts_with ~prefix:"pg_" login || List.mem login ["public";"current_user";"current_role";"session_user"] then
      invalid_arg "model metadata grant requires a named login";
    "GRANT " ^ permission ^ " ON " ^ A.table_sql history.table ^
    " TO " ^ Identifier.quoted (Identifier.make login)
  let read_grant ~login history =
    grant login history ("SELECT (" ^ String.concat ", " (names_for history) ^ ")")
  let tombstone_grant ~login history =
    if not history.soft_delete then invalid_arg "soft deletion requires opted-in history";
    grant login history ("UPDATE (" ^ deleted ^ ")")
  let permanent_delete_grant ~login history =
    if not history.soft_delete then invalid_arg "permanent deletion requires opted-in history";
    grant login history "DELETE"
end

module Row_lock = struct
  type t = int64 Query.column
  let declare table ~name = Query.column table name Sql_type.int64
  let column slot =
    let value=owned_column slot in
    {value with definition=value.definition ^ " DEFAULT 0 CHECK (" ^ Identifier.quoted value.name ^ " = 0)"}
  let grant ~login slot =
    if String.starts_with ~prefix:"pg_" login || List.mem login ["public";"current_user";"current_role";"session_user"]
    then invalid_arg "row lock grant requires a named login";
    "GRANT UPDATE (" ^ Identifier.quoted (A.column_name slot) ^ ") ON " ^ A.table_sql (A.column_table slot) ^
    " TO " ^ Identifier.quoted (Identifier.make login)
end

module Tenant_v1 = struct
  type field = Field : 'a Query.column -> field
  type t = {
    table : Query.table; id : string; tenant : string; target : Query.batch_target;
    inserts : string list; updates : string list; mutable_types : (string * Sql_type.Adapter.descriptor) list; insert_types : (string * Sql_type.Adapter.descriptor) list;
  }
  let table t = t.table
  let identity_name t = t.id
  let tenant_name t = t.tenant
  let is_partitioned t = t.target=`Partitioned_parent
  let name column = Identifier.name (A.column_name column)
  let quote s = Identifier.quoted (Identifier.make s)
  let column_list names = String.concat ", " (List.map quote names)
  let fields table reserved fields =
    let names = List.map (fun (Field field) ->
      if A.column_table field <> table then invalid_arg "tenant layout mixes tables";
      name field) fields in
    if List.compare_length_with names 30 > 0 || not (distinct names) ||
       List.exists (fun field -> field = Identifier.name A.soft_delete_column || List.mem field reserved) names then
      invalid_arg "invalid tenant fields";
    names
  let tenants = Query.table "fw_tenants"
  let bindings = Query.table "fw_tenant_bindings"
  let make_layout target ~id ~tenant ~insert ~update =
    require_scalar id Sql_type.int64; require_scalar tenant Sql_type.int64;
    let table = A.column_table id and id_name = name id and tenant_name = name tenant in
    if A.column_table tenant <> table || id_name = tenant_name then invalid_arg "invalid tenant identity";
    if table = tenants || table = bindings then invalid_arg "tenant authority tables require their own policies";
    let reserved = [id_name; tenant_name] in
    {table; id=id_name; tenant=tenant_name; target; inserts=fields table reserved insert;
     updates=fields table reserved update;
     insert_types=List.map (fun (Field c)->name c,Sql_type.Adapter.descriptor (A.column_scalar c)) insert;
     mutable_types=List.map (fun (Field c)->name c,Sql_type.Adapter.descriptor (A.column_scalar c)) update}
  let layout = make_layout `Ordinary_table
  let partitioned_layout = make_layout `Partitioned_parent
  let permits_insert t column = A.column_table column=t.table &&
    List.assoc_opt (name column) t.insert_types=Some (Sql_type.Adapter.descriptor (A.column_scalar column))
  let permits_update t column = A.column_table column=t.table &&
    List.assoc_opt (name column) t.mutable_types=Some (Sql_type.Adapter.descriptor (A.column_scalar column))
  let allowed fields (name,descriptor) =
    List.assoc_opt (Identifier.name name) fields = Some descriptor
  let permits_assignment_list t table assigned =
    let own, rest = List.partition (fun (name,_) -> Identifier.name name=t.tenant) assigned in
    table=t.table &&
    (match own with [_,(0,descriptor)] -> descriptor=S.descriptor Sql_type.int64 | _ -> false) &&
    List.for_all (fun (name,(slot,descriptor)) -> slot<>0 && allowed t.insert_types (name,descriptor)) rest
  let permits_batch_insert t batch = permits_assignment_list t (A.batch_table batch) (A.batch_columns batch)
  let permits_upsert t spec =
    let assigned, conflicts, updated = A.upsert_columns spec in
    permits_assignment_list t (A.upsert_table spec) assigned &&
    List.exists (fun name -> Identifier.name name=t.tenant) conflicts &&
    List.for_all (allowed t.mutable_types) updated

  let permits_batch_key t key =
    let column = A.key_column key in
    A.is_identity key && A.column_table column=t.table && name column=t.id
  let permits_batch_update t batch =
    t.target = A.batch_update_target batch && permits_batch_key t (A.batch_update_key batch) &&
    List.for_all (fun (field,descriptor) ->
      List.assoc_opt (Identifier.name field) t.mutable_types=Some descriptor) (A.batch_update_columns batch)
  let permits_batch_delete t batch =
    t.target = A.batch_delete_target batch && permits_batch_key t (A.batch_delete_key batch)

  let tenant_key = Query.Key.identity (Query.column tenants "id" Sql_type.int64)
  let binding_sql = A.table_sql bindings
  let tenant_reference col = reference col ~parent:tenant_key
  let identity = {|"login_name" = SESSION_USER::pg_catalog.text AND "login_oid" =
    (SELECT r.oid::pg_catalog.int8 FROM pg_catalog.pg_roles AS r WHERE r.rolname = SESSION_USER
       AND r.rolcanlogin AND pg_catalog.has_database_privilege(r.oid, pg_catalog.current_database(), 'CONNECT'))
    AND "active"|}

  let authority = [
    create_table tenants [key_column tenant_key];
    create_table bindings [id "id"; column ~unique:true "login_name" (Sql_type.text ~max_bytes:63 ());
      column ~unique:true "login_oid" Sql_type.int64;
      tenant_reference (Query.column bindings "tenant_id" Sql_type.int64);
      column "active" Sql_type.bool; column "lock_slot" Sql_type.int64];
    "ALTER TABLE " ^ binding_sql ^ " ENABLE ROW LEVEL SECURITY";
    "CREATE POLICY fw_binding_read ON " ^ binding_sql ^ " FOR SELECT USING (" ^ identity ^ ")";
    "CREATE POLICY fw_binding_lock ON " ^ binding_sql ^ " FOR UPDATE USING (" ^ identity ^ ") WITH CHECK (false)";
  ]

  let protect t =
    let relation = A.table_sql t.table in
    let guard = quote t.tenant ^ " = (SELECT b.tenant_id FROM " ^ binding_sql ^ " AS b WHERE " ^ identity ^ ")" in
    ["ALTER TABLE " ^ relation ^ " ADD UNIQUE (" ^ column_list [t.tenant;t.id] ^ ")";
     "ALTER TABLE " ^ relation ^ " ENABLE ROW LEVEL SECURITY";
     "ALTER TABLE " ^ relation ^ " FORCE ROW LEVEL SECURITY";
     "CREATE POLICY fw_tenant_rows ON " ^ relation ^ " FOR ALL USING (true) WITH CHECK (true)";
     "CREATE POLICY fw_tenant_boundary_v1 ON " ^ relation ^
     " AS RESTRICTIVE FOR ALL USING (" ^ guard ^ ") WITH CHECK (" ^ guard ^ ")"]

  let unique t ~name columns =
    let keys = fields t.table [t.id;t.tenant] columns in
    if keys = [] then invalid_arg "empty tenant unique key";
    create_index ~unique:true ~name t.table (t.tenant :: keys)
  let reference ~child ~column ~parent =
    require_scalar column Sql_type.int64;
    let fk = fields child.table [child.id;child.tenant] [Field column] in
    "ALTER TABLE " ^ A.table_sql child.table ^ " ADD FOREIGN KEY (" ^ column_list (child.tenant :: fk) ^
    ") REFERENCES " ^ A.table_sql parent.table ^ " (" ^ column_list [parent.tenant;parent.id] ^ ")"

  let grants ~login t =
    if String.starts_with ~prefix:"pg_" login || List.mem login ["public";"current_user";"current_role";"session_user"] then
      invalid_arg "tenant grants require a named login";
    let role = quote login and relation = A.table_sql t.table in
    let readable = List.sort_uniq String.compare (t.id :: t.tenant :: t.inserts @ t.updates) in
    ["GRANT USAGE ON SCHEMA public TO " ^ role;
     "GRANT SELECT, UPDATE (lock_slot) ON " ^ binding_sql ^ " TO " ^ role;
     "GRANT SELECT (" ^ column_list readable ^ "), INSERT (" ^ column_list (t.tenant :: t.inserts) ^
     "), DELETE ON " ^ relation ^ " TO " ^ role] @
    (match t.updates with [] -> [] | updates ->
      ["GRANT UPDATE (" ^ column_list updates ^ ") ON " ^ relation ^ " TO " ^ role])
end

module Shared_tenant_v1 = struct
  (* These versioned actions are applied in one owner transaction. Only the
     designated database roles receive schema usage and function execution. *)
  let authority = [
    "CREATE SCHEMA fw_shared";
    "REVOKE ALL ON SCHEMA fw_shared FROM PUBLIC";
    {|CREATE TABLE fw_shared.deployment (
      singleton boolean PRIMARY KEY CHECK (singleton), instance uuid NOT NULL DEFAULT pg_catalog.gen_random_uuid(),
      data_role oid UNIQUE, issuer_role oid UNIQUE, CHECK (data_role <> issuer_role))|};
    "INSERT INTO fw_shared.deployment(singleton) VALUES (true)";
    {|CREATE TABLE fw_shared.members (
      account_id bigint NOT NULL REFERENCES public.fw_accounts(id),
      tenant_id bigint NOT NULL REFERENCES public.fw_tenants(id),
      can_change boolean NOT NULL, PRIMARY KEY (account_id, tenant_id))|};
    {|CREATE TABLE fw_shared.slots (
      slot smallint PRIMARY KEY CHECK (slot BETWEEN 1 AND 16),
      target_xid xid8 UNIQUE, target_pid integer, actor bigint, tenant bigint, changing boolean)|};
    "INSERT INTO fw_shared.slots(slot) SELECT pg_catalog.generate_series(1,16)";
    {|CREATE FUNCTION fw_shared.login_ok(expected oid, expected_name name) RETURNS boolean
      LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $fn$
      SELECT EXISTS (SELECT FROM pg_catalog.pg_roles AS r WHERE r.oid=expected
        AND r.rolname=expected_name AND r.rolname=SESSION_USER AND r.rolcanlogin
        AND NOT (r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls)
        AND pg_catalog.has_database_privilege(r.oid,pg_catalog.current_database(),'CONNECT')
        AND NOT pg_catalog.has_schema_privilege(r.oid,'fw_shared','CREATE')
        AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members AS m WHERE m.member=r.oid)
        AND NOT EXISTS (SELECT FROM pg_catalog.pg_class AS c JOIN pg_catalog.pg_namespace AS n ON n.oid=c.relnamespace
          WHERE n.nspname='fw_shared' AND c.relkind='r' AND
          (pg_catalog.has_table_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
           OR pg_catalog.has_any_column_privilege(r.oid,c.oid,'SELECT,INSERT,UPDATE,REFERENCES')))
        AND NOT pg_catalog.has_column_privilege(r.oid,'public.fw_accounts','verifier','SELECT')
        AND NOT EXISTS (SELECT FROM (VALUES ('public.fw_accounts'::regclass,'lock_slot'),
          ('public.fw_sessions'::regclass,'recipient_lock'),('public.fw_session_gate'::regclass,'floor_ms'),
          ('public.fw_tenants'::regclass,'')) AS auth(rel,allowed)
          WHERE pg_catalog.has_table_privilege(r.oid,auth.rel,'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
             OR pg_catalog.has_any_column_privilege(r.oid,auth.rel,'INSERT,REFERENCES')
             OR EXISTS (SELECT FROM pg_catalog.pg_attribute a WHERE a.attrelid=auth.rel AND a.attnum>0
               AND NOT a.attisdropped AND (r.rolname<>'framework_tenant_shared' OR a.attname<>auth.allowed)
               AND pg_catalog.has_column_privilege(r.oid,auth.rel,a.attnum,'UPDATE'))))
      $fn$|};
    {|CREATE FUNCTION fw_shared.context() RETURNS uuid
      LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $fn$
      SELECT d.instance FROM fw_shared.deployment AS d
      WHERE fw_shared.login_ok(d.data_role,'framework_tenant_shared')
      $fn$|};
    {|CREATE FUNCTION fw_shared.issue(instance_id uuid, target integer, tx xid8, account_id bigint,
      tenant_id bigint, wants_change boolean) RETURNS smallint
      LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $fn$
      DECLARE data_oid oid; chosen smallint;
      BEGIN
        SELECT d.data_role INTO data_oid FROM fw_shared.deployment AS d
        WHERE d.instance=instance_id AND fw_shared.login_ok(d.issuer_role,'framework_tenant_issuer');
        IF data_oid IS NULL OR target=pg_backend_pid() OR account_id<=0 OR tenant_id<=0
          OR NOT EXISTS (SELECT FROM pg_stat_activity a JOIN pg_locks l ON l.pid=a.pid
            WHERE a.pid=target AND a.usesysid=data_oid AND a.datname=current_database()
            AND l.locktype='transactionid' AND l.mode='ExclusiveLock' AND l.granted
            AND l.transactionid=tx::xid)
          OR pg_xact_status(tx) IS DISTINCT FROM 'in progress' THEN RETURN -1; END IF;
        SELECT s.slot INTO chosen FROM fw_shared.slots s
        WHERE s.target_xid IS NULL OR pg_xact_status(s.target_xid) IS DISTINCT FROM 'in progress'
        ORDER BY s.slot LIMIT 1 FOR UPDATE SKIP LOCKED;
        IF chosen IS NULL THEN RETURN 0; END IF;
        UPDATE fw_shared.slots SET target_pid=target,target_xid=tx,actor=account_id,tenant=tenant_id,
          changing=wants_change WHERE slot=chosen;
        RETURN chosen;
      END $fn$|};
    {|CREATE FUNCTION fw_shared.current_tenant(wants_change boolean) RETURNS bigint
      LANGUAGE sql VOLATILE SECURITY DEFINER SET search_path=pg_catalog,pg_temp AS $fn$
      SELECT m.tenant_id FROM fw_shared.deployment d, fw_shared.slots s
      JOIN fw_shared.members m ON (m.account_id,m.tenant_id)=(s.actor,s.tenant)
      WHERE fw_shared.login_ok(d.data_role,'framework_tenant_shared')
        AND s.target_pid=pg_backend_pid() AND s.target_xid=pg_current_xact_id_if_assigned()
        AND (NOT wants_change OR (s.changing AND m.can_change))
      FOR SHARE OF m
      $fn$|};
    "REVOKE ALL ON ALL FUNCTIONS IN SCHEMA fw_shared FROM PUBLIC";
    "REVOKE ALL ON ALL TABLES IN SCHEMA fw_shared FROM PUBLIC";
  ]
  let provision = [
    {|UPDATE fw_shared.deployment SET data_role='framework_tenant_shared'::pg_catalog.regrole,
      issuer_role='framework_tenant_issuer'::pg_catalog.regrole WHERE data_role IS NULL AND issuer_role IS NULL|};
    "GRANT USAGE ON SCHEMA fw_shared,public TO framework_tenant_shared,framework_tenant_issuer";
    "GRANT EXECUTE ON FUNCTION fw_shared.context(),fw_shared.current_tenant(boolean) TO framework_tenant_shared";
    "GRANT EXECUTE ON FUNCTION fw_shared.issue(uuid,integer,xid8,bigint,bigint,boolean) TO framework_tenant_issuer";
    "GRANT SELECT (id,active,generation,credential_revision), UPDATE (lock_slot) ON public.fw_accounts TO framework_tenant_shared";
    "GRANT SELECT (gate_key,version,capacity,physical,floor_ms), UPDATE (floor_ms) ON public.fw_session_gate TO framework_tenant_shared";
    {|GRANT SELECT (id,session_digest,csrf_digest,account_id,generation,revision,opened_ms,observed_ms,idle_end_ms,absolute_end_ms),
      UPDATE (recipient_lock) ON public.fw_sessions TO framework_tenant_shared|};
  ]
  let protect (t : Tenant_v1.t) =
    let relation = A.table_sql t.table in
    let scoped change = Tenant_v1.quote t.tenant ^ " = (SELECT fw_shared.current_tenant(" ^ change ^ "))" in
    let policy op tail = "CREATE POLICY fw_shared_" ^ op ^ " ON " ^ relation ^
      " AS RESTRICTIVE FOR " ^ String.uppercase_ascii op ^ " " ^ tail in
    ["ALTER TABLE " ^ relation ^ " ADD UNIQUE (" ^ Tenant_v1.column_list [t.tenant;t.id] ^ ")";
     "ALTER TABLE " ^ relation ^ " ENABLE ROW LEVEL SECURITY";
     "ALTER TABLE " ^ relation ^ " FORCE ROW LEVEL SECURITY";
     "CREATE POLICY fw_shared_rows ON " ^ relation ^ " FOR ALL USING (true) WITH CHECK (true)";
     policy "all" ("USING (" ^ scoped "false" ^ ") WITH CHECK (" ^ scoped "false" ^ ")");
     policy "insert" ("WITH CHECK (" ^ scoped "true" ^ ")");
     policy "update" ("USING (" ^ scoped "true" ^ ") WITH CHECK (" ^ scoped "true" ^ ")");
     policy "delete" ("USING (" ^ scoped "true" ^ ")")]
  let table_grants ~delete (t : Tenant_v1.t) =
    let relation = A.table_sql t.table in
    let cols = Tenant_v1.column_list in
    let readable = List.sort_uniq String.compare (t.id :: t.tenant :: t.inserts @ t.updates) in
    ["GRANT SELECT (" ^ cols readable ^ "), INSERT (" ^ cols (t.tenant :: t.inserts) ^ ")" ^
     (if delete then ", DELETE" else "") ^ " ON " ^
     relation ^ " TO framework_tenant_shared"] @
    (match t.updates with [] -> [] | updates ->
      ["GRANT UPDATE (" ^ cols updates ^ ") ON " ^ relation ^ " TO framework_tenant_shared"])
  let read_grants (t : Tenant_v1.t) fields =
    let names = Tenant_v1.fields t.table [] fields in
    let columns = List.sort_uniq String.compare (t.id :: t.tenant :: names) in
    ["GRANT SELECT (" ^ Tenant_v1.column_list columns ^ ") ON " ^
     A.table_sql t.table ^ " TO framework_tenant_shared"]

  let grants t = table_grants ~delete:true t
  let soft_delete_grants t history =
    if Model_v1.table history <> Tenant_v1.table t || not (Model_v1.soft_delete history) then
      invalid_arg "shared soft deletion grants require matching history";
    table_grants ~delete:false t @ [Model_v1.read_grant ~login:"framework_tenant_shared" history;
      Model_v1.tombstone_grant ~login:"framework_tenant_shared" history]
end

module Cache_outbox_v2 = struct
  let isolate = [
    "LOCK TABLE public.fw_cache_outbox_gate,public.fw_cache_invalidations IN ACCESS EXCLUSIVE MODE";
    {|DO $fw$
BEGIN
  IF NOT EXISTS (SELECT FROM public.fw_cache_outbox_gate WHERE gate=1 AND pending=0)
      OR EXISTS (SELECT FROM public.fw_cache_invalidations) THEN
    RAISE EXCEPTION 'Drain the legacy cache outbox before enabling producer isolation' USING ERRCODE='55000';
  END IF;
END
$fw$|};
    "CREATE SCHEMA fw_cache_dispatch";
    "REVOKE ALL ON SCHEMA fw_cache_dispatch FROM PUBLIC";
    {|CREATE TABLE fw_cache_dispatch.producers (
  login_name text COLLATE pg_catalog."C" PRIMARY KEY,
  login_oid bigint NOT NULL UNIQUE CHECK (login_oid > 0),
  namespace text COLLATE pg_catalog."C" NOT NULL
    CHECK (namespace OPERATOR(pg_catalog.~) $grammar$\A[a-z0-9_-]{1,64}\Z$grammar$)
)|};
    "ALTER TABLE public.fw_cache_outbox_gate ADD COLUMN producer_scope_v2 boolean NOT NULL DEFAULT true CHECK (producer_scope_v2), ADD COLUMN lock_slot boolean NOT NULL DEFAULT false CHECK (NOT lock_slot)";
    "ALTER TABLE public.fw_cache_invalidations ADD COLUMN producer_oid bigint NOT NULL CHECK (producer_oid > 0)";
    {|CREATE FUNCTION fw_cache_dispatch.protect_gate() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp
AS $fw$
BEGIN
  IF CURRENT_USER <> (SELECT pg_catalog.pg_get_userbyid(c.relowner) FROM pg_catalog.pg_class c WHERE c.oid=TG_RELID) THEN
    RAISE EXCEPTION 'Cache backlog changes require the outbox owner' USING ERRCODE='42501';
  END IF;
  IF TG_OP='DELETE' THEN RETURN OLD; END IF;
  IF TG_OP='TRUNCATE' THEN RETURN NULL; END IF;
  RETURN NEW;
END
$fw$|};
    "REVOKE ALL ON FUNCTION fw_cache_dispatch.protect_gate() FROM PUBLIC";
    "CREATE TRIGGER protect_cache_outbox_gate BEFORE UPDATE OF pending,gate,cache_gate,producer_scope_v2 OR DELETE OR INSERT ON public.fw_cache_outbox_gate FOR EACH ROW EXECUTE FUNCTION fw_cache_dispatch.protect_gate()";
    "CREATE TRIGGER protect_cache_outbox_truncate BEFORE TRUNCATE ON public.fw_cache_outbox_gate FOR EACH STATEMENT EXECUTE FUNCTION fw_cache_dispatch.protect_gate()";
    {|CREATE FUNCTION fw_cache_dispatch.immutable_record() RETURNS trigger
LANGUAGE plpgsql SECURITY INVOKER SET search_path=pg_catalog,pg_temp
AS $fw$
BEGIN
  RAISE EXCEPTION 'Cache outbox records require delivery acknowledgment' USING ERRCODE='42501';
END
$fw$|};
    "REVOKE ALL ON FUNCTION fw_cache_dispatch.immutable_record() FROM PUBLIC";
    "CREATE TRIGGER immutable_cache_outbox_record BEFORE UPDATE ON public.fw_cache_invalidations FOR EACH ROW EXECUTE FUNCTION fw_cache_dispatch.immutable_record()";
    "CREATE TRIGGER immutable_cache_outbox_truncate BEFORE TRUNCATE ON public.fw_cache_invalidations FOR EACH STATEMENT EXECUTE FUNCTION fw_cache_dispatch.immutable_record()";
    {|CREATE FUNCTION fw_cache_dispatch.live_producer() RETURNS bigint
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=pg_catalog,pg_temp
RETURN (
  SELECT r.oid::bigint FROM pg_catalog.pg_roles r
  WHERE r.rolname=SESSION_USER AND r.rolcanlogin
    AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication)
    AND pg_catalog.has_database_privilege(r.oid,pg_catalog.current_database(),'CONNECT')
    AND pg_catalog.has_column_privilege(r.oid,'public.fw_cache_invalidations','address','INSERT')
)|};
    "REVOKE ALL ON FUNCTION fw_cache_dispatch.live_producer() FROM PUBLIC";
    {|CREATE FUNCTION fw_cache_dispatch.admit() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $fw$
DECLARE actor bigint; allowed_namespace text;
BEGIN
  IF NEW.producer_oid IS NOT NULL OR NEW.address IS NULL OR
      NOT (NEW.address COLLATE pg_catalog."C"
        OPERATOR(pg_catalog.~) $grammar$\A[a-z0-9_-]{1,64}:[tbi]:[a-z0-9_-]{1,96}\Z$grammar$) THEN
    RAISE EXCEPTION 'Cache outbox producer is not authorized' USING ERRCODE='42501';
  END IF;
  SELECT p.login_oid,p.namespace INTO actor,allowed_namespace
    FROM fw_cache_dispatch.producers p
   WHERE p.login_name=SESSION_USER::text
     AND p.login_oid=fw_cache_dispatch.live_producer()
   FOR SHARE OF p;
  IF actor IS NULL OR allowed_namespace COLLATE pg_catalog."C" <>
      pg_catalog.split_part(NEW.address,':',1) COLLATE pg_catalog."C" THEN
    RAISE EXCEPTION 'Cache outbox producer is not authorized' USING ERRCODE='42501';
  END IF;
  PERFORM 1 FROM public.fw_cache_outbox_gate WHERE gate=1 FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Cache outbox gate is absent' USING ERRCODE='55000';
  END IF;
  IF fw_cache_dispatch.live_producer() IS DISTINCT FROM actor THEN
    RAISE EXCEPTION 'Cache outbox producer is not authorized' USING ERRCODE='42501';
  END IF;
  UPDATE public.fw_cache_outbox_gate SET pending=pending+1 WHERE gate=1 AND pending<256;
  IF NOT FOUND THEN RETURN NULL; END IF;
  NEW.producer_oid := actor;
  RETURN NEW;
END
$fw$|};
    "REVOKE ALL ON FUNCTION fw_cache_dispatch.admit() FROM PUBLIC";
    "CREATE TRIGGER admit_scoped_cache_invalidation BEFORE INSERT ON public.fw_cache_invalidations FOR EACH ROW EXECUTE FUNCTION fw_cache_dispatch.admit()";
    {|CREATE FUNCTION fw_cache_dispatch.acknowledge() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog,pg_temp
AS $fw$
BEGIN
  IF NOT pg_catalog.has_table_privilege(SESSION_USER,'public.fw_cache_invalidations','DELETE') THEN
    RAISE EXCEPTION 'Cache outbox worker is not authorized' USING ERRCODE='42501';
  END IF;
  UPDATE public.fw_cache_outbox_gate SET pending=pending-1 WHERE gate=1 AND pending>0;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Cache outbox accounting does not match its records' USING ERRCODE='55000';
  END IF;
  RETURN NULL;
END
$fw$|};
    "REVOKE ALL ON FUNCTION fw_cache_dispatch.acknowledge() FROM PUBLIC";
    "CREATE TRIGGER acknowledge_scoped_cache_invalidation AFTER DELETE ON public.fw_cache_invalidations FOR EACH ROW EXECUTE FUNCTION fw_cache_dispatch.acknowledge()";
    "ALTER TABLE public.fw_cache_outbox_gate ENABLE ALWAYS TRIGGER protect_cache_outbox_gate, ENABLE ALWAYS TRIGGER protect_cache_outbox_truncate";
    "ALTER TABLE public.fw_cache_invalidations ENABLE ALWAYS TRIGGER immutable_cache_outbox_record, ENABLE ALWAYS TRIGGER immutable_cache_outbox_truncate, ENABLE ALWAYS TRIGGER admit_scoped_cache_invalidation, ENABLE ALWAYS TRIGGER acknowledge_scoped_cache_invalidation";
  ]

  let login_name login =
    let login = Identifier.name (Identifier.make login) in
    if String.starts_with ~prefix:"pg_" login ||
       List.mem login ["public";"current_user";"current_role";"session_user"] then
      invalid_arg "cache outbox requires a named runtime role";
    login

  let enroll ~login ~namespace =
    let login = login_name login in
    if String.length namespace < 1 || String.length namespace > 64 ||
       not (String.for_all (function 'a'..'z' | '0'..'9' | '-' | '_' -> true | _ -> false) namespace)
    then invalid_arg "invalid cache namespace";
    Printf.sprintf {|DO $fw$
BEGIN
  INSERT INTO fw_cache_dispatch.producers(login_name,login_oid,namespace)
  SELECT r.rolname::text,r.oid::bigint,'%s' FROM pg_catalog.pg_roles r
  WHERE r.rolname='%s' AND r.rolcanlogin
    AND NOT (r.rolsuper OR r.rolbypassrls OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Cache outbox enrollment requires a safe login' USING ERRCODE='55000';
  END IF;
END
$fw$|} namespace login

  let revoke ~login =
    "DELETE FROM fw_cache_dispatch.producers WHERE login_name='" ^ login_name login ^ "'"
end
