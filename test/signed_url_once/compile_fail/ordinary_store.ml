(* Ordinary application code that tries to construct the durable store, register
   a single-use route itself or reach the raw consumption transaction. *)
let store = Framework_signed_url_once.store
module O = Framework_signed_url_once
let route = O.route_once
let consume = Framework_signed_url_once_internal.consume
