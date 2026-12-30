# Typed collections

Use `Framework_core.Collection` with ordinary OCaml lists and sequences.
`map` and `filter` keep encounter order. `reduce ~init` folds from left
to right and returns the initial accumulator for an empty list.

For example, a report can total items by state and display the states in
the order they first occurred.

```ocaml
module C = Framework_core.Collection

let totals rows =
  C.group_by ~compare:String.compare ~key:fst rows
  |> C.map (fun (state, entries) ->
       state, C.reduce ~init:0 (fun sum (_, count) -> sum + count) entries)

let example = totals ["pending", 2; "done", 4; "pending", 3]
(* ["pending", 5; "done", 4] *)
```

`group_by` evaluates the projection once per item. Supply a total ordering
for the key type. Its negative, zero and positive results must consistently
mean less than, equal and greater than, and the ordering must be transitive.
Keep keys stable during grouping. Keys that compare equal share a group, represented by the
first such key seen. Repeated items stay in their group. Grouping a finite
list uses O(n) storage and O(n log(g + 1)) comparisons for n items and g
distinct keys.

## Lazy traversal

`chunk ~size source` accepts an `'a Seq.t` and returns a sequence of lists.
A nonpositive size returns `None`. A successful call leaves the source
untouched until the consumer requests a chunk. The final chunk may be short.
Empty input yields no chunks. If the input is single-pass, consume each
returned tail once.

```ocaml
let first_batch source =
  Option.bind (C.chunk ~size:50 source) Seq.uncons
```

The result contains the first batch and the remaining sequence. Reading one
batch takes at most 50 items, with no read ahead into the next batch. This
works with infinite sources and allows early termination. The caller chooses
the batch size. For a request-selected size, enforce the endpoint’s numeric
limit in its request schema. Live database
cursors retain their existing scope and lifetime rules. Native OCaml
operations such as `Seq.map` can transform individual items before chunking.
