(* Uninstalled wrapper. Every probe delegates once to the real worker. The
   optional barrier parks only after the real transaction returned. *)
let probes = ref []
let confirmed_renewals = ref 0
let after_renew = ref (fun () -> ())
let after_claim = ref (fun () -> ())
module Queue_worker = struct
  include Queue_worker
  let renew lease =
    let result = renew lease in
    if result = Ok Current then (incr confirmed_renewals; !after_renew ());
    result
  let claim_one worker ~name ~version =
    probes := version :: !probes;
    let result = claim_one worker ~name ~version in
    (match result with Ok (Acquired _) -> !after_claim () | _ -> ());
    result
end
