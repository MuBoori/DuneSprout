type table
type 'a column
module Key : sig
  type 'a t
  val identity : int64 column -> int64 t
  val unique : 'a column -> 'a t
end
type 'a row
type ('k, 'r) locked_read
type ('p, 'r) skip_locked_one
type ('p, 'a) param
type 'p predicate
type 'p assignment
type order
type ('p, 'r, +'m) t constraint 'm = [< `Zero | `One | `Many]
val table : string -> table
val column : table -> string -> 'a Sql_type.scalar -> 'a column
val field : 'a column -> 'a row

(** Project a column under a validated SQL result label. Ordering and grouping
    still reference the underlying column. *)
val field_as : 'a column -> alias:string -> 'a row

val pair : 'a row -> 'b row -> ('a * 'b) row
val param : 'a Sql_type.scalar -> ('a, 'a) param
val left : ('a, 'v) param -> ('a * 'b, 'v) param
val right : 'a Sql_type.t -> ('b, 'v) param -> ('a * 'b, 'v) param

(** Build the parameter codec and its named arguments together, in binding
    order. The callback runs once when declaring the query. The input to
    [Work] is the right-nested product [a,(b,c)] for three parameters.

    {[
      Query.Params.(build (number @: number @: last text)) @@
      fun params owner_id note_id contents ->
        Query.update notes ~params [Query.set body contents]
          ~where:(Query.and_ (Query.equal owner owner_id) (Query.equal id note_id))
    ]} *)
module Params : sig
  type ('all, 'part, 'arguments, 'result) t
  val last : 'a Sql_type.scalar ->
    ('p, 'a, ('p, 'a) param -> 'r, 'r) t
  val ( @: ) : 'a Sql_type.scalar -> ('p, 'b, 'fn, 'r) t ->
    ('p, 'a * 'b, ('p, 'a) param -> 'fn, 'r) t
  val build : ('p, 'p, 'fn, 'r) t -> ('p Sql_type.t -> 'fn) -> 'r
end

(** Compares values by equality. Two absent values of an optional scalar compare equal.
    Raises [Invalid_argument] if the parameter and column scalar descriptors differ. *)
val equal : 'a column -> ('p, 'a) param -> 'p predicate

(** Complement of [equal]. On optional columns exactly one absent operand
    compares unequal. The bound descriptor must match the column. *)
val not_equal : 'a column -> ('p, 'a) param -> 'p predicate

(** Fixed PostgreSQL JSONB predicates with bound keys and documents.
    SQL NULL produces an unknown predicate for each operation. *)
module Jsonb : sig
  type source
  val required : Jsonb.t column -> source
  val optional : Jsonb.t option column -> source
  val has_key : source -> ('p, Jsonb.key) param -> 'p predicate
  val contains : source -> ('p, Jsonb.t) param -> 'p predicate
  val contained_by : source -> ('p, Jsonb.t) param -> 'p predicate
end

(** Text predicates under the C collation. A NULL source yields unknown. *)
module Text : sig
  type source
  type mode = Prefix | Substring
  val required : string column -> source
  val optional : string option column -> source

  (** Case-sensitive literal matching. An empty parameter matches any present value. *)
  val matches : source -> mode:mode -> ('p, string) param -> 'p predicate
  type 'p part = Literal of ('p, string) param | Any_char | Any_string

  (** Whole-string LIKE pattern with explicit wildcards. Each [Literal] is a
      bound parameter with literal semantics. [Any_char] matches one character
      and [Any_string] matches zero or more. Case-insensitive matching uses
      PostgreSQL ILIKE under the C collation. An empty pattern matches only an
      empty string. NULL yields unknown. At most 16 parts, with up to 4096
      bytes of declared literal bounds across occurrences. Each part counts
      toward the predicate budget, with a minimum cost of one. *)
  val like : ?case_sensitive:bool -> source -> 'p part list -> 'p predicate
end

module Full_text : sig
  type config = Simple | English
  type mode = All_words | Phrase
  type t
  val required : config:config -> string column -> t
  val optional : config:config -> string option column -> t

  (** Match plain input using the declared PostgreSQL configuration. The term
      parameter must be bounded to at most 256 bytes. NULL documents and input
      without searchable words do not match. *)
  val matches : t -> mode:mode -> ('p,string) param -> 'p predicate
end

type column_comparison = [ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ]

(** Compare two columns of the same table and scalar descriptor, consuming one
    predicate leaf and no parameters. Any SQL NULL operand yields unknown. *)
val compare_columns : 'a column -> column_comparison -> 'a column -> 'p predicate

type ordering_comparison = Lt | Le | Gt | Ge

(** Compare with a bound value using the database column's ordering.
    A SQL NULL operand gives an unknown predicate. *)
val compare_value : 'a column -> ordering_comparison -> ('p, 'a) param -> 'p predicate

(** Inclusive lower and upper bounds in their supplied order. Counts as two
    comparisons toward the predicate budget. *)
val between : 'a column -> lower:('p, 'a) param -> upper:('p, 'a) param -> 'p predicate

(** Inclusive bounds read from columns of the same row. All three descriptors
    must match. Uses two predicate units and PostgreSQL three-valued logic. *)
val between_columns : 'a column -> lower:'a column -> upper:'a column -> 'p predicate

(** Membership in 1..64 bound parameter occurrences. Each must match the
    non-null column descriptor and counts toward the predicate leaf limit. *)
val one_of : 'a column -> ('p, 'a) param list -> 'p predicate

val at_or_before : Db_time.t column -> ('p, Db_time.t) param -> 'p predicate

(** Test an optional column without adding a bound parameter. *)
val is_null : 'a option column -> 'p predicate
val is_not_null : 'a option column -> 'p predicate

(** Preserve grouping within a 64-unit budget. Each leaf, [one_of] entry
    and negation counts once per occurrence, including reused subtrees. *)
val and_ : 'p predicate -> 'p predicate -> 'p predicate
val or_ : 'p predicate -> 'p predicate -> 'p predicate

(** Negate the entire predicate using PostgreSQL three-valued logic.
    Unknown remains unknown. Adds one unit to the operand's budget. *)
val not_ : 'p predicate -> 'p predicate
val all : 'p predicate

(** Raises [Invalid_argument] if the parameter and column scalar descriptors differ. *)
val set : 'a column -> ('p, 'a) param -> 'p assignment
val asc : 'a column -> order
val desc : 'a column -> order

(** Query constructors raise [Invalid_argument] unless every declared parameter
    position is used and each reference matches the descriptor at that position.
    [select] accepts up to 32 ordering terms, including repeated terms. *)
val select : table -> params:'p Sql_type.t -> 'r row -> where:'p predicate ->
  order_by:order list -> limit:int -> ('p, 'r, [`Zero | `One | `Many]) t

