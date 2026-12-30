module I = Framework_signed_url_internal
module P = Framework_signed_url_once_internal
module Contract = Framework_http_internal.Contract

type store = P.store
type error = Unregistered_purpose

let store = P.store

module Migration = struct
  let seed_slot = P.seed_slot
end

let route_once verifier t endpoint handler =
  match P.slot_of t ~purpose:(I.verifier_purpose_name verifier) with
  | None -> Error Unregistered_purpose
  | Some id ->
      (* [claim_digest] runs crypto before [consume] checks out a connection. *)
      let consume claim =
        match I.claim_digest claim with
        | Error I.Refused -> Error Contract.Forbidden
        | Ok (value, exp_s) ->
            match P.consume t ~slot:id ~digest:value ~expires:exp_s with
            | Ok P.Admitted -> Ok ()
            | Ok (P.Replayed | P.Expired) -> Error Contract.Forbidden
            | Ok P.Full | Error _ -> Error Contract.Unavailable in
      Ok (I.route_once_with verifier endpoint ~consume handler)
