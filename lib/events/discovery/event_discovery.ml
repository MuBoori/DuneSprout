let listener_entry (listener : Event_plan.listener) =
  let delivery = match listener.mode with
    | Synchronous -> ["delivery", `String "synchronous"]
    | Queued {job_name; job_version} ->
        ["delivery", `String "queued"; "job", `Assoc ["name", `String job_name; "version", `Int job_version]] in
  `Assoc (["name", `String listener.name; "version", `Int listener.version;
           "slot", `Int listener.slot; "order", `Int listener.order] @ delivery)

let event_entry (event : Event_plan.description) =
  `Assoc ["name", `String event.name; "version", `Int event.version;
          "payload", `Assoc ["kind", `String "enum"; "max_bytes", `Int event.max_bytes;
                             "codes", `List (List.map (fun code -> `String code) event.codes)];
          "listeners", `List (List.map listener_entry event.listeners)]

let entries catalog = List.map event_entry (Event_plan.descriptions catalog)
