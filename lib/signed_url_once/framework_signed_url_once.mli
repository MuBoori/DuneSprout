(** Durable at-most-once admission for single-use signed local links. The
    consumption table stores only link digests, expiries and gate slots. *)

type store = Framework_signed_url_once_internal.store
type error = Unregistered_purpose

(** [slots] maps reviewed purpose names to migration-seeded gate slots.
    Fails closed on duplicate names, duplicate slots, an empty list, more than
    64 entries, or any slot without a valid seeded row. Read-only probe. *)
val store : Framework_db.Postgres.pool -> slots:(string * int64) list ->
  (store, Framework_db.Error.t) result

(** At-most-once route: stateless screening, then one confirmed consumption
    commit, then [handler]. Refuses a verifier whose purpose has no slot. *)
val route_once : 'p Framework_signed_url.verifier -> store ->
  ('p,'i) Framework_signed_url.once_endpoint -> ('i -> Framework_http.Http.response) ->
  (Framework_http.Http.route, error) result

module Migration : sig
  (** Seed one gate slot for an application purpose in the application's own
      migration. [capacity] is 1..65,536. *)
  val seed_slot : slot:int64 -> capacity:int -> Framework_db.Schema.action
end
