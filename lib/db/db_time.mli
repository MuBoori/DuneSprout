type t = Sql_type.epoch_ms
type span
val scalar : t Sql_type.scalar

(** UTC epoch milliseconds from 0 through 253402300799999 inclusive. *)
val of_epoch_ms : int64 -> (t, Error.t) result
val to_epoch_ms : t -> int64

(** Positive duration of at most 31 days. *)
val span_ms : int64 -> (span, Error.t) result
val add : t -> span -> (t, Error.t) result
val compare : t -> t -> int
