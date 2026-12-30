(* An application module of docs/test-clients.md: ordinary code that names only the facade. *)
module O = Framework_outbound

let charge client endpoint ~token ~order body =
  let request = O.Request.make ~meth:O.Endpoint.Post ~path:"charges"
      ~headers:["authorization", O.Request.Secret token] ~idempotency_key:order ~body () in
  match O.call client O.Scope.ambient endpoint request with
  | Ok { O.Response.status = 201; _ } -> `Charged
  | Ok _ -> `Declined
  | Error (O.Error.Outcome_unknown | O.Error.Timeout _) -> `Unknown
  | Error _ -> `Failed

let notify client endpoint body =
  let request = O.Request.make ~meth:O.Endpoint.Post ~path:"notices" ~body () in
  match O.call client O.Scope.ambient endpoint request with
  | Ok _ -> `Sent
  | Error O.Error.Outcome_unknown -> `Unknown
  | Error _ -> `Not_sent
