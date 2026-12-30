(* Positive control: ordinary code may name the reusable public signed-link facade,
   including its error constructor in a pattern and its types in annotations. *)
let issue = Framework_signed_url.issue_once
let reusable = Framework_signed_url.route
let refused : Framework_signed_url.error -> string = function Framework_signed_url.Refused -> "refused"
let issuer_id (issuer : unit Framework_signed_url.issuer) = issuer
let verifier_id (verifier : unit Framework_signed_url.verifier) = verifier
let endpoint_id (endpoint : (unit,unit) Framework_signed_url.endpoint) = endpoint
let once_endpoint_id (endpoint : (unit,unit) Framework_signed_url.once_endpoint) = endpoint
