open Framework_db

type policy = {
  generation : int64;
  capacity : int;
  width_ms : int64;
  global_limit : int;
  peer_limit : int;
  identifier_limit : int;
  sweep_size : int;
}

type t
type decision = Admitted | Exhausted of int
val of_pool : policy:policy -> Postgres.pool -> (t, Error.t) result
val reserve : t -> peer:string option -> identifier:string option -> (decision, Error.t) result
val sweep : t -> (int, Error.t) result
val due_count : Postgres.pool -> int64 -> (int, Error.t) result
