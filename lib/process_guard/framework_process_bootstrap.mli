(** Restricted production entry point of the process runner (outbound-02). It
    pins the guard SHA-256 of this build's provenance record (a private module
    of this library): only a guard whose bytes have that digest is ever copied
    and started. *)

val with_started : Eio_unix.Stdenv.base -> Framework_process_startup.settings option ->
  Framework_process_internal.Registry.t -> (Framework_process_startup.started -> 'a) -> 'a

(** [with_runner ?on_end env settings registry run] runs startup, then [run] with the
    runner and the state of each program. The environment is that of
    [FRAMEWORK_ENV]; unset or invalid is production. When [run] returns or
    raises, runs that other fibers still have are stopped and waited for, and
    then the program files are closed and the guard's copy and the working
    directory are removed.

    [on_end] gets one record for each run that started
    ([Framework_process_internal.Runner.with_runner]).

    In production only a scope of [Framework_process_grant.production] admits a
    run. *)
val with_runner : ?on_end:(Framework_process_internal.Runner.run_end -> unit) -> Eio_unix.Stdenv.base ->
  Framework_process_startup.settings option ->
  Framework_process_internal.Registry.t ->
  (Framework_process_internal.Runner.t -> Framework_process_startup.program_state list -> 'a) -> 'a
