type 'a bound = 'a Framework_compute_internal.bound
type registration = Framework_compute_internal.registration =
  | Job : ('input, 'output) Framework_compute.job -> registration
type declaration_error = Framework_compute_internal.declaration_error = Invalid_name
type startup_error = Framework_compute_internal.startup_error = Invalid_config | Invalid_registry

let integer = Framework_compute_internal.integer
let bytes = Framework_compute_internal.bytes
let job = Framework_compute_internal.job
let with_pool = Framework_compute_internal.with_pool
