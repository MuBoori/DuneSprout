(** The demo's process commands (outbound-02 Task 6): the compiled programs,
    [process:check] and [process:status]. *)

(** One harmless run: a registered program, its invocation and all that it must
    write to standard output. *)
type check = { program : string; invocation : Framework_process.invocation; expected : string }

(** [demo-count] and [demo-echo], both [Read_only], both run by the installed
    [framework-demo-program], which opens no file. The operator's program file
    says where it is. *)
val registry : Framework_process.Registry.t

(** The check of each program, in registry order. *)
val checks : check list

(** [run_checks ~probe ~selected checks run] is what [process:check] prints of
    [run] on the check of each [selected] program, one after the other, or with
    [probe] on every check: one row for each run with the program and [ok] (it
    ended as declared and wrote exactly the expected output), [unexpected_output]
    or the fixed error code. The flag is true when every row of a [selected]
    program is [ok]; a row of another program ([--probe-unlisted]) is shown but
    not counted.

    It stops at the first run that may have had its effect or may have left a
    process behind ([Outcome_unknown] and [Cleanup_unconfirmed], also of a probed
    program) and starts no further one. The result is then the error
    [outcome_unknown], exit 5, without rows; its message names that program,
    the earlier ones, each with the result its row would have, and the ones that
    were not started. *)
val run_checks : probe:bool -> selected:string list -> check list ->
  (Framework_process.invocation -> (Framework_process.result, Framework_process.Error.t) result) ->
  (Yojson.Basic.t * bool, Cli_output.failure) result

(** [finish ~json report] prints the envelope and returns the exit status: 0
    when the flag is true, the failure's own status for an error. When the flag
    is false the envelope still holds every row, the status is 1 and the failure
    code the audit records is [runs_failed]. *)
val finish : json:bool -> (Yojson.Basic.t * bool, Cli_output.failure) result -> int

(** [settle start run] is [start run], where [start] starts the runner, calls
    [run] and cleans up. A private directory that cannot be removed
    ([Framework_process_startup.Cleanup_failed]) or another I/O failure is
    [operation_failed], exit 5, unless [run] had already returned an error: that
    error is the result, so a cleanup failure never hides [outcome_unknown]. *)
val settle : (('a -> ('b, Cli_output.failure) result) -> ('b, Cli_output.failure) result) ->
  ('a -> ('b, Cli_output.failure) result) -> ('b, Cli_output.failure) result

(** The selection and scope of a command over [registry]
    ([Framework_process_grant]): in production from the consumed grant. *)
val programs : Framework_process.Registry.t -> (string list * Framework_process.Scope.t) Cli_command.external_programs

val commands : (Cli_command.t, Cli_command.error) result list
