type error = Invalid | Unregistered | Pin_mismatch | Corrupt | Full | Audit_full
           | Conflict | Unavailable | Commit_unknown
type id
type scope
type 'a flag
type declaration = Flag : 'a flag -> declaration
type catalog
type reader
type operator
val id : string -> (id,error) result
val id_text : id -> string
val global : scope
val tenant : id -> scope
val user : tenant:id -> user:id -> scope
val default : 'a flag -> 'a
val resolve : reader -> 'a flag -> scope -> ('a,error) result
val slot : 'a flag -> int
val logical_key : 'a flag -> int64
val pin : 'a flag -> string
val declarations : catalog -> declaration list
module Description : sig
  type contract = Boolean of {default:bool; rollout:(int * bool) option}
                | Variant of {labels:string list; default:string; rollout:(int * string) option}
  type t = {slot:int; name:string; version:int; pin:string; contract:contract}
end
val descriptions : catalog -> Description.t list
val max_rows : int
val ( let* ) : ('a,'e) result -> ('a -> ('b,'e) result) -> ('b,'e) result
type table = Assignment | Override
type receipt = {operation:id; actor:id; revision:int64; target:string; action:string;
                previous_assignment:string option; previous_override:string option; at_ms:int64}
type tx = {revision:int64; pin:int -> (string option,error) result;
  get:table -> string -> (string option,error) result;
  count:table -> (int,error) result;
  put:table -> fresh:bool -> string -> string -> (unit,error) result;
  remove:table -> string -> (unit,error) result;
  audit:id -> (receipt option,error) result; operation_at:int64 -> (id option,error) result;
  append:receipt -> (unit,error) result; now:unit -> (int64,error) result}
type backend = {run:'a. (tx -> ('a,error) result) -> ('a,error) result}
val reader : catalog -> backend -> reader
val operator : catalog -> backend -> operator
type 'a change = Set of 'a | Reset | Purge
type 'a snapshot = {revision:int64; assignment:'a option; override:'a option}
val boolean : slot:int -> name:string -> version:int -> default:bool -> ?rollout:(int * bool) -> unit ->
  (bool flag,error) result
val variants : slot:int -> name:string -> version:int -> equal:('a -> 'a -> bool) -> values:(string * 'a) list ->
  default:'a -> ?rollout:(int * 'a) -> unit -> ('a flag,error) result
val catalog : declaration list -> (catalog,error) result
val inspect : operator -> 'a flag -> scope -> ('a snapshot,error) result
val revision : operator -> (int64,error) result
val change : operator -> actor:id -> operation:id -> expected:int64 ->
  'a flag -> scope -> 'a change -> (receipt,error) result
val audit : operator -> id -> (receipt option,error) result
val advance_epoch : operator -> actor:id -> operation:id -> expected:int64 ->
  (receipt,error) result
val audit_at : operator -> int64 -> (receipt option,error) result
