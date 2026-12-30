module Time = Framework_db.Db_time
type generation = First | Second | Third
type quarantine_reason = Invalid_payload | Invalid_record
type stored = {
  active : bool; state_code : int64; attempts : int64; reason : int64;
  floor_ms : Time.t; next_ms : Time.t;
}
type terminal = Succeeded | Rejected | Exhausted | Quarantined of quarantine_reason
type phase = Waiting | Leased of generation | Terminal of terminal
type t
type action = Renew | Record_effect | Finish | Reject | Retry
type claim = Ineligible | Claimed of t * generation | Spent of t
type outcome = Lost | Expired of t | Applied of t
type error = Clock_regression | Invalid_time | Invalid_state
val waiting : floor:Time.t -> available:Time.t -> (t, error) result


(** Dormant chain stages are represented as Waiting in the public phase.
    Their storage marks them inactive until exact activation. *)
val staged : floor:Time.t -> t
val is_staged : t -> bool
val is_stopped : t -> bool
val activate : now:Time.t -> t -> (t, error) result
val stop_staged : now:Time.t -> t -> (t, error) result
val stop_waiting : now:Time.t -> t -> (t, error) result

val attempt : t -> generation option
type archived_phase = Archived_success | Archived_failure | Archived_stop
val archived_phase : t -> archived_phase option

val phase : t -> phase
val floor : t -> Time.t
val next : t -> Time.t
val claim : now:Time.t -> t -> (claim, error) result

(** The repository must persist [Expired] and confirm the transaction before
    reporting loss of ownership. [Lost] requests no write. *)
val act : generation:generation -> now:Time.t -> action -> t -> (outcome, error) result

val store : t -> stored
val restore : stored -> (t, error) result
val quarantine : now:Time.t -> quarantine_reason -> t -> (t, error) result

(** Fixed execution profile for every v1 declaration. *)
val lease_ms : int64
val handler_deadline_ms : int64
val backoff_ms : int64 * int64
