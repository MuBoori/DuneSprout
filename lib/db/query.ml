module Q = Caqti.Template.Query
module R = Caqti.Template.Request
module M = Caqti.Template.Row_mult
type table = Identifier.t
type 'a column = { table : table; name : Identifier.t; scalar : 'a Sql_type.scalar }
module Key = struct
  type kind = Identity | Unique
  type 'a t = { column : 'a column; kind : kind }
  let identity column =
    if Sql_type.Adapter.descriptor column.scalar <> Sql_type.Adapter.descriptor Sql_type.int64 then
      invalid_arg "identity requires a non-null int64 column";
    {column; kind = Identity}
  let unique column =
    if Sql_type.Adapter.nullable column.scalar then invalid_arg "unique key must be non-null";
    {column; kind = Unique}
end
type projected_field = Column : 'a column * Identifier.t option -> projected_field
type 'a row = { columns : projected_field list; codec : 'a Sql_type.t; wire : int }
type ('k, 'r) locked_read = {
  key_column : 'k column;
  projection : string;
  result_codec : 'r Sql_type.t;
}
type ('p, 'a) param = { index : int; scalar : 'a Sql_type.scalar }
type binding = int * Sql_type.Adapter.descriptor
type fragment = { text : string; cursor_text : string option; query : int -> Q.t }
type 'p predicate = { cost : int; fragment : fragment; tables : table list; params : binding list }
type 'p assignment = { column_table : table; column_name : Identifier.t; parameter : binding }
type order = { order_table : table; order_column : Identifier.t; direction : [ `Asc | `Desc ] }
type ('p, 'r, +'m) t = {
  table_name : table; sources : table list; sql : string; cursor_sql : string option;
  request : ('p, 'r, 'm) R.t; is_mutation : bool;
}
let table = Identifier.make
let table_sql table = "\"public\"." ^ Identifier.quoted table
let column table name scalar = {table; name = Identifier.make name; scalar}
let with_label expression label = match label with
  | None -> expression
  | Some name -> expression ^ " AS " ^ Identifier.quoted name

let projections ?alias ?(labels=true) columns =
  List.map (fun (Column (col, label)) ->
    let name = Identifier.quoted col.name in
    let source = match alias with None -> name | Some table -> Identifier.quoted table ^ "." ^ name in
    let expression = Sql_type.Adapter.projection col.scalar source in
    if labels then with_label expression label else expression) columns
let projected column label = {columns = [Column (column, label)];
  codec = Sql_type.scalar column.scalar; wire = Sql_type.Adapter.wire_bytes column.scalar}
let field column = projected column None
let field_as column ~alias = projected column (Some (Identifier.make alias))
let pair a b = {columns = a.columns @ b.columns; codec = Sql_type.pair a.codec b.codec; wire = a.wire + b.wire}
let param scalar = {index = 0; scalar}
let left value = {index = value.index; scalar = value.scalar}
let right left_type value = {index = Sql_type.Adapter.width left_type + value.index; scalar = value.scalar}

module Params = struct
  type ('all, 'part, 'arguments, 'result) t = {
    codec : 'part Sql_type.t;
    apply : int -> 'arguments -> 'result;
  }

  let last scalar =
    {codec = Sql_type.scalar scalar; apply = fun index build -> build {index;scalar}}

  let ( @: ) scalar rest =
    {codec = Sql_type.pair (Sql_type.scalar scalar) rest.codec;
     apply = fun index build -> rest.apply (index + 1) (build {index;scalar})}

  let build layout f = layout.apply 0 (f layout.codec)
end

let literal text = {text; cursor_text=None; query = (fun _ -> Q.lit text)}
let parameter index = {text = "$" ^ string_of_int (index + 1); cursor_text=None;
                       query = (fun offset -> Q.param (index + offset))}
let concat separator fragments =
  let render f = String.concat separator (List.map f fragments) in
  let text = render (fun fragment -> fragment.text) in
  let cursor_text =
    if List.exists (fun fragment -> Option.is_some fragment.cursor_text) fragments then
      Some (render (fun fragment -> Option.value ~default:fragment.text fragment.cursor_text))
    else None in
  {text; cursor_text; query = (fun offset -> Q.concat ~sep:separator (List.map (fun f -> f.query offset) fragments))}
let check_column_param (column : 'a column) (value : ('p, 'a) param) =
  let descriptor = Sql_type.Adapter.descriptor value.scalar in
  if descriptor <> Sql_type.Adapter.descriptor column.scalar then
    invalid_arg "query parameter descriptor must match its column";
  value.index, descriptor
let predicate_budget = 64

let comparison operator column value =
  let binding = check_column_param column value in
  {cost = 1; fragment = concat "" [literal (Identifier.quoted column.name ^ operator); parameter value.index];
   tables = [column.table]; params = [binding]}
let equal (column : 'a column) value =
  let operator = if Sql_type.Adapter.nullable column.scalar then " IS NOT DISTINCT FROM " else " = " in
  comparison operator column value
let not_equal (column : 'a column) value =
  let operator = if Sql_type.Adapter.nullable column.scalar then " IS DISTINCT FROM " else " <> " in
  comparison operator column value
module Jsonb = struct
  type source = Source : 'a column -> source
  let required (column : Jsonb.t column) = Source column
  let optional (column : Jsonb.t option column) = Source column
  let predicate (Source column) value fragments =
    let subject = literal (Identifier.quoted column.name) in
    let argument = parameter value.index in
    {cost = 1; tables = [column.table]; params = [value.index, Sql_type.Adapter.descriptor value.scalar];
     fragment = concat "" (fragments subject argument)}
  let has_key (Source column as source) (key : (_,Jsonb.key) param) =
    let current = predicate source key (fun subject arg ->
      [subject; literal " OPERATOR(pg_catalog.?) CAST("; arg; literal " AS pg_catalog.text)"]) in
    (* Preserve exactly the previous portable cursor context for this typed
       predicate. Only the new indexable operator is used in the request. *)
    let legacy = Printf.sprintf "pg_catalog.jsonb_exists(%s, CAST(%s AS pg_catalog.text))"
      (Identifier.quoted column.name) (parameter key.index).text in
    {current with fragment={current.fragment with cursor_text=Some legacy}}
  let compare operator column (value : (_,Jsonb.t) param) =
    predicate column value (fun subject arg ->
      [subject; literal operator; literal "CAST("; arg; literal " AS pg_catalog.jsonb)"])
  let contains column value = compare " OPERATOR(pg_catalog.@>) " column value
  let contained_by column value = compare " OPERATOR(pg_catalog.<@) " column value
end

module Text = struct
  type source = Source : 'a column -> source
  type mode = Prefix | Substring
  let required (column : string column) = Source column
  let optional (column : string option column) = Source column

  let matches (Source column) ~mode (term : (_, string) param) =
    let fn, suffix = match mode with
      | Prefix -> "pg_catalog.starts_with", ")"
      | Substring -> "pg_catalog.strpos", ") OPERATOR(pg_catalog.>) 0" in
    let prefix = fn ^ "(" ^ Identifier.quoted column.name ^ " COLLATE pg_catalog.\"C\", " in
    {cost = 1; tables = [column.table]; params = [term.index, Sql_type.Adapter.descriptor term.scalar];
     fragment = concat "" [literal prefix; parameter term.index; literal suffix]}

  type 'p part = Literal of ('p, string) param | Any_char | Any_string

  let like ?(case_sensitive=false) (Source column) parts =
    if List.compare_length_with parts 16 > 0 then invalid_arg "LIKE accepts up to 16 parts";
    let rec compile bytes bindings fragments = function
      | [] ->
          let pattern = match fragments with
            | [] -> literal "''"
            | _ -> concat " OPERATOR(pg_catalog.||) " (List.rev fragments) in
          let operator = if case_sensitive then "~~" else "~~*" in
          let subject = Identifier.quoted column.name ^ " COLLATE pg_catalog.\"C\"" in
          {cost=max 1 (List.length parts); tables=[column.table]; params=List.rev bindings;
           fragment=concat "" [literal (subject ^ " OPERATOR(pg_catalog." ^ operator ^ ") ");
                               literal "pg_catalog.like_escape(("; pattern; literal "), '!')"]}
      | Any_char :: rest -> compile bytes bindings (literal "'_'" :: fragments) rest
      | Any_string :: rest -> compile bytes bindings (literal "'%'" :: fragments) rest
      | Literal value :: rest ->
          let bound = match Sql_type.Adapter.text_bound value.scalar with
            | Some n when n <= 4096 - bytes -> n
            | _ -> invalid_arg "LIKE literal parameters exceed 4096 bytes" in
          let escaped = concat "" [
            literal "pg_catalog.replace(pg_catalog.replace(pg_catalog.replace(";
            parameter value.index; literal ", '!', '!!'), '%', '!%'), '_', '!_')"] in
          let binding = value.index, Sql_type.Adapter.descriptor value.scalar in
          compile (bytes + bound) (binding :: bindings) (escaped :: fragments) rest in
    compile 0 [] [] parts

end

module Full_text = struct
  type config = Simple | English
  type mode = All_words | Phrase
  type t = {table : table; column : Identifier.t; config : config; vector : string}

  let configuration_name = function Simple -> "pg_catalog.simple" | English -> "pg_catalog.english"
  let language config = "'" ^ configuration_name config ^ "'::pg_catalog.regconfig"

  let source ~config (column : _ column) =
    let vector = "pg_catalog.to_tsvector(" ^ language config ^ ", " ^ Identifier.quoted column.name ^ ")" in
    {table=column.table; column=column.name; config; vector}
  let required ~config (column : string column) = source ~config column
  let optional ~config (column : string option column) = source ~config column

  let matches source ~mode (terms : (_, string) param) =
    (match Sql_type.Adapter.text_bound terms.scalar with
     | Some bytes when bytes <= 256 -> ()
     | _ -> invalid_arg "full-text query terms require a text bound of at most 256 bytes");
    let parser = match mode with All_words -> "plainto_tsquery" | Phrase -> "phraseto_tsquery" in
    let prefix = source.vector ^ " OPERATOR(pg_catalog.@@) pg_catalog." ^ parser ^
      "(" ^ language source.config ^ ", " in
    {cost=1; tables=[source.table]; params=[terms.index, Sql_type.Adapter.descriptor terms.scalar];
     fragment=concat "" [literal prefix; parameter terms.index; literal ")"]}
end

type column_comparison = [ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ]
let comparison_operator = function
  | `Eq -> "=" | `Ne -> "<>" | `Lt -> "<" | `Le -> "<=" | `Gt -> ">" | `Ge -> ">="

let compare_columns (left : 'a column) (op : column_comparison) (right : 'a column) =
  if left.table <> right.table then invalid_arg "column comparison requires a single table";
  if Sql_type.Adapter.descriptor left.scalar <> Sql_type.Adapter.descriptor right.scalar then
    invalid_arg "column comparison requires matching scalar descriptors";
  let sql = String.concat " " [Identifier.quoted left.name; comparison_operator op; Identifier.quoted right.name] in
  {cost = 1; fragment = literal sql; tables = [left.table]; params = []}

type ordering_comparison = Lt | Le | Gt | Ge
let compare_value column op value =
  let sql = match op with Lt -> " < " | Le -> " <= " | Gt -> " > " | Ge -> " >= " in
  comparison sql column value
let one_of (column : 'a column) values =
  if Sql_type.Adapter.nullable column.scalar || values = [] || List.compare_length_with values predicate_budget > 0 then
    invalid_arg "one_of requires a non-null column and 1..64 parameters";
  let bindings = List.map (check_column_param column) values in
  let placeholders = List.map (fun value -> parameter value.index) values in
  {cost = List.length bindings;
   fragment = concat "" [literal (Identifier.quoted column.name ^ " IN ("); concat ", " placeholders; literal ")"];
   tables = [column.table]; params = bindings}
let at_or_before (column : Db_time.t column) value =
  if Sql_type.Adapter.descriptor column.scalar <> Sql_type.Adapter.descriptor Db_time.scalar then
    invalid_arg "at_or_before requires a non-null time column";
  comparison " <= " column value
let null_test operator column =
  {cost = 1; fragment = literal (Identifier.quoted column.name ^ operator);
   tables = [column.table]; params = []}
let is_null column = null_test " IS NULL" column
let is_not_null column = null_test " IS NOT NULL" column
let combine operator a b =
  let cost = a.cost + b.cost in
  if cost > predicate_budget then invalid_arg "predicate exceeds 64 units";
  {cost; fragment = concat "" [literal "("; a.fragment; literal operator; b.fragment; literal ")"];
   tables = a.tables @ b.tables; params = a.params @ b.params}
let and_ a b = combine " AND " a b
let or_ a b = combine " OR " a b
let not_ predicate =
  if predicate.cost >= predicate_budget then invalid_arg "negated predicate exceeds budget";
  {predicate with cost = predicate.cost + 1;
                  fragment = concat "" [literal "NOT ("; predicate.fragment; literal ")"]}
let between column ~lower ~upper =
  and_ (compare_value column Ge lower) (compare_value column Le upper)
let between_columns column ~lower ~upper =
  and_ (compare_columns column `Ge lower) (compare_columns column `Le upper)
let all = {cost = 1; fragment = literal "TRUE"; tables = []; params = []}
let soft_delete_column = Identifier.make "fw_deleted_ms"
let set column value =
  if column.name = soft_delete_column then invalid_arg "soft deletion metadata is repository-managed";
  {column_table = column.table; column_name = column.name; parameter = check_column_param column value}
let ordered column direction = {order_table = column.table; order_column = column.name; direction}
let index_term order =
  Identifier.quoted order.order_column ^ (match order.direction with `Asc -> " ASC" | `Desc -> " DESC")
let order_sql order =
  (* ORDER BY resolves an unqualified output label before an input column. *)
  table_sql order.order_table ^ "." ^ index_term order
let asc column = ordered column `Asc
let desc column = ordered column `Desc
let same_table table tables =
  if not (List.for_all ((=) table) tables) then invalid_arg "mixed-table queries require a reviewed join API"
let check_params params bindings =
  let descriptors = Array.of_list (Sql_type.Adapter.descriptors params) in
  let width = Array.length descriptors in
  if width > 64 || List.sort_uniq Int.compare (List.map fst bindings) <> List.init width Fun.id then
    invalid_arg "query parameters must exactly match the declared tuple";
  List.iter (fun (index, descriptor) ->
    if descriptor <> descriptors.(index) then
      invalid_arg "query parameter descriptor must match its declared position") bindings
let check_result_budget width wire count =
  if width > 32 || wire > 1048576 / count then invalid_arg "query result exceeds wire budget"

let check_row table row count =
  same_table table (List.map (fun (Column (col, _)) -> col.table) row.columns);
  check_result_budget (List.length row.columns) row.wire count
let lock_key (key : _ Key.t) row =
  let column = key.column in
  check_row column.table row 2;
  {key_column = column; projection = String.concat ", " (projections row.columns); result_codec = row.codec}
let make_with_codec ?sources ~table ~is_mutation params row_codec mult fragment =
  let prepared = fragment.query 0 in
  {table_name = table; sources = Option.value ~default:[table] sources;
   sql = fragment.text; cursor_sql = fragment.cursor_text; is_mutation;
   request = R.create R.Dynamic (Sql_type.Adapter.caqti params, row_codec, mult)
       (fun _ -> prepared)}
let make ?sources ~table ~is_mutation params row mult fragment =
  make_with_codec ?sources ~table ~is_mutation params (Sql_type.Adapter.caqti row) mult fragment
type ('p, 'r) skip_locked_one = Skip_locked_one of ('p, 'r, [`Zero | `One]) R.t

let check_selection_clauses table where order_by limit =
  if limit < 1 || limit > 1000 then invalid_arg "select limit must be 1..1000";
  if List.compare_length_with order_by 32 > 0 then invalid_arg "ordering exceeds 32 terms";
  same_table table (where.tables @ List.map (fun order -> order.order_table) order_by)

let check_selection table row where order_by limit =
  check_selection_clauses table where order_by limit;
  check_row table row limit

let selection_sql table columns where order_by limit =
  let ordering = match order_by with [] -> "" | orders -> " ORDER BY " ^ String.concat ", " (List.map order_sql orders) in
  concat "" [
    literal ("SELECT " ^ String.concat ", " columns ^ " FROM " ^ table_sql table ^ " WHERE ");
    where.fragment; literal (ordering ^ " LIMIT " ^ string_of_int limit)]

let selection ?(skip_locked=false) table params row where order_by limit mult =
  check_selection table row where order_by limit;
  check_params params where.params;
  let select = selection_sql table (projections row.columns) where order_by limit in
  let statement = if skip_locked then concat "" [select;literal " FOR UPDATE SKIP LOCKED"] else select in
  make ~table ~is_mutation:false params row.codec mult statement
let first_available ~table ~params row ~where ~order_by =
  if order_by = [] then invalid_arg "first_available requires an ordering";
  let query = selection ~skip_locked:true table params row where order_by 1 M.zero_or_one in
  Skip_locked_one query.request
let select table ~params row ~where ~order_by ~limit = selection table params row where order_by limit M.zero_or_more
let find table ~params row ~where = selection table params row where [] 2 M.zero_or_one
let filtered_source ?(extra_params=[]) table params predicate =
  same_table table predicate.tables;
  check_params params (extra_params @ predicate.params);
  concat "" [literal (" FROM " ^ table_sql table ^ " WHERE "); predicate.fragment]

let count_expression table ~params ~where expression =
  let source = filtered_source table params where in
  make ~table ~is_mutation:false params (Sql_type.scalar Sql_type.int64) M.one
    (concat "" [literal ("SELECT pg_catalog.count(" ^ expression ^ ")"); source])

let count table ~params ~where = count_expression table ~params ~where "*"

let count_column table ~params ~(column : _ column) ~distinct ~where =
  same_table table [column.table];
  let name = table_sql table ^ "." ^ Identifier.quoted column.name in
  count_expression table ~params ~where (if distinct then "DISTINCT " ^ name else name)

module Integer = struct
  type _ kind = Int : int kind | Int32 : int32 kind | Int64 : int64 kind
  type source = Source : 'a column -> source

  let required : type a. a kind -> a column -> source = fun _ column -> Source column
  let optional : type a. a kind -> a option column -> source = fun _ column -> Source column
end

module Decimal = struct
  module Row = Caqti.Template.Row_type
  type t = string
  let to_string value = value
  let max_bytes = 64

  let validate text =
    let invalid = Error "invalid bounded decimal aggregate" in
    let length = String.length text in
    if length = 0 || length > max_bytes then invalid else
    let rec end_digits i =
      if i = length then i else
      match text.[i] with '0'..'9' -> end_digits (i + 1) | _ -> i in
    let start = if text.[0] = '-' then 1 else 0 in
    let whole = end_digits start in
    if whole = start || (text.[start] = '0' && whole > start + 1) || text = "-0" then invalid
    else if whole = length then Ok text
    else if text.[whole] = '.' && whole + 1 < length && end_digits (whole + 1) = length &&
            text.[length - 1] <> '0' then Ok text
    else invalid

  let result = Row.redacted (Row.option (Row.custom ~encode:validate ~decode:validate Row.string))
end

let integer_aggregate kind table ~params ~column:(Integer.Source column) ~where =
  same_table table [column.table];
  let source = filtered_source table params where in
  let name = table_sql table ^ "." ^ Identifier.quoted column.name in
  let expression = match kind with
    | `Sum -> Printf.sprintf "pg_catalog.sum(CAST(%s AS pg_catalog.numeric))" name
    | `Avg ->
        (* The input scale keeps fractional precision even when the mean is
           close to a bigint endpoint. The integer cast itself is exact. *)
        Printf.sprintf "pg_catalog.trim_scale(pg_catalog.avg(CAST(%s AS pg_catalog.numeric(39,20))))" name in
  (* A result one byte above the decoding budget signals oversize without
     delivering the complete value to the client. SQL NULL passes through. *)
  let select = Printf.sprintf "SELECT pg_catalog.left(CAST(%s AS pg_catalog.text), %d)"
      expression (Decimal.max_bytes + 1) in
  make_with_codec ~table ~is_mutation:false params Decimal.result M.one
    (concat "" [literal select; source])

let sum table ~params ~column ~where = integer_aggregate `Sum table ~params ~column ~where
let avg table ~params ~column ~where = integer_aggregate `Avg table ~params ~column ~where

type extremum = Minimum | Maximum

let extreme_query table ~params ~(column : _ column) ~which ~where result =
  same_table table [column.table];
  let source = filtered_source table params where in
  let name = table_sql table ^ "." ^ Identifier.quoted column.name in
  let projection = Sql_type.Adapter.projection column.scalar name in
  let direction = match which with Minimum -> "ASC" | Maximum -> "DESC" in
  (* The scalar subquery yields SQL NULL for an empty set. Sorting the source
     column retains its database ordering before applying the wire bound. *)
  make ~table ~is_mutation:false params (Sql_type.scalar result) M.one
    (concat "" [literal ("SELECT (SELECT " ^ projection); source;
                literal (" ORDER BY " ^ name ^ " " ^ direction ^ " NULLS LAST LIMIT 1)")])

let extreme table ~params ~(column : _ column) ~which ~where =
  extreme_query table ~params ~column ~which ~where (Sql_type.option column.scalar)

let extreme_optional table ~params ~(column : _ option column) ~which ~where =
  extreme_query table ~params ~column ~which ~where column.scalar

let exists table ~params ~where =
  let source = filtered_source table params where in
  make ~table ~is_mutation:false params (Sql_type.scalar Sql_type.bool) M.one
    (concat "" [literal "SELECT EXISTS (SELECT 1"; source; literal ")"])

type count_comparison = [ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ]

let grouped_count ~having table ~params ~by ~where ~limit =
  if limit < 1 || limit > 1000 then invalid_arg "group limit must be 1..1000";
  if List.compare_length_with by.columns 31 > 0 then invalid_arg "group count exceeds 32 result fields";
  check_row table {by with wire = by.wire + Sql_type.Adapter.wire_bytes Sql_type.int64} limit;
  let keys = List.map (fun (Column (c, _)) -> table_sql table ^ "." ^ Identifier.quoted c.name) by.columns in
  if List.length (List.sort_uniq String.compare keys) <> List.length keys then
    invalid_arg "grouping columns must be distinct";
  let having_sql, extra_params = match having with
    | None -> literal "", []
    | Some (comparison, threshold) ->
        let operator = comparison_operator comparison in
        concat "" [literal (" HAVING pg_catalog.count(*) " ^ operator ^ " "); parameter threshold.index],
        [threshold.index, Sql_type.Adapter.descriptor Sql_type.int64] in
  let source = filtered_source ~extra_params table params where in
  let projection = String.concat ", " (projections by.columns) in
  let order = String.concat ", " (List.map (fun key -> key ^ " ASC NULLS LAST") keys) in
  let result = Sql_type.pair by.codec (Sql_type.scalar Sql_type.int64) in
  make ~table ~is_mutation:false params result M.zero_or_more (concat "" [
    literal ("SELECT " ^ projection ^ ", pg_catalog.count(*)"); source;
    literal (" GROUP BY " ^ String.concat ", " keys); having_sql;
    literal (" ORDER BY " ^ order ^ " LIMIT " ^ string_of_int limit)])

let group_count table ~params ~by ~where ~limit =
  grouped_count ~having:None table ~params ~by ~where ~limit

let group_count_having table ~params ~by ~where ~comparison ~(threshold : (_, int64) param) ~limit =
  grouped_count ~having:(Some (comparison, threshold)) table ~params ~by ~where ~limit

module Expression = struct
  type 'a t = {source : table; sql : string; scalar : 'a Sql_type.scalar; nodes : int}
  type 'a fields = {relation : table; output : string list; codec : 'a Sql_type.t; wire : int}

  let column (c : _ column) =
    {source=c.table; sql=table_sql c.table ^ "." ^ Identifier.quoted c.name; scalar=c.scalar; nodes=1}

  let check_nodes n =
    if n > 32 then invalid_arg "projection expression exceeds 32 nodes"

  let unary name scalar value =
    let nodes = value.nodes + 1 in
    check_nodes nodes;
    {source=value.source; sql="pg_catalog." ^ name ^ "(" ^ value.sql ^ ")"; scalar; nodes}

  let lower value = unary "lower" value.scalar value
  let char_length value = unary "char_length" Sql_type.int value

  let coalesce value ~fallback =
    same_table value.source [fallback.source];
    if Sql_type.Adapter.descriptor value.scalar <>
       Sql_type.Adapter.descriptor (Sql_type.option fallback.scalar) then
      invalid_arg "COALESCE requires matching scalar descriptors";
    let nodes = value.nodes + fallback.nodes + 1 in
    check_nodes nodes;
    {source=value.source;sql="COALESCE(" ^ value.sql ^ ", " ^ fallback.sql ^ ")";
     scalar=fallback.scalar;nodes}

  let field ~alias value =
    let name = Identifier.make alias in
    let sql = with_label (Sql_type.Adapter.projection value.scalar value.sql) (Some name) in
    {relation=value.source;output=[sql];codec=Sql_type.scalar value.scalar;
     wire=Sql_type.Adapter.wire_bytes value.scalar}

  let pair left right =
    same_table left.relation [right.relation];
    let wire = left.wire + right.wire in
    check_result_budget (List.length left.output + List.length right.output) wire 1;
    {relation=left.relation;output=left.output @ right.output;codec=Sql_type.pair left.codec right.codec;wire}
end

module Read = struct
  type nonrec ('p, 'r, +'m) t = ('p, 'r, 'm) t
  let find = find
  let select = select
  let count = count
  let sum = sum
  let avg = avg
  let extreme = extreme
  let extreme_optional = extreme_optional
  let count_column = count_column
  let group_count = group_count
  let group_count_having = group_count_having
  let exists = exists

  let select_expressions table ~params (fields : _ Expression.fields) ~where ~order_by ~limit =
    same_table table [fields.relation];
    check_selection_clauses table where order_by limit;
    check_result_budget (List.length fields.output) fields.wire limit;
    check_params params where.params;
    make ~table ~is_mutation:false params fields.codec M.zero_or_more
      (selection_sql table fields.output where order_by limit)

  type presence = Exists | Absent

  let related_condition
      (matching : [ `Presence of presence | `Count of [ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ] * int ])
      candidates =
    let exists presence offset =
      let test = match presence with Exists -> "EXISTS" | Absent -> "NOT EXISTS" in
      let window = if offset = 0 then "" else " LIMIT 1 OFFSET " ^ string_of_int offset in
      test ^ " (" ^ candidates ^ window ^ ")" in
    match matching with
    | `Presence presence -> exists presence 0
    | `Count (_, count) when count < 0 || count > 1000 ->
        invalid_arg "relationship count threshold must be 0 through 1000"
    | `Count (`Ge, 0) -> "TRUE"
    | `Count (`Lt, 0) -> "FALSE"
    | `Count (`Eq, 0) -> exists Absent 0
    | `Count (`Ne, 0) -> exists Exists 0
    | `Count (`Ge, count) -> exists Exists (count - 1)
    | `Count (`Gt, count) -> exists Exists count
    | `Count (`Lt, count) -> exists Absent (count - 1)
    | `Count (`Le, count) -> exists Absent count
    | `Count ((`Eq | `Ne as comparison), count) ->
        let operator = if comparison = `Eq then "=" else "<>" in
        Printf.sprintf
          "(SELECT pg_catalog.count(*) FROM (%s LIMIT %d) AS fw_matches) OPERATOR(pg_catalog.%s) %d"
          candidates (count + 1) operator count

  let select_related_columns ~matching ~outer ~inner ~params row ~where ~inner_where ~order_by ~limit =
    check_selection outer.table row where order_by limit;
    same_table inner.table inner_where.tables;
    if where.cost + inner_where.cost + 1 > predicate_budget then
      invalid_arg "related query exceeds the predicate budget";
    check_params params (where.params @ inner_where.params);
    (* Resolve the inner filter in an independent scope. PostgreSQL must reject
       a missing inner field even when the outer relation has that name. *)
    let inner_keys = concat "" [
      literal ("WITH fw_related AS NOT MATERIALIZED (SELECT " ^ Identifier.quoted inner.name ^
        " AS fw_key FROM " ^ table_sql inner.table ^ " WHERE ");
      inner_where.fragment; literal ") "] in
    let candidates = "SELECT 1 FROM fw_related WHERE fw_related.fw_key OPERATOR(pg_catalog.=) " ^
      table_sql outer.table ^ "." ^ Identifier.quoted outer.name in
    let correlation = related_condition matching candidates in
    let filter = {where with fragment=concat "" [literal "(";where.fragment;
      literal (") AND " ^ correlation)]} in
    let sources = List.sort_uniq Stdlib.compare [outer.table;inner.table] in
    make ~sources ~table:outer.table ~is_mutation:false params row.codec M.zero_or_more
      (concat "" [inner_keys;selection_sql outer.table (projections row.columns) filter order_by limit])

  let select_related ~presence ~(outer : 'a column) ~(inner : 'a column) ~params row
      ~where ~inner_where ~order_by ~limit =
    if Sql_type.Adapter.descriptor outer.scalar <> Sql_type.Adapter.descriptor inner.scalar then
      invalid_arg "related columns require matching scalar descriptors";
    select_related_columns ~matching:(`Presence presence) ~outer ~inner ~params row ~where ~inner_where ~order_by ~limit

  type join_order = Left of order | Right of order

  let join ~params ~(left_on : 'a column) ~(right_on : 'a column) left_row right_row
      ~left_where ~right_where ~order_by ~limit ~outer codec =
    if Sql_type.Adapter.descriptor left_on.scalar <> Sql_type.Adapter.descriptor right_on.scalar then
      invalid_arg "join columns require matching scalar descriptors";
    if List.compare_length_with order_by 32 > 0 then invalid_arg "join ordering exceeds 32 terms";
    let left_orders = List.filter_map (function Left term -> Some term | Right _ -> None) order_by in
    let right_orders = List.filter_map (function Right term -> Some term | Left _ -> None) order_by in
    check_selection left_on.table left_row left_where left_orders limit;
    check_selection right_on.table right_row right_where right_orders limit;
    let marker_width = if outer then 1 else 0 in
    let marker_bytes = if outer then Sql_type.Adapter.wire_bytes Sql_type.bool else 0 in
    check_result_budget
      (List.length left_row.columns + List.length right_row.columns + marker_width)
      (left_row.wire + right_row.wire + marker_bytes) limit;
    if left_where.cost + right_where.cost + 1 > predicate_budget then
      invalid_arg "join exceeds the predicate budget";
    check_params params (left_where.params @ right_where.params);
    let left_alias = Identifier.make "fw_join_left" and right_alias = Identifier.make "fw_join_right" in
    let qualify alias name = Identifier.quoted alias ^ "." ^ Identifier.quoted name in
    let left_key = qualify left_alias left_on.name and right_key = qualify right_alias right_on.name in
    (* Using separate source scopes keeps each filter local and selects only
       columns needed by the join, including for column-level SELECT grants. *)
    let source alias key row where orders =
      let fields = List.map (fun (Column (col,_)) -> col.name) row.columns in
      let names = key.name :: (fields @ List.map (fun o -> o.order_column) orders) in
      let names = List.sort_uniq Stdlib.compare names |> List.map Identifier.quoted in
      concat "" [
        literal ("(SELECT " ^ String.concat ", " names ^ " FROM " ^ table_sql key.table ^ " WHERE ");
        where.fragment; literal (") AS " ^ Identifier.quoted alias)] in
    let columns = projections ~alias:left_alias left_row.columns
      @ (if outer then ["CASE WHEN " ^ right_key ^ " IS NOT NULL THEN TRUE END"] else [])
      @ projections ~alias:right_alias right_row.columns in
    let ordering = match order_by with
      | [] -> ""
      | terms ->
          let term = function
            | Left o -> Identifier.quoted left_alias ^ "." ^ index_term o
            | Right o -> Identifier.quoted right_alias ^ "." ^ index_term o in
          " ORDER BY " ^ String.concat ", " (List.map term terms) in
    let sources = List.sort_uniq Stdlib.compare [left_on.table;right_on.table] in
    make_with_codec ~sources ~table:left_on.table ~is_mutation:false params codec M.zero_or_more
      (concat "" [
        literal ("SELECT " ^ String.concat ", " columns ^ " FROM ");
        source left_alias left_on left_row left_where left_orders;
        literal (if outer then " LEFT JOIN " else " INNER JOIN ");
        source right_alias right_on right_row right_where right_orders;
        literal (" ON " ^ left_key ^ " OPERATOR(pg_catalog.=) " ^ right_key ^
          ordering ^ " LIMIT " ^ string_of_int limit)])

  let inner_join ~params ~left_on ~right_on left right ~left_where ~right_where ~order_by ~limit =
    let codec = Sql_type.Adapter.caqti (Sql_type.pair left.codec right.codec) in
    join ~params ~left_on ~right_on left right ~left_where ~right_where ~order_by ~limit ~outer:false codec

  let left_join ~params ~left_on ~right_on left right ~left_where ~right_where ~order_by ~limit =
    let module T = Caqti.Template.Row_type in
    (* An equality match always has a non-NULL join key. The marker preserves
       a matched row even when every projected value on the right is NULL. *)
    let marked = T.option (T.t2 T.bool (Sql_type.Adapter.caqti right.codec)) in
    let optional = T.custom
      ~encode:(fun value -> Ok (Option.map (fun row -> true,row) value))
      ~decode:(fun value -> Ok (Option.map snd value)) marked in
    let codec = T.t2 (Sql_type.Adapter.caqti left.codec) optional in
    join ~params ~left_on ~right_on left right ~left_where ~right_where ~order_by ~limit ~outer:true codec

  type ('p,'r) branch = {
    relation : table; row : 'r row; filter : 'p predicate; order : order list; limit : int;
  }
  type union_order = Asc of int | Desc of int

  let branch table row ~where ~order_by ~limit =
    check_selection table row where order_by limit;
    {relation=table;row;filter=where;order=order_by;limit}

  let set_query separator ~params ~order_by ~limit branches =
    let first = match branches with
      | first :: (_ :: _ as rest) when List.compare_length_with rest 7 <= 0 -> first
      | _ -> invalid_arg "UNION requires 2..8 branches" in
    let candidates = List.fold_left (fun n branch -> n + branch.limit) 0 branches in
    if candidates > 1000 || limit < 1 || limit > 1000 then
      invalid_arg "UNION accepts at most 1000 candidates and a 1..1000 result limit";
    if List.compare_length_with order_by 32 > 0 then invalid_arg "UNION ordering exceeds 32 terms";
    let descriptor = Sql_type.Adapter.descriptors first.row.codec in
    if List.exists (fun branch -> Sql_type.Adapter.descriptors branch.row.codec <> descriptor) branches then
      invalid_arg "UNION branch projection descriptors must match";
    check_row first.relation first.row (min candidates limit);
    check_params params (List.concat_map (fun branch -> branch.filter.params) branches);
    (* Set membership and ordering use the original database values. The
       bounded wire codecs run once on the selected outer rows. *)
    let slot i = Printf.sprintf "\"fw_col_%d\"" i in
    let source i = "\"fw_union\"." ^ slot i in
    let slots = List.mapi (fun i _ -> slot (i+1)) first.row.columns in
    let output = List.mapi (fun i (Column (col,label)) ->
      let name = Option.value ~default:col.name label in
      with_label (Sql_type.Adapter.projection col.scalar (source (i+1))) (Some name)) first.row.columns in
    let term position direction =
      if position < 1 || position > List.length slots then
        invalid_arg "UNION ordering position is outside its projection";
      source position ^ direction in
    let order = match order_by with
      | [] -> ""
      | orders ->
          let ordering = List.map (function Asc i -> term i " ASC" | Desc i -> term i " DESC") orders in
          " ORDER BY " ^ String.concat ", " ordering in
    let select branch =
      let raw = List.map (fun (Column (col,_)) -> Identifier.quoted col.name) branch.row.columns in
      concat "" [literal "(";selection_sql branch.relation raw branch.filter branch.order branch.limit;literal ")"] in
    let sources = List.sort_uniq Stdlib.compare (List.map (fun branch -> branch.relation) branches) in
    make ~sources ~table:first.relation ~is_mutation:false params first.row.codec M.zero_or_more (concat "" [
      literal ("SELECT " ^ String.concat ", " output ^ " FROM (");
      concat separator (List.map select branches);
      literal (") AS \"fw_union\" (" ^ String.concat ", " slots ^ ")" ^ order ^ " LIMIT " ^ string_of_int limit)])

  let union ~params ~order_by ~limit branches = set_query " UNION " ~params ~order_by ~limit branches
  let union_all ~params ~order_by ~limit branches = set_query " UNION ALL " ~params ~order_by ~limit branches
end
module Keyset = struct
  type direction = Ascending | Descending
  type ('p, 'position) cursor = { origin : unit ref; scope : unit ref; filter : 'p; position : 'position }
  type ('row, 'cursor) page = { items : 'row list; next : 'cursor option }
  type ('p,'k) navigation = Forward of ('p,'k) cursor | Backward of ('p,'k) cursor
  type ('row,'nav) window = { rows : 'row list; previous : 'nav option; following : 'nav option }
  type ('p, 'position, 'row) t = {
    origin : unit ref; size : int; params : 'p Sql_type.t; position : 'position Sql_type.t; row_shape : 'row Sql_type.t;
    first : ('p, 'position * 'row, [`Zero | `One | `Many]) Read.t;
    following : ('p * 'position, 'position * 'row, [`Zero | `One | `Many]) Read.t;
    preceding : ('p * 'position, 'position * 'row, [`Zero | `One | `Many]) Read.t;
  }

  let ordering ~(sort : _ column) ~(key : _ column) direction =
    if Sql_type.Adapter.nullable sort.scalar then invalid_arg "page sort column must be non-null";
    same_table key.table [sort.table];
    match direction with
      | Ascending -> [asc sort; asc key], " > "
      | Descending -> [desc sort; desc key], " < "

  let select ~params row ~where ~sort ~(tie : _ Key.t) ~direction ~size =
    if size < 1 || size > 999 then invalid_arg "keyset page size must be 1..999";
    let key = tie.column in
    let forward_order, comparison = ordering ~sort ~key direction in
    let reverse = match direction with Ascending -> Descending | Descending -> Ascending in
    let reverse_order, reverse_comparison = ordering ~sort ~key reverse in
    let projection = pair (pair (field sort) (field key)) row in
    let first = Read.select key.table ~params projection ~where ~order_by:forward_order ~limit:(size + 1) in
    let index = Sql_type.Adapter.width params in
    let seek comparison = {
      cost = 1; tables = [sort.table; key.table];
      params = [index, Sql_type.Adapter.descriptor sort.scalar; index + 1, Sql_type.Adapter.descriptor key.scalar];
      fragment = concat "" [literal ("(" ^ Identifier.quoted sort.name ^ ", " ^ Identifier.quoted key.name ^
        ")" ^ comparison ^ "("); parameter index; literal ", "; parameter (index + 1); literal ")"]
    } in
    let position = Sql_type.pair (Sql_type.scalar sort.scalar) (Sql_type.scalar key.scalar) in
    let seek_query order_by comparison = Read.select key.table ~params:(Sql_type.pair params position) projection
      ~where:(and_ where (seek comparison)) ~order_by ~limit:(size + 1) in
    let following = seek_query forward_order comparison and preceding = seek_query reverse_order reverse_comparison in
    {origin = ref (); size; params; position; row_shape=row.codec; first; following; preceding}

  let finish ~scope layout filter rows =
    let rec emit remaining reversed = function
      | [] -> {items = List.rev reversed; next = None}
      | (position, row) :: rest ->
          let reversed = row :: reversed in
          if remaining = 1 then
            let next = match rest with
              | [] -> None
              | _ -> Some {origin = layout.origin; scope; filter; position} in
            {items = List.rev reversed; next}
          else emit (remaining - 1) reversed rest
    in
    emit layout.size [] rows

  let iter_chunks ?after ~max_pages ~fetch ~f () =
    let rec loop remaining cursor =
      match fetch cursor with
      | Error _ as error -> error
      | Ok {items = []; _} -> Ok None
      | Ok {items; next} ->
          match f items, next with
          | Error _ as error, _ -> error
          | Ok `Continue, Some _ when remaining > 1 -> loop (remaining - 1) next
          | Ok (`Continue | `Stop), _ -> Ok next
    in
    if max_pages < 1 || max_pages > 64 then Error Error.Invalid_config
    else loop max_pages after
end
let check_assignments table assignments =
  if assignments = [] || List.compare_length_with assignments 32 > 0 then
    invalid_arg "assignments must contain 1..32 columns";
  let names = List.map (fun a -> Identifier.name a.column_name) assignments in
  if List.length (List.sort_uniq String.compare names) <> List.length names then
    invalid_arg "assignments must be distinct";
  same_table table (List.map (fun a -> a.column_table) assignments)
type 'p batch_insert = {
  destination : table;
  batch_params : 'p Sql_type.t;
  batch_columns : string;
  assigned : (Identifier.t * binding) list;
  width : int;
}
let insert_batch table ~params assignments =
  check_assignments table assignments;
  check_params params (List.map (fun a -> a.parameter) assignments);
  {destination=table; batch_params=params;
   batch_columns=String.concat ", " (List.map (fun a -> Identifier.quoted a.column_name) assignments);
   assigned=List.map (fun a -> a.column_name,a.parameter) assignments; width=Sql_type.Adapter.width params}

module Upsert = struct
  type field = Field : 'a column -> field
end

type 'p batch_upsert = {
  insertion : 'p batch_insert;
  conflict : Identifier.t list;
  updated : (Identifier.t * Sql_type.Adapter.descriptor) list;
}

let upsert_batch table ~params ~conflict ~update assignments =
  let insertion = insert_batch table ~params assignments in
  let fields ~key fields =
    if fields=[] || List.compare_length_with fields 32 > 0 then
      invalid_arg "upsert requires 1..32 conflict and update columns";
    let descriptors = List.map (fun (Upsert.Field column) ->
      if column.table<>table || key && Sql_type.Adapter.nullable column.scalar then
        invalid_arg "upsert conflict columns must be non-null and fields must share the target table";
      let descriptor = Sql_type.Adapter.descriptor column.scalar in
      (match List.assoc_opt column.name insertion.assigned with
       | Some (_, assigned_type) when descriptor=assigned_type -> ()
       | _ -> invalid_arg "upsert field must match a typed insert assignment");
      column.name, descriptor) fields in
    let names = List.map fst descriptors in
    if List.length (List.sort_uniq compare names) <> List.length names then
      invalid_arg "upsert fields must be distinct";
    descriptors in
  let conflict = List.map fst (fields ~key:true conflict) in
  let updated = fields ~key:false update in
  if List.exists (fun (name,_) -> List.mem name conflict) updated then
    invalid_arg "upsert cannot update conflict columns";
  {insertion;conflict;updated}

type batch_target = [ `Ordinary_table | `Partitioned_parent ]

type ('k,'p) keyed_batch = {
  target_kind : batch_target;
  stable_key : 'k Key.t;
  mutation_params : 'p Sql_type.t;
  mutation_fields : 'p assignment list;
}
type ('k,'p) batch_update = ('k,'p) keyed_batch
type 'k batch_delete = ('k,unit) keyed_batch

let check_batch_key (key : _ Key.t) =
  if Sql_type.Adapter.jsonb_bound key.column.scalar <> None then
    invalid_arg "batch mutation requires a stable non-JSONB key"

let update_batch ?(target=`Ordinary_table) (stable_key : _ Key.t) ~params assignments =
  check_batch_key stable_key;
  check_assignments stable_key.column.table assignments;
  check_params params (List.map (fun item -> item.parameter) assignments);
  if List.exists (fun item -> item.column_name = stable_key.column.name) assignments then
    invalid_arg "batch update cannot change the stable key";
  {target_kind=target;stable_key;mutation_params=params;mutation_fields=assignments}

