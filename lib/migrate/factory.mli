(** Deterministic, in-memory example data. Factory callbacks must be pure. *)
type point = private { seed : int64; index : int }
type 'a t
val define : (point -> 'a) -> 'a t
val state : ('a -> 'a) -> 'a t -> 'a t
val maximum_rows : int

(** [seed] is in 0..2147483647. Indices start at zero. *)
val make : seed:int64 -> count:int -> 'a t -> 'a list option

(** Children receive a zero-based index local to the parent. Supply the parent
    identity explicitly when deriving child natural keys. The total number of
    parents and children must fit [maximum_rows]. Bounds are checked before
    child callbacks execute. *)
val related : seed:int64 -> parents:'a list -> per_parent:int -> ('a -> 'b t) ->
  ('a * 'b list) list option
