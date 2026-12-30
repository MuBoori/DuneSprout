(** Optional structured lifecycle for a selected command in reviewed Eio
    composition. This module owns only a switch and process signal handlers. *)

type signal = Interrupt | Terminate
type error = Busy | Interrupted of signal | Failed

type grace
val grace : seconds:float -> (grace, [ `Invalid_grace ]) result
(** Time before cooperative cancellation, between zero and five seconds. *)

val is_shutdown : exn -> bool
(** Recognize portable shutdown exceptions and Eio cancellation, including
    aggregate and finalizer wrappers. Compatible with the console exception
    classifier. *)

val run : clock:_ Eio.Time.Mono.t -> grace:grace ->
  (sw:Eio.Switch.t -> stop:signal Eio.Promise.t -> 'a) -> ('a, error) result
(** Run in the calling Eio scheduler. The first SIGINT or SIGTERM resolves
    the read-only [stop] promise. A timer then cancels unfinished work.
    All switch-owned resources drain before return and the previous process
    signal handlers are restored. A concurrent caller receives [Busy] without
    running its callback or replacing the current signal handlers.
    Ordinary callback and cleanup exceptions return [Failed], also after a
    stop signal: a drain that failed is never reported as [Interrupted]. Fatal
    errors and cancellation from the surrounding Eio context propagate.
    Cancellation and cleanup are cooperative. *)
