(** Optional in-process CPU work over previously registered, bounded values. *)
type t = Framework_compute_internal.t
type ('input, 'output) job = ('input, 'output) Framework_compute_internal.job
type error = Framework_compute_internal.error =
  | Closed | Busy | Not_registered | Invalid_input | Invalid_output | Worker_failed

(** Submit a value to the exact registered job on the owning Eio domain.
    [Busy] means admission was refused without running the kernel. A caller's
    cancellation abandons the result and propagates normally. The reservation
    stays with the service until it skips the queued request or the running
    kernel returns. This operation does not interrupt a running kernel. *)
val run : t -> ('input, 'output) job -> 'input -> ('output, error) result
