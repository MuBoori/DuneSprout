(* Operator status: a bounded read over the dedicated framework_monitor
   login. Output is counts, positions and database times only. It is a
   read-class thunk behind the gate; it is not audited and production needs
   no --force. *)
open Cmdliner
open Cli_output
module P = Framework_db.Postgres
module M = P.Monitor_adapter
module Binding = Framework_db.Connection_binding

(* FRAMEWORK_MONITOR_DATABASE_URL, login framework_monitor, private socket. *)
let binding = Binding.local_runtime ~name:"monitor" ~setting:"FRAMEWORK_MONITOR_DATABASE_URL"
    ~user:"framework_monitor"

(* Counts come from bounded aggregates over int8 columns; a value beyond
   OCaml's native int (the schema maximum) is refused rather than wrapped. *)
exception Out_of_range
let count value =
  if Int64.compare value 0L < 0 || Int64.compare value (Int64.of_int max_int) > 0 then raise Out_of_range
  else `Int (Int64.to_int value)

let status_json (s : M.status) =
  `Assoc [
    "database_time_ms", count s.database_time_ms;
    "queue", `Assoc [
      "waiting", count s.queue.waiting; "leased", count s.queue.leased;
      "expired_leases", count s.queue.expired_leases; "failed", count s.queue.failed;
      "oldest_waiting_ms", (match s.queue.oldest_waiting_ms with Some ms -> count ms | None -> `Null)];
    "audit", (match s.audit with
      | None -> `Null
      | Some a -> `Assoc ["head_position", count a.head_position; "capacity", count a.capacity;
                          "remaining", count a.remaining; "unresolved_intents", count a.unresolved_intents])]

let unavailable () = fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted"

let status json =
  let result =
    match Binding.resolve ~read:Sys.getenv_opt binding with
    | Error Binding.Missing -> fail 2 "missing_configuration" "FRAMEWORK_MONITOR_DATABASE_URL is required"
    | Error Binding.Invalid -> fail 2 "invalid_configuration" "Invalid monitor database configuration"
    | Ok config ->
        let read =
          try Eio_main.run @@ fun env ->
            P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> P.use pool M.status)
          with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> Error Framework_db.Error.Database in
        match read with
        | Ok status -> (try Ok (status_json status) with Out_of_range -> unavailable ())
        | Error Framework_db.Error.Unsafe_role ->
            fail 4 "unsafe_database_role" "The monitor login holds unexpected or missing privileges or roles"
        | Error _ -> unavailable () in
  emit ~json "ops:status" result

let commands =
  let json = Arg.(value & flag & info ["json"] ~doc:"Emit the versioned JSON status snapshot.") in
  [
    Cli_command.make_read ~name:"ops:status"
      ~doc:"Report queue backlog, lease, failure and audit head counts through the monitor login."
      ~json ~scope:Plain_read Term.(const (fun json () -> status json) $ json);
  ]
