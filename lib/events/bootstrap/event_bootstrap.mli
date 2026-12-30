(** Reviewed composition. Payload values must be immutable and [equal] a
    stable, total equivalence relation. Handlers receive only their payload. *)
type 'a event
type 'a listener
type declaration = Event : 'a event -> declaration
type subscription = Listener : 'a listener -> subscription
type binding
type registry
type registry_error = Invalid_declaration | Duplicate | Missing_binding | Foreign_declaration | Limit
type decision = Framework_events.decision = Accept | Refuse

val enum : name:string -> version:int -> ('a * string) list -> equal:('a -> 'a -> bool) ->
  ('a event, registry_error) result
val listener : 'a event -> name:string -> version:int -> slot:int -> order:int ->
  ('a listener, registry_error) result
val bind : 'a listener -> ('a -> decision) -> binding
val registry : declaration list -> subscription list -> binding list -> (registry, registry_error) result
val publisher : registry -> 'a event -> ('a Framework_events.publisher, registry_error) result

type subscriber = private { name : string; version : int; slot : int; order : int }
type description = private {
  name : string; version : int; codes : string list; max_bytes : int; subscribers : subscriber list;
}
val descriptions : registry -> description list

val name : 'a event -> string
val version : 'a event -> int
val codec : 'a event -> 'a Queue_declaration.codec
val same_event : 'a event -> 'b event -> bool
val subscriber : 'a listener -> subscriber
val contains : registry -> 'a event -> bool
val decode : 'a event -> string -> 'a option
val encode : 'a event -> 'a -> string option
