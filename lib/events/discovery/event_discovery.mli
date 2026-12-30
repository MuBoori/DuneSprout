(** Project the bounded, checked catalog in event-name/version and subscriber
    order using the compiled inspect manifest's existing event entries. *)
val entries : Event_plan.catalog -> Yojson.Basic.t list
