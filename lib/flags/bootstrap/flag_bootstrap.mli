type declaration = Flag_engine.declaration = Flag : 'a Framework_flags.flag -> declaration
type catalog = Flag_engine.catalog
type operator = Flag_engine.operator
type 'a change = 'a Flag_engine.change = Set of 'a | Reset | Purge
type 'a snapshot = 'a Flag_engine.snapshot = {revision:int64; assignment:'a option; override:'a option}
type receipt = Flag_engine.receipt = {operation:Framework_flags.id; actor:Framework_flags.id;
  revision:int64; target:string; action:string; previous_assignment:string option;
  previous_override:string option; at_ms:int64}
val boolean : slot:int -> name:string -> version:int -> default:bool -> ?rollout:(int * bool) -> unit ->
  (bool Framework_flags.flag,Framework_flags.error) result
val variants : slot:int -> name:string -> version:int -> equal:('a -> 'a -> bool) -> values:(string * 'a) list ->
  default:'a -> ?rollout:(int * 'a) -> unit -> ('a Framework_flags.flag,Framework_flags.error) result
val catalog : declaration list -> (catalog,Framework_flags.error) result
val inspect : operator -> 'a Framework_flags.flag -> Framework_flags.scope -> ('a snapshot,Framework_flags.error) result
val revision : operator -> (int64,Framework_flags.error) result
val change : operator -> actor:Framework_flags.id -> operation:Framework_flags.id -> expected:int64 ->
  'a Framework_flags.flag -> Framework_flags.scope -> 'a change -> (receipt,Framework_flags.error) result
val audit : operator -> Framework_flags.id -> (receipt option,Framework_flags.error) result
val advance_epoch : operator -> actor:Framework_flags.id -> operation:Framework_flags.id -> expected:int64 ->
  (receipt,Framework_flags.error) result
val audit_at : operator -> int64 -> (receipt option,Framework_flags.error) result
val id_text : Framework_flags.id -> string
