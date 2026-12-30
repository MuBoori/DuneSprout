(** Typed declarations for explicit repository read capabilities. A public model
    has a declared non-null bigint key. A tenant model has a tenant-local bigint
    key and its registered shared-table layout. *)
type 'model model
type packed = Model : 'm model -> packed
type 'model key
val public : int64 Query.Key.t -> 'm model
val tenant : unique_name:string -> Schema.Tenant_v1.t -> 'm model

(** Enroll a declaration in live-only model relations and guarded relation changes. *)
val soft_delete : history:Schema.Model_v1.t -> 'm model -> 'm model
val key : 'm model -> int64 -> 'm key
val id : 'm key -> int64

type ('parent,'child) reference
val required : name:string -> child:'c model -> int64 Query.column -> parent:'p model -> ('p,'c) reference
val optional : name:string -> child:'c model -> int64 option Query.column -> parent:'p model -> ('p,'c) reference
val foreign_key : ('p,'c) reference -> Schema.Foreign_key.t
type ('parent,'child) unique_reference
val unique : name:string -> ('p,'c) reference -> ('p,'c) unique_reference
val uniqueness : ('p,'c) unique_reference -> Schema.Unique.t

type ('model,'a) item = private { key:'model key; value:'a }
type 'a page = private { items:'a list; has_more:bool }
type ('source,'value) t
val has_many : ('p,'c) reference -> limit:int -> 'r Query.row -> ('p,('c,'r) item page) t
val has_one : ('p,'c) unique_reference -> 'r Query.row -> ('p,('c,'r) item option) t
val belongs_to : ('p,'c) reference -> 'r Query.row -> ('c,('p,'r) item option) t

(** Select parents by the presence or absence of a visible child matching a
    bound predicate. Returned parent keys are scoped to the reader. *)
type ('params,'parent,'row) parent_filter
val where_has : ('p,'c) reference -> params:'params Sql_type.t -> 'row Query.row ->
  where:'params Query.predicate -> child_where:'params Query.predicate -> limit:int ->
  ('params,'p,'row) parent_filter
val where_doesnt_have : ('p,'c) reference -> params:'params Sql_type.t -> 'row Query.row ->
  where:'params Query.predicate -> child_where:'params Query.predicate -> limit:int ->
  ('params,'p,'row) parent_filter

(** Compare the number of visible matching children with a declared threshold
    from 0 through 1,000. The result contains parent rows. *)
val where_has_count : comparison:[ `Eq | `Ne | `Lt | `Le | `Gt | `Ge ] -> count:int ->
  ('p,'c) reference -> params:'params Sql_type.t -> 'row Query.row ->
  where:'params Query.predicate -> child_where:'params Query.predicate -> limit:int ->
  ('params,'p,'row) parent_filter

(** Each junction row relates exactly one source/target pair. Install both
    declared foreign keys and [junction_unique]. The result retains explicitly
    selected pivot fields beside the target projection. *)
type ('source,'target,'pivot) junction
val junction : name:string -> source:('s,'j) reference -> target:('d,'j) reference -> ('s,'d,'j) junction
val junction_unique : ('s,'d,'j) junction -> Schema.Unique.t
val reverse : ('s,'d,'j) junction -> ('d,'s,'j) junction
val many_to_many : ('s,'d,'j) junction -> limit:int -> pivot:'jrow Query.row -> 'r Query.row ->
  ('s,('d,'r * 'jrow) item page) t
val count : ('s,'v) t -> ('s,int64) t

(** Closed tagged associations use one declared foreign key for each target
    model. Tags are exact bounded identifier strings. Case projections and
    injections are trusted, pure model declarations. *)
type 's discriminator
type ('s,'v) case
type ('s,'v) polymorphic
val discriminator : source:'s model -> string Query.column -> 's discriminator
val case : 's discriminator -> tag:string -> ('d,'s) reference -> 'r Query.row ->
  inject:(('d,'r) item -> 'v) -> ('s,'v) case
val polymorphic : ('s,'v) case list -> ('s,'v) polymorphic
val matching_children : ('s,'v) polymorphic -> tag:string -> ('d,'s) reference -> limit:int -> 'r Query.row ->
  ('d,('s,'r) item page) t

module Adapter : sig
  val soft_deleted_model : 'm model -> bool
  val table : 'm model -> Query.table
  val identity : 'm model -> int64 Query.column
  val layout : 'm model -> Schema.Tenant_v1.t option
  val key_in_scope : 'm model -> Query.Adapter.page_scope -> actor:int64 option -> tenant:int64 option -> 'm key -> bool
  val scoped_key : 'm model -> Query.Adapter.page_scope -> actor:int64 option -> tenant:int64 option -> int64 -> 'm key
  type allowlist
  val public_models : packed list -> (allowlist,Error.t) result
  val tenant_models : packed list -> (allowlist * Schema.Tenant_v1.t list,Error.t) result
  type 'a query = Read : ('p,'r,[`Zero | `One | `Many]) Caqti.Template.Request.t *
    'p * ('r list -> ('a,Error.t) result) -> 'a query
  val prepare_parents_for_database : allowlist -> database:Query.Adapter.page_scope ->
    tenant:int64 option -> actor:int64 option -> ('params,'p,'r) parent_filter -> 'params ->
    (('p,'r) item list query,Error.t) result
  val prepare : allowlist -> tenant:int64 option -> actor:int64 option -> ('p,'v) t -> 'p key list ->
    (('p key * 'v) list query option,Error.t) result
  val prepare_for_database : allowlist -> database:Query.Adapter.page_scope -> tenant:int64 option -> actor:int64 option -> ('p,'v) t -> 'p key list ->
    (('p key * 'v) list query option,Error.t) result
  val prepare_cases : allowlist -> tenant:int64 option -> actor:int64 option -> ('s,'v) polymorphic -> 's key list ->
    (('s key * 'v option) list query list,Error.t) result
  val prepare_cases_for_database : allowlist -> database:Query.Adapter.page_scope -> tenant:int64 option -> actor:int64 option -> ('s,'v) polymorphic -> 's key list ->
    (('s key * 'v option) list query list,Error.t) result
  val combine : 's key list -> ('s key * 'v option) list list -> (('s key * 'v option) list,Error.t) result

end

(** One fixed replacement field on a related target, declared by the reviewed
    repository. Bind to an independent write authority at startup. *)
module Change : sig
  type ('source,'target,'value) t
  type outcome = Changed of int | Already_at_value of int
  val children : ('s,'t) reference -> 'v Query.column -> ('s,'t,'v) t
  val related : ('s,'t,'p) junction -> 'v Query.column -> ('s,'t,'v) t
  module Adapter : sig
    type ('s,'t,'v) change = ('s,'t,'v) t
    type 'v plan = {
      requested:int64 list;
      lock:((int64 * string * int64 option),int64,[`Zero | `One | `Many]) Caqti.Template.Request.t;
      keys:int64 * string * int64 option;
      state:((int64 * string * int64 option * 'v * 'v),(int * int * int),[`One]) Caqti.Template.Request.t;
      update:((int64 * string * int64 option * 'v * 'v),unit,[`Zero]) Caqti.Template.Request.t;
      values:int64 * string * int64 option * 'v * 'v;
    }
    val layouts : ('s,'t,'v) change -> Schema.Tenant_v1.t list option
    val prepare : ('s,'t,'v) change -> database:Query.Adapter.page_scope -> actor:int64 option -> tenant:int64 option ->
      source:'s key -> targets:'t key list -> expected:'v -> replacement:'v -> ('v plan,Error.t) result
  end
end
