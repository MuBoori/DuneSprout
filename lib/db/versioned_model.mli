(** Opt-in optimistic model declarations. The stored row includes a database
    incarnation, revision and timestamps. A snapshot belongs to its model and
    authenticated scope. *)
type ('m,'v) t
type 'm revision
type ('m,'v) snapshot
type 'm read_scope
type ('m,'r) projection

(** Typed predicates bind their values and can only narrow reads of this model. *)
val scope : 'm Relation.model -> params:'p Sql_type.t -> where:'p Query.predicate -> 'p -> 'm read_scope

(** Explicit projected reads return the selected fields without mutation snapshots. *)
val project : 'm Relation.model -> 'r Query.row -> ('m,'r) projection

module Fields : sig
  type 'a t
  val field : 'a Query.column -> 'a t
  val pair : 'a t -> 'b t -> ('a * 'b) t
end

(** Declare a typed writable record. Each field is distinct, belongs to the
    model table, and is registered for insert and update on tenant models.
    The record may contain up to 26 fields within the standard read budget.
    Create and replacement validate all submitted values and check every
    returned field, using PostgreSQL equality for JSONB. *)
val declare_fields : ?default_scope:'m read_scope -> 'm Relation.model -> history:Schema.Model_v1.t ->
  fields:'v Fields.t -> ('m,'v) t

(** JSONB create and replacement receipts use PostgreSQL value equality. *)
val declare : ?default_scope:'m read_scope -> 'm Relation.model -> history:Schema.Model_v1.t -> field:'v Query.column -> ('m,'v) t
val key : ('m,'v) snapshot -> 'm Relation.key
val value : ('m,'v) snapshot -> 'v
val revision : ('m,'v) snapshot -> 'm revision
val revision_number : 'm revision -> int64
val created_at : ('m,'v) snapshot -> Db_time.t
val updated_at : ('m,'v) snapshot -> Db_time.t
val deleted_at : ('m,'v) snapshot -> Db_time.t option

type visibility = Live | With_deleted | Only_deleted

type ('m,'v) change = Create of 'v | Replace of ('m,'v) snapshot * 'v | Delete of ('m,'v) snapshot
type ('m,'v) event = Created of ('m,'v) snapshot | Replaced of ('m,'v) snapshot * ('m,'v) snapshot | Deleted of ('m,'v) snapshot
type ('scope,'m,'v) hooks = {
  before : 'scope -> ('m,'v) change -> (unit,Error.t) result;
  after : 'scope -> ('m,'v) event -> (unit,Error.t) result;
}
val no_hooks : ('scope,'m,'v) hooks

module Adapter : sig
  type io = { rows : 'p 'r. ('p,'r,[`Zero|`One|`Many]) Caqti.Template.Request.t -> 'p -> ('r list,Error.t) result }
  type scope
  val scope : database:Query.Adapter.page_scope -> actor:int64 option -> tenant:int64 option -> scope
  val layout : ('m,'v) t -> Schema.Tenant_v1.t option
  val find : ?scope:'m read_scope -> io -> scope -> ('m,'v) t -> visibility -> 'm Relation.key -> (('m,'v) snapshot option,Error.t) result
  val find_projected : ?scope:'m read_scope -> io -> scope -> ('m,'v) t -> ('m,'r) projection ->
    'm Relation.key -> ('r option,Error.t) result
  val mutate : io -> scope -> ('m,'v) t -> ('ctx,'m,'v) hooks -> 'ctx -> ('m,'v) change -> (('m,'v) event,Error.t) result
  val restore : io -> scope -> ('m,'v) t -> ('m,'v) snapshot -> (('m,'v) snapshot,Error.t) result
  val force_delete : io -> scope -> ('m,'v) t -> ('m,'v) snapshot -> (unit,Error.t) result
end
