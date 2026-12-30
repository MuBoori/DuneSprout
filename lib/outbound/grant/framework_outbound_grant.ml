module E = Framework_outbound.Endpoint
module Privileged = Framework_outbound_internal.Scope.Privileged

type selection = { external_endpoints : string list; internal_endpoints : string list }
type refusal = Endpoint_not_declared | Endpoint_class_mismatch

let select ~declared { external_endpoints; internal_endpoints } =
  let check ~internal name =
    match List.find_opt (fun e -> E.name e = name) declared with
    | None -> Error Endpoint_not_declared
    | Some e ->
        match E.endpoint_class e, internal with
        | E.External, false | E.Internal _, true -> Ok name
        | E.External, true | E.Internal _, false -> Error Endpoint_class_mismatch in
  let rec all = function
    | [] -> Ok []
    | Error refusal :: _ -> Error refusal
    | Ok name :: rest -> Result.map (List.cons name) (all rest) in
  all (List.map (check ~internal:false) external_endpoints @ List.map (check ~internal:true) internal_endpoints)
  |> Result.map (List.sort_uniq String.compare)

let development ~endpoints = Privileged.declared endpoints

let production (unsigned : Framework_grant.unsigned) ~endpoints =
  let endpoints = match unsigned.grant_class with
    | Framework_grant.External -> endpoints
    | Framework_grant.Read | Framework_grant.Write | Framework_grant.Migration -> [] in
  Privileged.granted ~endpoints ~expires_ms:unsigned.expires_ms
