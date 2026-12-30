type t = Framework_compute_internal.t
type ('input, 'output) job = ('input, 'output) Framework_compute_internal.job
type error = Framework_compute_internal.error =
  | Closed | Busy | Not_registered | Invalid_input | Invalid_output | Worker_failed
let run = Framework_compute_internal.run
