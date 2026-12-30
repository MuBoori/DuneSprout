(** A normal application module receives a reader and a typed declaration. *)
let compact_layout ~reader ~flag ~tenant ~user =
  Framework_flags.resolve reader flag (Framework_flags.user ~tenant ~user)

(** Presentation policy for this page. Propagate ambiguous writes and damaged
    or mismatched state to the caller for reconciliation. *)
let layout_with_default ~reader ~flag ~tenant ~user =
  match compact_layout ~reader ~flag ~tenant ~user with
  | Error Framework_flags.Unavailable -> Ok (Framework_flags.default flag)
  | result -> result
