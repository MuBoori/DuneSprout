(** The demo's outbound commands (outbound-01 Task 9): the compiled endpoints,
    [outbound:check] and [outbound:status]. *)

(** [status-local] and [status-other]: external endpoints on [localhost],
    whose loopback address every external endpoint refuses, so no command
    here reaches a server. *)
val registry : Framework_outbound.Registry.t

(** [report ~selected results] is what [outbound:check] prints: one row per
    call with the endpoint and [ok] (a complete response with a 2xx status),
    [http_status:<code>] (any other complete response) or the fixed error
    code. The flag is true when every row of a [selected] endpoint is [ok];
    a row of another endpoint ([--probe-unlisted]) is shown but not counted.
    A result of any row that leaves the outcome open ([Outcome_unknown]) is
    instead the error [outcome_unknown], exit 5, with no row. *)
val report : selected:string list ->
  (string * (Framework_outbound.Response.t, Framework_outbound.Error.t) result) list ->
  (Yojson.Basic.t * bool, Cli_output.failure) result

(** [call_endpoints ~probe ~selected call] is the [report] of [call] on each
    [selected] endpoint of the registry, or with [probe] on every declared
    one, in registry order. *)
val call_endpoints : probe:bool -> selected:string list ->
  (Framework_outbound.Endpoint.t -> (Framework_outbound.Response.t, Framework_outbound.Error.t) result) ->
  (Yojson.Basic.t * bool, Cli_output.failure) result

(** [finish ~json report] prints the envelope and returns the exit status: 0
    when the flag is true, the failure's own status for an error. When the
    flag is false the envelope still holds every row, the status is 1 and the
    failure code the audit records is [calls_failed]. *)
val finish : json:bool -> (Yojson.Basic.t * bool, Cli_output.failure) result -> int

(** [settle start run] is [start run], where [start] starts the client, calls
    [run] and cleans up. A snapshot that cannot be removed
    ([Framework_outbound_startup.Cleanup_failed]) or another I/O failure is
    [operation_failed], exit 5, unless [run] had already returned an error:
    that error is the result, so a cleanup failure never hides
    [outcome_unknown]. *)
val settle : (('a -> ('b, Cli_output.failure) result) -> ('b, Cli_output.failure) result) ->
  ('a -> ('b, Cli_output.failure) result) -> ('b, Cli_output.failure) result

val commands : (Cli_command.t, Cli_command.error) result list
