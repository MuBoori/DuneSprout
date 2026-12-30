(** Test composition only. A fresh publisher records canonical codes, in
    acceptance order, without invoking handlers. Escaped publishers are closed
    when the callback returns or raises. Capacity is 1 through 256. *)
val with_fake : capacity:int -> 'a Event_bootstrap.event ->
  ('a Framework_events.publisher -> 'r) -> ('r * string list, [ `Invalid_capacity ]) result
