(** Restricted durable consumption store for single-use signed links. Only the
    reviewed [framework-signed-url-once] package and its fixtures link this library. *)

type store

(** Outcome precedence is [Expired], then [Replayed], then [Full], then
    [Admitted]: a digest already consumed is [Replayed] even when its slot is
    full. [Expired] writes nothing. [Replayed] and [Full] commit only the
    bounded sweep and the floor advance, never a consumption row. *)
type outcome = Admitted | Replayed | Expired | Full

(** [slots] maps reviewed purpose names to migration-seeded gate slots. Fails
    closed with [Invalid_config] on duplicate names or slots, an empty list,
    more than 64 entries, or any slot without a valid seeded row. Read-only probe. *)
val store : Framework_db.Postgres.pool -> slots:(string * int64) list ->
  (store, Framework_db.Error.t) result

val slot_of : store -> purpose:string -> int64 option

(** One consumption transaction for a precomputed 43-byte digest and exclusive
    expiry in epoch seconds. Database time, sampled after locking the slot's gate
    row, is authoritative. A database clock below the slot's floor returns
    [Error Invalid_data] and rolls back. At most eight expired rows are swept. *)
val consume : store -> slot:int64 -> digest:string -> expires:int64 ->
  (outcome, Framework_db.Error.t) result

(** Seed one gate slot. [capacity] is 1..65,536; [slot] is non-negative. *)
val seed_slot : slot:int64 -> capacity:int -> Framework_db.Schema.action
