(** Typed operations over ordinary OCaml lists and sequences. *)

val map : ('a -> 'b) -> 'a list -> 'b list
val filter : ('a -> bool) -> 'a list -> 'a list

(** Fold from left to right. An empty input returns [init]. *)
val reduce : init:'acc -> ('acc -> 'a -> 'acc) -> 'a list -> 'acc

(** Group by a projected key using the supplied total ordering. Keys that
    compare equal share a group. The ordering must stay consistent throughout
    the call, including for mutable keys. The first encountered key represents the
    group. Groups and their members keep encounter order, including duplicates.
    [key] is evaluated once per item. *)
val group_by : compare:('key -> 'key -> int) -> key:('a -> 'key) ->
  'a list -> ('key * 'a list) list

(** Return lazy, nonempty chunks of at most [size] items. A nonpositive size
    returns [None] without forcing the source. Each requested chunk consumes
    only its own items and a possible end marker. The result retains the
    source's traversal semantics, including single-pass use. The caller
    supplies the chunk bound. *)
val chunk : size:int -> 'a Seq.t -> 'a list Seq.t option