let delete_batch ?(target=`Ordinary_table) stable_key =
  check_batch_key stable_key;
  {target_kind=target;stable_key;mutation_params=Sql_type.unit;mutation_fields=[]}

let insert_values table ~params assignments ~returning mult conflict_sql =
  check_params params (List.map (fun a -> a.parameter) assignments);
  check_row table returning 1;
  make ~table ~is_mutation:true params returning.codec mult (concat "" [
    literal ("INSERT INTO " ^ table_sql table ^ " (" ^ String.concat ", " (List.map (fun a -> Identifier.quoted a.column_name) assignments) ^ ") VALUES (");
    concat ", " (List.map (fun a -> parameter (fst a.parameter)) assignments);
    literal (")" ^ conflict_sql ^ " RETURNING " ^ String.concat ", " (projections returning.columns))])
let insert table ~params assignments ~returning =
  check_assignments table assignments;
  insert_values table ~params assignments ~returning M.one ""
let insert_if_absent table ~(conflict : _ Key.t) ~params assignments ~returning =
  check_assignments table assignments;
  let column = conflict.column in
  same_table table [column.table];
  if conflict.kind <> Key.Unique then invalid_arg "conflict target must be a non-generated unique key";
  if not (List.exists (fun a -> a.column_name = column.name &&
      snd a.parameter = Sql_type.Adapter.descriptor column.scalar) assignments) then
    invalid_arg "conflict target must match an assigned key column and descriptor";
  let conflict_sql = " ON CONFLICT (" ^ Identifier.quoted column.name ^ ") DO NOTHING" in
  insert_values table ~params assignments ~returning M.zero_or_one conflict_sql
let update table ~params assignments ~where =
  check_assignments table assignments;
  same_table table where.tables;
  check_params params (where.params @ List.map (fun a -> a.parameter) assignments);
  make ~table ~is_mutation:true params Sql_type.unit M.zero (concat "" [literal ("UPDATE " ^ table_sql table ^ " SET ");
    concat ", " (List.map (fun a -> concat "" [literal (Identifier.quoted a.column_name ^ " = "); parameter (fst a.parameter)]) assignments);
    literal " WHERE "; where.fragment])
let delete table ~params ~where =
  same_table table where.tables;
  check_params params where.params;
  make ~table ~is_mutation:true params Sql_type.unit M.zero (concat "" [literal ("DELETE FROM " ^ table_sql table ^ " WHERE "); where.fragment])
let sql value = value.sql
module Pagination = struct
  type request = { page : int; per_page : int }
  type 'r simple = {
    items : 'r list; current_page : int; per_page : int; previous_page : int option;
    next_page : int option; has_more : bool;
  }
  type 'r counted = { page : 'r simple; total : int64; last_page : int64 }
  type ('p,'r) t = {
    simple : ('p * (int * int), 'r, [`Zero | `One | `Many]) Read.t;
    counted : ('p * (int * int), int64 * (bool * 'r) option, [`Zero | `One | `Many]) Read.t;
    row_wire : int;
  }

  let maximum_page = 10_000
  let request ~page ~per_page =
    if page < 1 || page > maximum_page || per_page < 1 || per_page > 100 then Error Error.Invalid_data
    else Ok {page; per_page}

  let select ~params row ~where ~sort ~(tie : _ Key.t) ~direction =
    let key = tie.column in
    let table = key.table in
    let order, _ = Keyset.ordering ~sort ~key direction in
    check_row table row 1;
    if List.compare_length_with row.columns 30 > 0 then invalid_arg "page projection exceeds 30 fields";
    same_table table where.tables;
    check_params params where.params;
    let width = Sql_type.Adapter.width params in
    if width > 62 then invalid_arg "pagination requires two free parameter positions";
    let n = Sql_type.scalar Sql_type.int in
    let params = Sql_type.pair params (Sql_type.pair n n) in
    let source = concat "" [literal (" FROM " ^ table_sql table ^ " WHERE "); where.fragment] in
    let ordering = String.concat ", " (List.map order_sql order) in
    let window = concat "" [literal (" ORDER BY " ^ ordering ^ " LIMIT "); parameter width;
                            literal " OFFSET "; parameter (width + 1)] in
    let columns = projections row.columns in
    let simple = make ~table ~is_mutation:false params row.codec M.zero_or_more
      (concat "" [literal ("SELECT " ^ String.concat ", " columns); source; window]) in
    let aliases = List.mapi (fun i _ -> "v" ^ string_of_int i) columns in
    let selected = List.map2 (fun col alias -> col ^ " AS " ^ alias) (projections ~labels:false row.columns) aliases in
    let dir = match direction with Keyset.Ascending -> " ASC" | Descending -> " DESC" in
    (* The left join retains the total on an empty requested page. A non-null marker
       distinguishes an actual row even when every requested application field is NULL. *)
    let slice = concat "" [literal ("SELECT " ^ String.concat ", " selected ^
      ", TRUE AS present, " ^ Identifier.quoted sort.name ^ " AS sort_key, " ^
      Identifier.quoted key.name ^ " AS tie_key"); source; window] in
    let output = String.concat ", " (List.map2 (fun name (Column (_, label)) -> with_label ("p." ^ name) label) aliases row.columns) in
    let module T = Caqti.Template.Row_type in
    let codec = T.t2 T.int64 (T.option (T.t2 T.bool (Sql_type.Adapter.caqti row.codec))) in
    let counted = make_with_codec ~table ~is_mutation:false params codec M.zero_or_more
      (concat "" [literal ("SELECT n.total, p.present, " ^ output ^ " FROM (SELECT COUNT(*) AS total");
        source; literal ") AS n LEFT JOIN ("; slice; literal (") AS p ON TRUE ORDER BY p.sort_key" ^
          dir ^ ", p.tie_key" ^ dir)]) in
    {simple; counted; row_wire = row.wire}

  let offset (request : request) = (request.page - 1) * request.per_page
  let navigation (request : request) items has_more =
    {items; current_page=request.page; per_page=request.per_page; has_more;
     previous_page=(if request.page > 1 then Some (request.page - 1) else None);
     next_page=(if has_more && request.page < maximum_page then Some (request.page + 1) else None)}

  let simple_result (request : request) rows =
    navigation request (List.take request.per_page rows) (List.compare_length_with rows request.per_page > 0)

  let map f page =
    let rec items acc = function
      | [] -> Ok {page with items=List.rev acc}
      | item :: rest ->
          match f item with
          | Ok projected -> items (projected :: acc) rest
          | Error _ as error -> error in
    items [] page.items

  let counted_result (request : request) rows =
    match rows with
    | [] -> Error Error.Invalid_data
    | (total, _) :: _ when total < 0L -> Error Error.Invalid_data
    | (total, _) :: _ ->
        let rec items acc = function
          | [] -> Ok (List.rev acc)
          | (count, Some (true, row)) :: rest when count = total -> items (row :: acc) rest
          | _ -> Error Error.Invalid_data
        in
        let data = match rows with [(_, None)] -> Ok [] | _ -> items [] rows in
        let size = Int64.of_int request.per_page in
        let last_page = if total = 0L then 1L else Int64.succ (Int64.div (Int64.pred total) size) in
        Result.bind data (fun data ->
          let remaining = Int64.max 0L (Int64.sub total (Int64.of_int (offset request))) in
          if Int64.of_int (List.length data) <> Int64.min remaining size then Error Error.Invalid_data
          else
            let page = navigation request data (Int64.of_int request.page < last_page) in
            Ok {page; total; last_page})
end
module Adapter = struct
  let relation_filters_left ~params ~where ~inner_where =
    check_params params (where.params @ inner_where.params);
    let lift (predicate : 'p predicate) : ('p * int64) predicate =
      {cost=predicate.cost;fragment=predicate.fragment;tables=predicate.tables;params=predicate.params} in
    lift where, lift inner_where
  let relation_select ~matching ~outer ~inner ~params row ~where ~inner_where ~limit =
    let select ~inner =
      Read.select_related_columns ~matching ~outer ~inner ~params row ~where ~inner_where
        ~order_by:[asc outer] ~limit in
    match inner with
    | `Required column -> select ~inner:column
    | `Optional column -> select ~inner:column

  let jsonb_identity (Jsonb.Source column) =
    column.table, column.name, Sql_type.Adapter.nullable column.scalar
  let full_text_vector (source : Full_text.t) = source.table,source.vector
  let full_text_identity (source : Full_text.t) = source.column, Full_text.configuration_name source.config
  let batch_table batch = batch.destination
  let batch_columns batch = batch.assigned
  type packed = Packed : 'p Caqti.Template.Row_type.t * 'p -> packed
  type batch_request = Batch_request : ('p, unit, [`Zero]) R.t * 'p * int -> batch_request
  let batch_request_with ~target_alias ~suffix batch ~map rows =
    if List.compare_length_with rows (64 / batch.width) > 0 then Error Error.Invalid_data else
    match rows with
    | [] -> Ok None
    | _ ->
        let module T = Caqti.Template.Row_type in
        let codec = Sql_type.Adapter.caqti batch.batch_params in
        let pack row (Packed (tail,values)) = Packed (T.t2 codec tail, (map row,values)) in
        let (Packed (params,values)) = List.fold_right pack rows (Packed (T.unit,())) in
        let tuple i _ =
          let bindings = List.map (fun (_, (slot, _)) -> Q.param (i * batch.width + slot)) batch.assigned in
          Q.concat [Q.lit "("; Q.concat ~sep:", " bindings; Q.lit ")"] in
        let sql = Q.concat [Q.lit ("INSERT INTO " ^ table_sql batch.destination ^ target_alias ^
                            " (" ^ batch.batch_columns ^ ") VALUES ");
                            Q.concat ~sep:", " (List.mapi tuple rows); Q.lit suffix] in
        let request = R.create R.Dynamic (params,T.unit,M.zero) (fun _ -> sql) in
        Ok (Some (Batch_request (request,values,List.length rows)))

  let batch_request batch ~map rows = batch_request_with ~target_alias:"" ~suffix:"" batch ~map rows

  let upsert_table spec = spec.insertion.destination
  let upsert_columns spec = spec.insertion.assigned, spec.conflict, spec.updated
  let upsert_request spec ~tenant ~map rows =
    let target = "\"fw_upsert_target\"" in
    let conflict = String.concat ", " (List.map Identifier.quoted spec.conflict) in
    let assignments = List.map (fun (name,_) ->
      let column = Identifier.quoted name in
      column ^ " = EXCLUDED." ^ column) spec.updated in
    let guard = match tenant with
      | None -> ""
      | Some tenant ->
          let column = Identifier.quoted (Identifier.make tenant) in
          " WHERE " ^ target ^ "." ^ column ^ " = EXCLUDED." ^ column in
    let suffix = " ON CONFLICT (" ^ conflict ^ ") DO UPDATE SET " ^
      String.concat ", " assignments ^ guard in
    batch_request_with ~target_alias:(" AS " ^ target) ~suffix spec.insertion ~map rows

  let batch_update_key spec = spec.stable_key
  let batch_delete_key spec = spec.stable_key
  let batch_update_target spec = spec.target_kind
  let batch_delete_target spec = spec.target_kind
  let batch_update_columns spec =
    List.map (fun field -> field.column_name, snd field.parameter) spec.mutation_fields

  type 'k keyed_request = Keyed_request :
    ('p, 'k, [`Zero | `One | `Many]) R.t * 'p -> 'k keyed_request

  let unique_arbiter target table key tenant =
    let relation_kinds = match target with
      | `Ordinary_table -> "relation.relkind = 'r' AND idx_relation.relkind = 'i'"
      | `Partitioned_parent -> "relation.relkind = 'p' AND idx_relation.relkind = 'I'" in
    let literal_identifier name = "'" ^ Identifier.name name ^ "'" in
    let single = "(idx.indnkeyatts = 1 AND idx.indkey[0] = key_field.attnum)" in
    let tenant_join, index_keys = match tenant with
      | None -> "", single
      | Some tenant ->
          " JOIN pg_catalog.pg_attribute AS owner_field ON owner_field.attrelid = relation.oid AND owner_field.attname = "
            ^ literal_identifier tenant ^ " AND owner_field.attnotnull AND NOT owner_field.attisdropped",
          "(" ^ single ^ " OR (idx.indnkeyatts = 2 AND ((idx.indkey[0] = key_field.attnum " ^
            "AND idx.indkey[1] = owner_field.attnum) OR (idx.indkey[1] = key_field.attnum " ^
            "AND idx.indkey[0] = owner_field.attnum))))" in
    "EXISTS (SELECT 1 FROM pg_catalog.pg_class AS relation " ^
      "JOIN pg_catalog.pg_namespace AS ns ON ns.oid = relation.relnamespace " ^
      "JOIN pg_catalog.pg_attribute AS key_field ON key_field.attrelid = relation.oid AND key_field.attname = " ^
      literal_identifier key ^ tenant_join ^
      " JOIN pg_catalog.pg_index AS idx ON idx.indrelid = relation.oid " ^
      "JOIN pg_catalog.pg_class AS idx_relation ON idx_relation.oid = idx.indexrelid " ^
      "JOIN pg_catalog.pg_am AS method ON method.oid = idx_relation.relam " ^
      "WHERE ns.nspname = 'public' AND relation.relname = " ^ literal_identifier table ^
      " AND " ^ relation_kinds ^ " AND key_field.attnotnull AND NOT key_field.attisdropped " ^
      "AND method.amname = 'btree' AND idx.indisunique AND idx.indisvalid AND idx.indisready " ^
      "AND idx.indislive AND idx.indimmediate AND idx.indpred IS NULL AND idx.indexprs IS NULL AND " ^
      index_keys ^
      " AND NOT EXISTS (SELECT 1 FROM pg_catalog.generate_series(0, idx.indnkeyatts - 1) AS slot(n) " ^
      "JOIN pg_catalog.pg_attribute AS field ON field.attrelid = relation.oid AND field.attnum = idx.indkey[slot.n] " ^
      "JOIN pg_catalog.pg_opclass AS op ON op.oid = idx.indclass[slot.n] " ^
      "WHERE NOT op.opcdefault OR field.attcollation <> idx.indcollation[slot.n]))"

  let keyed_request spec ~tenant keys values =
    let module S = Sql_type.Adapter in
    let {Key.column;_} = spec.stable_key in
    let width = S.width spec.mutation_params in
    let key_offset = width + if Option.is_some tenant then 1 else 0 in
    let max_keys = min (64 - key_offset) (1048576 / S.wire_bytes column.scalar) in
    let count = List.compare_length_with keys (max 0 max_keys) in
    match keys with
    | [] -> Ok None
    | _ when count > 0 -> Error Error.Invalid_data
    | _ ->
        let expected = List.length keys in
        if List.exists (fun key -> not (S.accepts column.scalar key)) keys ||
           List.length (List.sort_uniq compare keys) <> expected then Error Error.Invalid_data
        else
          let module T = Caqti.Template.Row_type in
          let row = S.caqti (Sql_type.scalar column.scalar) in
          let packed = List.fold_right (fun key (Packed (tail,values)) ->
            Packed (T.t2 row tail, (key,values))) keys (Packed (T.unit,())) in
          let (Packed (tail, tail_values)) = match tenant,packed with
            | Some (_,tenant), Packed (tail, keys) -> Packed (T.t2 T.int64 tail, (tenant,keys))
            | None,packed -> packed in
          let parameters = T.t2 (S.caqti spec.mutation_params) tail in
          let tenant_column = Option.map (fun (name,_) -> Identifier.make name) tenant in
          let scope alias = match tenant_column with
            | None -> Q.lit ""
            | Some tenant -> Q.concat [Q.lit (" AND " ^ alias ^ "." ^ Identifier.quoted tenant ^ " = "); Q.param width] in
          let table = (match spec.target_kind with `Ordinary_table -> "ONLY " | `Partitioned_parent -> "") ^
            table_sql column.table in
          let key = Identifier.quoted column.name in
          let slots = List.mapi (fun index _ -> Q.param (key_offset + index)) keys in
          let candidates = Q.concat [Q.lit ("WITH fw_candidates AS MATERIALIZED (SELECT fw_source." ^ key ^ " AS stable_key FROM " ^ table ^ " AS fw_source WHERE " ^
              unique_arbiter spec.target_kind column.table column.name tenant_column ^ " AND fw_source." ^ key ^ " IN (");
            Q.concat ~sep:", " slots; Q.lit ")"; scope "fw_source";
            Q.lit (" ORDER BY fw_source." ^ key ^ " LIMIT " ^ string_of_int (expected + 1) ^ ") ")] in
          let change = match spec.mutation_fields with
            | [] -> Q.lit ("DELETE FROM " ^ table ^ " AS fw_target USING fw_candidates")
            | fields ->
                let set field = Q.concat [Q.lit (Identifier.quoted field.column_name ^ " = "); Q.param (fst field.parameter)] in
                Q.concat [Q.lit ("UPDATE " ^ table ^ " AS fw_target SET ");
                  Q.concat ~sep:", " (List.map set fields); Q.lit " FROM fw_candidates"] in
          let count = string_of_int expected in
          let guard = " WHERE fw_target." ^ key ^
            " = fw_candidates.stable_key AND (SELECT pg_catalog.count(*) = " ^ count ^
            " AND pg_catalog.count(DISTINCT stable_key) = " ^ count ^ " FROM fw_candidates)" in
          let projection = S.projection column.scalar ("fw_target." ^ key) in
          let sql = Q.concat [candidates; change; Q.lit guard; scope "fw_target"; Q.lit (" RETURNING " ^ projection)] in
          let request = R.create R.Dynamic (parameters,row,M.zero_or_more) (fun _ -> sql) in
          Ok (Some (Keyed_request (request,(values,tail_values))))

  let update_batch_request spec ~tenant keys params = keyed_request spec ~tenant keys params
  let delete_batch_request spec ~tenant keys = keyed_request spec ~tenant keys ()

  let soft_delete_column = soft_delete_column
  let model_predicate ~table ~params predicate =
    same_table table predicate.tables;
    check_params params predicate.params;
    predicate.cost,predicate.fragment.query

  let relation_projection ~table ~alias ~rows row =
    check_row table row rows;
    projections ~alias ~labels:false row.columns, row.codec, row.wire
  type 'r page_read = Page_read : ('p, 'r, [`Zero | `One | `Many]) Read.t * 'p -> 'r page_read
  let pagination_table (layout : _ Pagination.t) = layout.simple.table_name
  let simple_page_read (layout : _ Pagination.t) params (request : Pagination.request) =
    let limit = request.per_page + 1 in
    if layout.row_wire > 1048576 / limit then Error Error.Invalid_data
    else Ok (Page_read (layout.simple, (params, (limit, Pagination.offset request))))
  let counted_page_read (layout : _ Pagination.t) params (request : Pagination.request) =
    let overhead = Sql_type.Adapter.wire_bytes Sql_type.int64 + Sql_type.Adapter.wire_bytes Sql_type.bool in
    if layout.row_wire + overhead > 1048576 / request.per_page then Error Error.Invalid_data
    else Ok (Page_read (layout.counted, (params, (request.per_page, Pagination.offset request))))
  let simple_page_result = Pagination.simple_result
  let counted_page_result = Pagination.counted_result
  let page_table (layout : _ Keyset.t) = layout.first.table_name
  type page_scope = unit ref
  let page_scope () = ref ()
  let valid_cursor ~scope (layout : _ Keyset.t) params (cursor : _ Keyset.cursor) =
    cursor.origin == layout.origin && cursor.scope == scope && cursor.filter = params

  let page_request ~scope (layout : _ Keyset.t) params = function
    | None -> Ok (Page_read (layout.first, params))
    | Some cursor when valid_cursor ~scope layout params cursor ->
        Ok (Page_read (layout.following, (params, cursor.position)))
    | Some _ -> Error Error.Invalid_data
  let navigation_request ~scope (layout : _ Keyset.t) params = function
    | None -> page_request ~scope layout params None
    | Some (Keyset.Forward cursor) -> page_request ~scope layout params (Some cursor)
    | Some (Keyset.Backward cursor) ->
        if valid_cursor ~scope layout params cursor
        then Ok (Page_read (layout.preceding, (params, cursor.position)))
        else Error Error.Invalid_data

  let navigation_result ~scope (layout : _ Keyset.t) filter navigation rows =
    let open Keyset in
    let backward = match navigation with Some (Backward _) -> true | _ -> false in
    let cursor position = {origin=layout.origin; scope; filter; position} in
    let rec collect remaining last items = function
      | [] -> last, items, false
      | _ when remaining = 0 -> last, items, true
      | (position,row) :: rest -> collect (remaining - 1) position (row :: items) rest in
    match rows with
    | [] -> {rows=[]; previous=None; following=None}
    | (first, row) :: rest ->
        let last, items, more = collect (layout.size - 1) first [row] rest in
        if backward then
          {rows=items; previous=(if more then Some (Backward (cursor last)) else None);
           following=Some (Forward (cursor first))}
        else
          {rows=List.rev items; previous=Option.map (fun _ -> Backward (cursor first)) navigation;
           following=(if more then Some (Forward (cursor last)) else None)}

  type cursor_seek = After of string | Before of string
  let max_cursor_position_bytes = 768
  let cursor_binding statement = Option.value ~default:statement.sql statement.cursor_sql
  let cursor_backward_statement (layout : _ Keyset.t) = cursor_binding layout.preceding

  let cursor_navigation ~scope (layout : _ Keyset.t) filter seek =
    match seek with
    | None -> Ok None
    | Some (After bytes | Before bytes as direction) ->
        Result.map (fun position ->
          let cursor = Keyset.{origin=layout.origin; scope; filter; position} in
          Some (match direction with After _ -> Keyset.Forward cursor | Before _ -> Keyset.Backward cursor))
          (Sql_type.Adapter.cursor_decode ~limit:max_cursor_position_bytes layout.position bytes)

  let cursor_window (layout : _ Keyset.t) (window : _ Keyset.window) =
    let encode = function
      | None -> Ok None
      | Some (Keyset.Forward cursor | Keyset.Backward cursor) ->
          Result.map Option.some
            (Sql_type.Adapter.cursor_encode ~limit:max_cursor_position_bytes layout.position cursor.position) in
    let ( let* ) = Result.bind in
    let* previous = encode window.previous in
    let* next = encode window.following in
    Ok (window.rows, previous, next)

  let cursor_context (layout : _ Keyset.t) params =
    let module S = Sql_type.Adapter in
    let ( let* ) = Result.bind in
    let* p = S.cursor_shape layout.params in
    let* k = S.cursor_shape layout.position in
    let* r = S.cursor_shape layout.row_shape in
    if S.cursor_max_size layout.position > max_cursor_position_bytes then Error Error.Invalid_config else
    let* filter = S.cursor_encode ~limit:4096 layout.params params in
    Ok [cursor_binding layout.first; cursor_binding layout.following; p; k; r; filter]

  let cursor_request (layout : _ Keyset.t) params = function
    | None -> Ok (Page_read (layout.first,params))
    | Some bytes -> Result.map (fun position -> Page_read (layout.following,(params,position)))
        (Sql_type.Adapter.cursor_decode ~limit:max_cursor_position_bytes layout.position bytes)

  let cursor_result (layout : _ Keyset.t) params rows =
    let result = Keyset.finish ~scope:(ref ()) layout params rows in
    match result.next with
    | None -> Ok (result.items,None)
    | Some cursor -> Result.map (fun wire -> result.items,Some wire)
        (Sql_type.Adapter.cursor_encode ~limit:max_cursor_position_bytes layout.position cursor.position)
  let page_result = Keyset.finish
  let target query = match query.sources with
    | [table] -> table
    | _ -> invalid_arg "statement requires complete source inspection"
  let sources query = query.sources
 let read_statement (statement : _ Read.t) = statement
 let skip_locked_request (Skip_locked_one request) = request
 let locked_shape descriptor = descriptor.key_column, descriptor.projection, descriptor.result_codec
 let request value = value.request
 let is_mutation value = value.is_mutation
 let column_table (column : _ column) = column.table
 let column_name (column : _ column) = column.name
 let column_scalar (column : _ column) = column.scalar
 let key_column (key : _ Key.t) = key.column
 let is_identity (key : _ Key.t) = key.kind = Key.Identity
 let table_identifier (table : table) = table
 let table_sql = table_sql
 let index_key order = order.order_table, order.order_column, index_term order
end
