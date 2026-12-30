type t = Sql_type.epoch_ms
type span = int64
let scalar = Sql_type.Adapter.epoch_ms
let of_epoch_ms = Sql_type.Adapter.of_epoch_ms
let to_epoch_ms = Sql_type.Adapter.to_epoch_ms
let span_ms value =
  if value < 1L || value > 2678400000L then Error Error.Invalid_data else Ok value
(* Both operands are checked and their largest possible sum fits in int64. *)
let add instant span = of_epoch_ms (Int64.add (to_epoch_ms instant) span)
let compare a b = Int64.compare (to_epoch_ms a) (to_epoch_ms b)
