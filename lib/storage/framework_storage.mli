(** Bounded local binary objects in an injected scope. *)
type t = Framework_storage_internal.t
type error = Framework_storage_internal.error =
  Invalid_key | Invalid_limit | Invalid_chunk | Closed | Busy | Not_found
  | Forbidden | Too_large | Exists | Unavailable | Commit_unknown
module Key : sig
  type t = Framework_storage_internal.Key.t
  val of_string : string -> (t,error) result
end

(** The whole object. If its name is replaced, moved or removed during the read,
    the result is the object that was opened. The store never changes an object
    in place. Where a foreign writer does, the result is usually [Unavailable],
    but not every such change can be noticed. *)
val read : t -> Key.t -> (string,error) result

(** Create an absent object. Success confirms the file and its parent directory
    were synchronized. [Commit_unknown] means that the object was published, or
    may have been, and that nobody confirmed it as durable. A fresh operation
    shows what is visible, not what is durable. *)
val create : t -> Key.t -> string -> (unit,error) result

(** Pull up to 256 nonempty chunks of at most 64 KiB, within the configured
    object budget. The object becomes visible only when the producer returns
    [Ok None] and publication succeeds. Errors, exceptions and cancellation
    unwind staging and preserve existing objects. *)
val create_stream : t -> Key.t -> (unit -> (string option,error) result) -> (unit,error) result
