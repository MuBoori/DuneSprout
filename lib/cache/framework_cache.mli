(** Optional bounded cache authority. A scoped handle exposes one namespace. *)
type error = Invalid_input | Capacity | Overflow | Corrupt | Configuration | Unavailable | Commit_unknown
type limits
type ttl
type namespace
type t
type scoped

val limits : entries:int -> bytes:int -> (limits,error) result
val ttl_ms : int64 -> (ttl,error) result
val namespace : string -> (namespace,error) result
val scope : t -> namespace -> scoped

module Tag : sig
  type t
  val make : string -> (t,error) result
end

module Key : sig
  type 'a t
  val text : ?max_bytes:int -> string -> (string t,error) result
  val bool : string -> (bool t,error) result
  val counter : string -> (int64 t,error) result
end

val get : scoped -> 'a Key.t -> ('a option,error) result
val put : ?tags:Tag.t list -> scoped -> 'a Key.t -> ttl:ttl -> 'a -> (unit,error) result

(** Add only when this value has no unexpired entry. *)
val add : ?tags:Tag.t list -> scoped -> 'a Key.t -> ttl:ttl -> 'a -> (bool,error) result
val touch : scoped -> 'a Key.t -> ttl:ttl -> (bool,error) result

(** Remove matching values and fill fences from this namespace. Return the
    number of live values removed. Tagged storage is required. *)
val invalidate_tag : scoped -> Tag.t -> (int,error) result

val invalidate : scoped -> 'a Key.t -> (bool,error) result

(** Add to an existing counter and preserve its deadline. [initial] is
    incremented by [delta] when the counter is missing or expired. *)
val increment : scoped -> int64 Key.t -> initial:int64 -> delta:int64 -> ttl:ttl -> (int64,error) result

type lock_key
type lease
val lock_key : string -> (lock_key,error) result

(** Try once for a key without a live lease. Database operations may wait
    for their bounded transaction gate. *)
val acquire : scoped -> lock_key -> ttl:ttl -> (lease option,error) result

(** Extend a still-live lease from the storage clock, keeping its token and
    existing deadline if the proposed deadline is earlier. Return [false]
    after expiration, release or replacement. *)
val renew : scoped -> lease -> ttl:ttl -> (bool,error) result

(** Release only a still-live lease owned by this store and namespace. *)
val release : scoped -> lease -> (bool,error) result

module Memory : sig

  (** Process-local storage using a monotonic clock, usable across domains. *)
  val create : limits -> t
end

module Postgres : sig

  (** Apply these actions as migration owner before constructing a runtime cache. *)
  val install : limits -> Framework_db.Schema.action list
  val remove : Framework_db.Schema.action list

  (** Register this forward migration after [install]. Restart cache clients
      and durable workers with tagged mode enabled after the migration. *)
  val enable_tags : Framework_db.Schema.action list

  (** Use a dedicated bounded pool on the same database as the installed cache.
      Set [tagged] after applying [enable_tags]. *)
  val bind : ?tagged:bool -> pool:Framework_db.Postgres.pool -> limits -> (t,error) result
end

(** The composition root injects a monotonic clock and one scoped cache handle. *)
module Caller : sig
  type t
  type policy
  type 'a load_error = Store of error | Compute of 'a | Wait_timeout | Lease_lost

  val attach : clock:_ Eio.Time.Mono.t -> scoped -> t

  (** Borrow a handle for the callback and its originating fiber. Calls from
      another fiber or after return fail with [Unavailable]. *)
  val with_caller : clock:_ Eio.Time.Mono.t -> scoped -> (t -> 'a) -> 'a
  val policy : lease:ttl -> wait_ms:int64 -> (policy,error) result
  val get : t -> 'a Key.t -> ('a option,error) result
  val put : ?tags:Tag.t list -> t -> 'a Key.t -> ttl:ttl -> 'a -> (unit,error) result
  val add : ?tags:Tag.t list -> t -> 'a Key.t -> ttl:ttl -> 'a -> (bool,error) result
  val touch : t -> 'a Key.t -> ttl:ttl -> (bool,error) result
  val invalidate_tag : t -> Tag.t -> (int,error) result
  val invalidate : t -> 'a Key.t -> (bool,error) result
  val increment : t -> int64 Key.t -> initial:int64 -> delta:int64 -> ttl:ttl -> (int64,error) result

  (** Compute outside the storage transaction, or observe the active owner's
      committed value. Publishing requires a still-live internal fence. *)
  val get_or_compute : ?tags:Tag.t list -> t -> 'a Key.t -> ttl:ttl -> policy:policy ->
    (unit -> ('a,'e) result) -> ('a,'e load_error) result
end

(** Stage bounded invalidations during a database transaction. *)
module After_commit : sig
  type pending
  type outcome = Finished of (bool,error) result | Interrupted | Not_started
  type 'a confirmed = {value:'a;invalidations:outcome list}

  (** Stage an invalidation with the caller's authorized namespace. A rejected
      stage on live work makes the originating transaction rollback-only. *)
  val invalidate : pending -> Caller.t -> 'a Key.t -> (unit,error) result

  (** Apply up to 16 staged invalidations, in order, after a confirmed commit. *)
  val run : pool:Framework_db.Postgres.pool ->
    (Framework_db.Postgres.Unit_of_work.t -> pending -> ('a,Framework_db.Error.t) result) ->
    ('a confirmed,Framework_db.Error.t) result
end

(** A durable outbox and its target cache share one PostgreSQL database.
    Staging, worker binding and delivery are separate authorities. *)
module Durable : sig
  type producer
  type pending
  type worker

  (** Install after [Postgres.install]. The outbox depends on the cache gate. *)
  val install : Framework_db.Schema.action list

  (** Register a separate forward migration on a drained legacy outbox.
      The guarded runtime requires this upgrade before accepting records. *)
  val isolate : Framework_db.Schema.action list
  val enroll : login:string -> namespace -> Framework_db.Schema.action
  val revoke_producer : login:string -> Framework_db.Schema.action

  val producer : pool:Framework_db.Postgres.pool -> namespace -> producer

  (** Run application work and append its staged invalidations in one transaction. *)
  val run : producer ->
    (Framework_db.Postgres.Unit_of_work.t -> pending -> ('a,Framework_db.Error.t) result) ->
    ('a,Framework_db.Error.t) result

  val defer : pending -> 'a Key.t -> (unit,error) result
  val worker : ?tagged:bool -> pool:Framework_db.Postgres.pool -> limits -> (worker,error) result
  val pending : worker -> (int,error) result

  (** Clear up to 16 typed invalidation targets and acknowledge them in one
      transaction. Failed transactions retain their pending work. An uncertain
      acknowledgement can be reconciled by polling the backlog again. *)
  val deliver : worker -> limit:int -> (int,error) result
end
