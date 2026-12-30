type error = Invalid_key | Invalid_limit | Invalid_chunk | Closed | Busy | Not_found
           | Forbidden | Too_large | Exists | Unavailable | Commit_unknown
type t
module Key : sig
  type t
  val of_string : string -> (t,error) result
  val segments : t -> string list
end
val make : read:(Key.t -> (string,error) result) ->
  create:(Key.t -> string -> (unit,error) result) ->
  create_stream:(Key.t -> (unit -> (string option,error) result) -> (unit,error) result) -> t
val read : t -> Key.t -> (string,error) result
val create : t -> Key.t -> string -> (unit,error) result
val create_stream : t -> Key.t -> (unit -> (string option,error) result) -> (unit,error) result

type deletion
val make_deletion : (Key.t -> (unit,error) result) -> deletion
val remove : deletion -> Key.t -> (unit,error) result