(** Exact, non-null key and bounded same-table projection. Reserves the wire
    budget for two rows so an inconsistent uniqueness constraint is detectable. *)
val lock_key : 'k Key.t -> 'r row -> ('k, 'r) locked_read

(** Select at most one available row in the specified nonempty order. *)
val first_available : table:table -> params:'p Sql_type.t -> 'r row -> where:'p predicate ->
  order_by:order list -> ('p, 'r) skip_locked_one

val find : table -> params:'p Sql_type.t -> 'r row -> where:'p predicate ->
  ('p, 'r, [`Zero | `One]) t

(** Return one scalar for the rows visible to the executing role. An empty match
    returns zero for [count] and false for [exists]. *)
val count : table -> params:'p Sql_type.t -> where:'p predicate -> ('p, int64, [`One]) t
val exists : table -> params:'p Sql_type.t -> where:'p predicate -> ('p, bool, [`One]) t

(** An aggregate source checks the declared scalar type. The reviewed schema
    supplies corresponding PostgreSQL integer columns. *)
module Integer : sig
  type _ kind = Int : int kind | Int32 : int32 kind | Int64 : int64 kind
  type source
  val required : 'a kind -> 'a column -> source
  val optional : 'a kind -> 'a option column -> source
end

(** Read-only aggregate result. Its fixed-point decimal spelling uses at
    most 64 ASCII bytes and omits unnecessary fractional zeroes. *)
module Decimal : sig
  type t
  val to_string : t -> string
end

(** Exact integer sum using PostgreSQL numeric accumulation. NULL inputs are
    ignored. An empty or all-NULL result is [None]. *)
val sum : table -> params:'p Sql_type.t -> column:Integer.source -> where:'p predicate ->
  ('p, Decimal.t option, [`One]) t

(** PostgreSQL numeric mean with at least twenty fractional places of
    division precision before trimming. NULL inputs are ignored. An empty
    or all-NULL result is [None]. *)
val avg : table -> params:'p Sql_type.t -> column:Integer.source -> where:'p predicate ->
  ('p, Decimal.t option, [`One]) t

type extremum = Minimum | Maximum

(** Return the least or greatest non-NULL value in database order, or [None]
    when no such value matches. Use [extreme] for required columns and
    [extreme_optional] for nullable columns. *)
val extreme : table -> params:'p Sql_type.t -> column:'a column -> which:extremum -> where:'p predicate ->
  ('p, 'a option, [`One]) t
val extreme_optional : table -> params:'p Sql_type.t -> column:'a option column -> which:extremum -> where:'p predicate ->
  ('p, 'a option, [`One]) t

(** Count non-NULL column values, optionally counting each distinct value once. *)
val count_column : table -> params:'p Sql_type.t -> column:'a column -> distinct:bool -> where:'p predicate -> ('p, int64, [`One]) t

type count_comparison = [ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ]

(** Count matching rows per distinct grouping key. Group by 1..31 typed fields
    from the same table. Results follow the group fields in ascending order
    with NULLs last. The limit bounds returned groups and the normal wire budget applies. *)
val group_count : table -> params:'p Sql_type.t -> by:'key row -> where:'p predicate -> limit:int ->
  ('p, 'key * int64, [`Zero | `One | `Many]) t

(** Filter groups against a bound row count before applying the result limit. *)
val group_count_having : table -> params:'p Sql_type.t -> by:'key row -> where:'p predicate ->
  comparison:count_comparison -> threshold:('p, int64) param -> limit:int ->
  ('p, 'key * int64, [`Zero | `One | `Many]) t

(** Typed scalar expressions for read projections. Each expression is limited
    to 32 nodes from a single relation. *)
module Expression : sig
  type 'a t
  type 'a fields
  val column : 'a column -> 'a t
  val coalesce : 'a option t -> fallback:'a t -> 'a t
  val lower : string t -> string t
  val char_length : string t -> int t
  val field : alias:string -> 'a t -> 'a fields
  val pair : 'a fields -> 'b fields -> ('a * 'b) fields
end

(** Read-only statements accepted by primary/standby routing. *)
module Read : sig
  type ('p, 'r, +'m) t constraint 'm = [< `Zero | `One | `Many]
  val find : table -> params:'p Sql_type.t -> 'r row -> where:'p predicate ->
    ('p, 'r, [`Zero | `One]) t
  val select : table -> params:'p Sql_type.t -> 'r row -> where:'p predicate ->
    order_by:order list -> limit:int -> ('p, 'r, [`Zero | `One | `Many]) t
  val count : table -> params:'p Sql_type.t -> where:'p predicate -> ('p, int64, [`One]) t
  val sum : table -> params:'p Sql_type.t -> column:Integer.source -> where:'p predicate ->
    ('p, Decimal.t option, [`One]) t
  val avg : table -> params:'p Sql_type.t -> column:Integer.source -> where:'p predicate ->
    ('p, Decimal.t option, [`One]) t
  val extreme : table -> params:'p Sql_type.t -> column:'a column -> which:extremum -> where:'p predicate ->
    ('p, 'a option, [`One]) t
  val extreme_optional : table -> params:'p Sql_type.t -> column:'a option column -> which:extremum -> where:'p predicate ->
    ('p, 'a option, [`One]) t
  val count_column : table -> params:'p Sql_type.t -> column:'a column -> distinct:bool -> where:'p predicate -> ('p, int64, [`One]) t
  val exists : table -> params:'p Sql_type.t -> where:'p predicate -> ('p, bool, [`One]) t
  val group_count : table -> params:'p Sql_type.t -> by:'key row -> where:'p predicate -> limit:int ->
    ('p, 'key * int64, [`Zero | `One | `Many]) t
  val group_count_having : table -> params:'p Sql_type.t -> by:'key row -> where:'p predicate ->
    comparison:count_comparison -> threshold:('p, int64) param -> limit:int ->
    ('p, 'key * int64, [`Zero | `One | `Many]) t

  val select_expressions : table -> params:'p Sql_type.t -> 'r Expression.fields ->
    where:'p predicate -> order_by:order list -> limit:int -> ('p,'r,[`Zero|`One|`Many]) t

  type presence = Exists | Absent

  (** Filter outer rows by existence or absence of a matching inner row.
      Correlation uses ordinary SQL equality, so NULL keys never match.
      Both predicates share the declared parameter tuple. Both relations are
      recorded for authorization, including when the inner result is empty. *)
  val select_related : presence:presence -> outer:'a column -> inner:'a column ->
    params:'p Sql_type.t -> 'r row -> where:'p predicate -> inner_where:'p predicate ->
    order_by:order list -> limit:int -> ('p,'r,[`Zero|`One|`Many]) t

  type join_order = Left of order | Right of order

  (** Match rows by SQL equality between same-descriptor columns. Each
      predicate, projection and ordering term is scoped to its own input.
      Both predicates share [params]. NULL join keys never match. The limit
      applies to joined rows after ordering. Both inputs are recorded for
      authorization. A single-table tenant capability permits only self-joins. *)
  val inner_join : params:'p Sql_type.t -> left_on:'a column -> right_on:'a column ->
    'l row -> 'r row -> left_where:'p predicate -> right_where:'p predicate ->
    order_by:join_order list -> limit:int -> ('p,'l * 'r,[`Zero|`One|`Many]) t

  (** Keep left rows without a matching right row after the right predicate.
      A matched right projection containing only SQL NULLs is still [Some]. *)
  val left_join : params:'p Sql_type.t -> left_on:'a column -> right_on:'a column ->
    'l row -> 'r row -> left_where:'p predicate -> right_where:'p predicate ->
    order_by:join_order list -> limit:int -> ('p,'l * 'r option,[`Zero|`One|`Many]) t

  type ('p,'r) branch
  type union_order = Asc of int | Desc of int

  (** A bounded column projection and its predicates, with optional local
      ordering before its limit. Build predicates against the final union
      parameter tuple. Both branches can use a shared parameter position. *)
  val branch : table -> 'r row -> where:'p predicate -> order_by:order list -> limit:int -> ('p,'r) branch

  (** Combine 2..8 branches with identical scalar descriptors and at most 1000
      candidate rows. The optional positional ordering uses 1-based positions;
      output names are taken from the first branch. SQL set equality runs
      before the outer projection's bounded wire decoding. *)
  val union : params:'p Sql_type.t -> order_by:union_order list -> limit:int -> ('p,'r) branch list ->
    ('p,'r,[`Zero|`One|`Many]) t
  val union_all : params:'p Sql_type.t -> order_by:union_order list -> limit:int -> ('p,'r) branch list ->
    ('p,'r,[`Zero|`One|`Many]) t
end

type 'p batch_insert
type 'p batch_upsert

module Upsert : sig
  type field = Field : 'a column -> field
end

(** Declare the columns and bound parameters for one row of a multi-row INSERT. *)
val insert_batch : table -> params:'p Sql_type.t -> 'p assignment list -> 'p batch_insert

(** Declare a PostgreSQL upsert using a nondeferrable unique arbiter inferred
    from distinct, non-null assigned conflict columns. Updates assign the
    submitted values in the specified columns and preserve the conflict keys.
    Every field must belong to the target table and match an insert assignment. *)
val upsert_batch : table -> params:'p Sql_type.t -> conflict:Upsert.field list ->
  update:Upsert.field list -> 'p assignment list -> 'p batch_upsert

type batch_target = [ `Ordinary_table | `Partitioned_parent ]
type ('k,'p) batch_update
type 'k batch_delete

(** One shared assignment set over explicitly enumerated stable keys. A batch
    update preserves its key column. A delete targets the same exact key set.
    The default ordinary target excludes inherited rows. A partitioned target
    requires a valid matching unique index on the declared partitioned parent. *)
val update_batch : ?target:batch_target -> 'k Key.t -> params:'p Sql_type.t -> 'p assignment list -> ('k,'p) batch_update
val delete_batch : ?target:batch_target -> 'k Key.t -> 'k batch_delete

val insert : table -> params:'p Sql_type.t -> 'p assignment list -> returning:'r row ->
  ('p, 'r, [`One]) t
val insert_if_absent : table -> conflict:'k Key.t -> params:'p Sql_type.t ->
  'p assignment list -> returning:'r row -> ('p, 'r, [`Zero | `One]) t
val update : table -> params:'p Sql_type.t -> 'p assignment list -> where:'p predicate ->
  ('p, unit, [`Zero]) t
val delete : table -> params:'p Sql_type.t -> where:'p predicate -> ('p, unit, [`Zero]) t
val sql : ('p, 'r, 'm) t -> string
module Keyset : sig
  type direction = Ascending | Descending
  type ('p, 'position, 'row) t
  type ('p, 'position) cursor
  type ('row, 'cursor) page = private { items : 'row list; next : 'cursor option }

  type ('p,'k) navigation
  type ('row,'nav) window = private { rows : 'row list; previous : 'nav option; following : 'nav option }

  (** The same direction applies to the non-null sort column and the unique
      tie-breaker. Declare their database constraints in the migration.
      The page size is 1..999. Both cursor columns and the lookahead row count
      towards the normal query budgets. The cursor is tied to this declaration
      and its filter parameter values. *)
  val select : params:'p Sql_type.t -> 'r row -> where:'p predicate ->
    sort:'s column -> tie:'k Key.t -> direction:direction -> size:int -> ('p, 's * 'k, 'r) t

  (** Consume nonempty pages sequentially using a repository's scoped fetch.
      At most [max_pages] (1..64) fetches occur. A successful stop or budget
      limit returns the continuation after the last consumed chunk. [None]
      means exhaustion. A fetch or callback error ends the walk immediately. *)
  val iter_chunks : ?after:('p, 'k) cursor -> max_pages:int ->
    fetch:(('p, 'k) cursor option -> (('r, ('p, 'k) cursor) page, Error.t) result) ->
    f:('r list -> ([ `Continue | `Stop ], Error.t) result) -> unit ->
    (('p, 'k) cursor option, Error.t) result
end
module Pagination : sig
  type request
  type ('p,'r) t
  type 'r simple = private {
    items : 'r list; current_page : int; per_page : int; previous_page : int option;
    next_page : int option; has_more : bool;
  }
  type 'r counted = private { page : 'r simple; total : int64; last_page : int64 }

  (** Accept page numbers 1..10,000 and sizes 1..100. The query binds the
      calculated offset and fetch limit. *)
  val request : page:int -> per_page:int -> (request, Error.t) result
  val select : params:'p Sql_type.t -> 'r row -> where:'p predicate -> sort:'s column ->
    tie:'k Key.t -> direction:Keyset.direction -> ('p,'r) t

  (** Project or verify each item in page order and preserve its navigation.
      Stop at the first error. *)
  val map : ('a -> ('b, 'error) result) -> 'a simple -> ('b simple, 'error) result
end
module Adapter : sig
  val relation_filters_left : params:'p Sql_type.t -> where:'p predicate -> inner_where:'p predicate ->
    ('p * int64) predicate * ('p * int64) predicate
  val relation_select : matching:[ `Presence of Read.presence | `Count of [ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ] * int ] ->
    outer:int64 column ->
    inner:[ `Required of int64 column | `Optional of int64 option column ] -> params:'p Sql_type.t ->
    'r row -> where:'p predicate -> inner_where:'p predicate -> limit:int ->
    ('p,'r,[`Zero | `One | `Many]) Read.t
  val jsonb_identity : Jsonb.source -> table * Identifier.t * bool
  val full_text_vector : Full_text.t -> table * string
  val full_text_identity : Full_text.t -> Identifier.t * string
  val batch_table : 'p batch_insert -> table
  val batch_columns : 'p batch_insert -> (Identifier.t * (int * Sql_type.Adapter.descriptor)) list
  type batch_request = Batch_request : ('p, unit, [`Zero]) Caqti.Template.Request.t * 'p * int -> batch_request
  val batch_request : 'p batch_insert -> map:('row -> 'p) -> 'row list -> (batch_request option, Error.t) result
  val upsert_table : 'p batch_upsert -> table
  val upsert_columns : 'p batch_upsert ->
    (Identifier.t * (int * Sql_type.Adapter.descriptor)) list * Identifier.t list *
    (Identifier.t * Sql_type.Adapter.descriptor) list
  val upsert_request : 'p batch_upsert -> tenant:string option -> map:('row -> 'p) ->
    'row list -> (batch_request option, Error.t) result
  val soft_delete_column : Identifier.t
  val model_predicate : table:table -> params:'p Sql_type.t -> 'p predicate ->
    int * (int -> Caqti.Template.Query.t)
  val relation_projection : table:table -> alias:Identifier.t -> rows:int -> 'r row -> string list * 'r Sql_type.t * int
  type 'r page_read = Page_read : ('p, 'r, [`Zero | `One | `Many]) Read.t * 'p -> 'r page_read
  val pagination_table : ('p,'r) Pagination.t -> table
  val simple_page_read : ('p,'r) Pagination.t -> 'p -> Pagination.request -> ('r page_read, Error.t) result
  val counted_page_read : ('p,'r) Pagination.t -> 'p -> Pagination.request ->
    ((int64 * (bool * 'r) option) page_read, Error.t) result
  val simple_page_result : Pagination.request -> 'r list -> 'r Pagination.simple
  val counted_page_result : Pagination.request -> (int64 * (bool * 'r) option) list -> ('r Pagination.counted, Error.t) result
  val batch_update_key : ('k,'p) batch_update -> 'k Key.t
  val batch_delete_key : 'k batch_delete -> 'k Key.t
  val batch_update_target : ('k,'p) batch_update -> batch_target
  val batch_delete_target : 'k batch_delete -> batch_target
  val batch_update_columns : ('k,'p) batch_update -> (Identifier.t * Sql_type.Adapter.descriptor) list
  type 'k keyed_request = Keyed_request :
    ('p, 'k, [`Zero | `One | `Many]) Caqti.Template.Request.t * 'p -> 'k keyed_request
  val update_batch_request : ('k,'p) batch_update -> tenant:(string * int64) option ->
    'k list -> 'p -> ('k keyed_request option,Error.t) result
  val delete_batch_request : 'k batch_delete -> tenant:(string * int64) option ->
    'k list -> ('k keyed_request option,Error.t) result
  val page_table : ('p, 'k, 'r) Keyset.t -> table
  type page_scope
  val page_scope : unit -> page_scope
  val page_request : scope:page_scope -> ('p, 'k, 'r) Keyset.t -> 'p -> ('p, 'k) Keyset.cursor option ->
    (('k * 'r) page_read, Error.t) result
  val navigation_request : scope:page_scope -> ('p,'k,'r) Keyset.t -> 'p -> ('p,'k) Keyset.navigation option ->
    (('k * 'r) page_read, Error.t) result
  val navigation_result : scope:page_scope -> ('p,'k,'r) Keyset.t -> 'p -> ('p,'k) Keyset.navigation option ->
    ('k * 'r) list -> ('r, ('p,'k) Keyset.navigation) Keyset.window
  type cursor_seek = After of string | Before of string
  val max_cursor_position_bytes : int
  (* Signature input for portable cursors, with the historical rendering where defined. *)
  val cursor_backward_statement : ('p,'k,'r) Keyset.t -> string
  val cursor_navigation : scope:page_scope -> ('p,'k,'r) Keyset.t -> 'p -> cursor_seek option ->
    (('p,'k) Keyset.navigation option,Error.t) result
  val cursor_window : ('p,'k,'r) Keyset.t -> ('r,('p,'k) Keyset.navigation) Keyset.window ->
    ('r list * string option * string option,Error.t) result
  val cursor_context : ('p,'k,'r) Keyset.t -> 'p -> (string list, Error.t) result
  val cursor_request : ('p,'k,'r) Keyset.t -> 'p -> string option -> (('k * 'r) page_read, Error.t) result
  val cursor_result : ('p,'k,'r) Keyset.t -> 'p -> ('k * 'r) list -> ('r list * string option, Error.t) result
  val page_result : scope:page_scope -> ('p, 'k, 'r) Keyset.t -> 'p -> ('k * 'r) list ->
    ('r, ('p, 'k) Keyset.cursor) Keyset.page

  (** Singular target. Raises [Invalid_argument] for a multi-source read. *)
  val target : ('p, 'r, 'm) t -> table

  (** Complete deduplicated source set for policy checks. *)
  val sources : ('p, 'r, 'm) t -> table list
  val read_statement : ('p, 'r, 'm) Read.t -> ('p, 'r, 'm) t
  val skip_locked_request : ('p, 'r) skip_locked_one -> ('p, 'r, [`Zero | `One]) Caqti.Template.Request.t
  val locked_shape : ('k, 'r) locked_read -> 'k column * string * 'r Sql_type.t
  val request : ('p, 'r, 'm) t -> ('p, 'r, 'm) Caqti.Template.Request.t
  val is_mutation : ('p, 'r, 'm) t -> bool
  val column_table : 'a column -> table
  val column_name : 'a column -> Identifier.t
  val column_scalar : 'a column -> 'a Sql_type.scalar
  val key_column : 'a Key.t -> 'a column
  val is_identity : 'a Key.t -> bool
  val table_identifier : table -> Identifier.t
  val table_sql : table -> string
  val index_key : order -> table * Identifier.t * string
end
