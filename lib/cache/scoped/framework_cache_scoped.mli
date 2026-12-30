(** Scoped application cache operations. A trusted composition root injects
    this handle. It carries no store construction or lease administration. *)
type t = Framework_cache.Caller.t
type ttl = Framework_cache.ttl
type policy = Framework_cache.Caller.policy
type error = Framework_cache.error =
  Invalid_input | Capacity | Overflow | Corrupt | Configuration | Unavailable | Commit_unknown
type 'a load_error = 'a Framework_cache.Caller.load_error =
  Store of error | Compute of 'a | Wait_timeout | Lease_lost

module Tag : sig
  type t = Framework_cache.Tag.t
  val make : string -> (t,error) result
end

module Key : sig
  type 'a t = 'a Framework_cache.Key.t
  val text : ?max_bytes:int -> string -> (string t,error) result
  val bool : string -> (bool t,error) result
  val counter : string -> (int64 t,error) result
end

val ttl_ms : int64 -> (ttl,error) result
val policy : lease:ttl -> wait_ms:int64 -> (policy,error) result
val get : t -> 'a Key.t -> ('a option,error) result
val put : ?tags:Tag.t list -> t -> 'a Key.t -> ttl:ttl -> 'a -> (unit,error) result
val add : ?tags:Tag.t list -> t -> 'a Key.t -> ttl:ttl -> 'a -> (bool,error) result
val touch : t -> 'a Key.t -> ttl:ttl -> (bool,error) result

(** Remove matching entries and pending fills in the injected namespace.
    Return the number of live values removed. *)
val invalidate_tag : t -> Tag.t -> (int,error) result

val invalidate : t -> 'a Key.t -> (bool,error) result
val increment : t -> int64 Key.t -> initial:int64 -> delta:int64 -> ttl:ttl -> (int64,error) result

(** Wait up to the configured duration for a competing fill, or compute once.
    The callback runs outside the cache transaction and may be overtaken
    after expiry. A lost fence cannot publish. *)
val get_or_compute : ?tags:Tag.t list -> t -> 'a Key.t -> ttl:ttl -> policy:policy ->
  (unit -> ('a,'e) result) -> ('a,'e load_error) result

type pending = Framework_cache.After_commit.pending

(** Queue an invalidation using a pending plan injected by trusted database
    composition. Staging performs no cache operation. *)
val defer_invalidate : pending -> t -> 'a Key.t -> (unit,error) result

type durable_pending = Framework_cache.Durable.pending

(** Stage a typed target in an injected durable plan bound to one namespace. *)
val defer_durable : durable_pending -> 'a Key.t -> (unit,error) result
