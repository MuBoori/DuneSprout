(** Restricted test seam for outbound-02. Ordinary code cannot name it (policy
    root [Framework_process_testing]); it exists so that tests can start a guard
    that is not the pinned build, in a chosen environment. *)

(** [Framework_process_startup.with_started] with an explicit guard digest. *)
val with_started : Eio_unix.Stdenv.base -> environment:Framework_core.Configuration.environment ->
  guard_sha256:string -> Framework_process_startup.settings option -> Framework_process_internal.Registry.t ->
  (Framework_process_startup.started -> 'a) -> 'a

(** [Framework_process_bootstrap.with_runner] with an explicit guard digest and
    environment. [runs_as] is the environment that admits the runs, when it is
    not the one of the startup: a production startup enables no program on
    macOS, so a test of the production scope starts as development there. *)
val with_runner : Eio_unix.Stdenv.base -> environment:Framework_core.Configuration.environment ->
  ?runs_as:Framework_core.Configuration.environment -> guard_sha256:string ->
  ?on_end:(Framework_process_internal.Runner.run_end -> unit) -> Framework_process_startup.settings option -> Framework_process_internal.Registry.t ->
  (Framework_process_internal.Runner.t -> Framework_process_startup.program_state list -> 'a) -> 'a
