type t = Endpoint.t list
type error = Empty | Too_many | Duplicate_name

let make endpoints =
  let sorted = List.sort (fun a b -> String.compare (Endpoint.name a) (Endpoint.name b)) endpoints in
  let rec distinct = function
    | a :: (b :: _ as rest) -> Endpoint.name a <> Endpoint.name b && distinct rest
    | [] | [_] -> true in
  match sorted with
  | [] -> Error Empty
  | _ when List.length sorted > 64 -> Error Too_many
  | _ when not (distinct sorted) -> Error Duplicate_name
  | _ -> Ok sorted

let endpoints t = t
let find t name = List.find_opt (fun e -> Endpoint.name e = name) t
let registered t endpoint = List.exists (fun e -> e == endpoint) t

(* [t] is in name order and the fold replaces only by a longer prefix or by
   [from], so of equal prefixes [from] wins, then the first name. *)
let match_target t ~from ~host ~port ~path =
  let length e = String.length (Endpoint.path_prefix e) in
  List.fold_left (fun best e ->
    if Endpoint.host e = host && Endpoint.port e = port && String.starts_with ~prefix:(Endpoint.path_prefix e) path
       && Option.fold ~none:true ~some:(fun b -> length e > length b || (e == from && length e = length b)) best
    then Some e else best) None t

let entry e : Yojson.Basic.t =
  let module E = Endpoint in
  let l = E.limits e and tm = E.timeouts e in
  `Assoc [
    "name", `String (E.name e);
    "class", `String (match E.endpoint_class e with E.External -> "external" | E.Internal _ -> "internal");
    "ranges", `List (match E.endpoint_class e with
                     | E.External -> [] | E.Internal ranges -> List.map (fun r -> `String (E.range_label r)) ranges);
    "scheme", `String "https"; "host", `String (E.host e); "port", `Int (E.port e);
    "methods", `List (List.map (fun m -> `String (E.method_label m)) (E.methods e));
    "path_prefix", `String (E.path_prefix e);
    "credential_headers", `List (List.map (fun n -> `String n) (E.credential_headers e));
    "limits", `Assoc ["max_request_body", `Int l.max_request_body; "max_response_head", `Int l.max_response_head;
                      "max_response_headers", `Int l.max_response_headers; "max_response_body", `Int l.max_response_body];
    "timeouts_ms", `Assoc ["resolve", `Int tm.resolve_ms; "connect", `Int tm.connect_ms;
                           "handshake", `Int tm.handshake_ms; "idle", `Int tm.idle_ms; "total", `Int tm.total_ms];
    "redirects", (match E.redirects e with
                  | E.Refuse_redirects -> `Assoc ["policy", `String "refuse"]
                  | E.Follow_declared { max_hops } -> `Assoc ["policy", `String "declared"; "max_hops", `Int max_hops]);
    "retries", (match E.retries e with
                | E.No_retries -> `Assoc ["policy", `String "none"]
                | E.Retry { attempts; base_backoff_ms; max_backoff_ms; retry_statuses } ->
                    `Assoc ["policy", `String "idempotent"; "attempts", `Int attempts;
                            "base_backoff_ms", `Int base_backoff_ms; "max_backoff_ms", `Int max_backoff_ms;
                            "statuses", `List (List.map (fun s -> `Int s) retry_statuses)]);
    "max_concurrent", `Int (E.max_concurrent e) ]

let manifest t = `List (List.map entry t)
