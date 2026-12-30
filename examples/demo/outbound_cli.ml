open Cmdliner
module O = Framework_outbound
module Startup = Framework_outbound_startup
module Bootstrap = Framework_outbound_bootstrap
module Grant = Framework_outbound_grant

let endpoint name port =
  match O.Endpoint.declare ~name ~endpoint_class:O.Endpoint.External ~host:"localhost" ~port
          ~methods:[O.Endpoint.Get] ~path_prefix:"/"
          ~limits:{ max_request_body = 0; max_response_head = 4096; max_response_headers = 32; max_response_body = 4096 }
          ~timeouts:{ resolve_ms = 500; connect_ms = 1000; handshake_ms = 2000; idle_ms = 1000; total_ms = 4000 }
          ~max_concurrent:2 () with
  | Ok endpoint -> endpoint
  | Error _ -> invalid_arg "outbound endpoint"

let endpoints = [endpoint "status-local" 443; endpoint "status-other" 8443]
let registry = match O.Registry.make endpoints with
  | Ok registry -> registry
  | Error _ -> invalid_arg "outbound registry"

let rec open_outcome = function
  | O.Error.Outcome_unknown -> true
  | O.Error.Retry_exhausted last -> open_outcome last
  | _ -> false

let row_result = function
  | Ok (response : O.Response.t) when response.status >= 200 && response.status <= 299 -> "ok"
  | Ok response -> "http_status:" ^ string_of_int response.status
  | Error error -> O.Error.code error

let report ~selected results =
  if List.exists (function _, Error error -> open_outcome error | _, Ok _ -> false) results then
    Cli_output.fail 5 "outcome_unknown"
      "A request may have been delivered, but its outcome is unknown. Check the endpoint before another run."
  else
    let rows = List.map (fun (name, result) -> name, row_result result) results in
    Ok (`Assoc ["calls", `List (List.map (fun (name, result) ->
          `Assoc ["endpoint", `String name; "result", `String result]) rows)],
        List.for_all (fun (name, result) -> result = "ok" || not (List.mem name selected)) rows)

let finish ~json report = Cli_output.emit_report ~json "outbound:check" ~failure:"calls_failed" report

let settle start run =
  Cli_output.settle ~expected:(function Startup.Cleanup_failed | Eio.Io _ | Unix.Unix_error _ -> true | _ -> false) start run

(* Reads the operator settings and runs [start] on a fresh Eio loop. *)
let with_settings start run =
  match Startup.settings_of_environment ~read:Sys.getenv_opt with
  | Error Startup.Invalid_settings ->
      Cli_output.fail 2 "invalid_configuration" "Invalid outbound client configuration"
  | Ok settings -> settle (fun run -> Eio_main.run (fun env -> start env settings run)) run

let request = O.Request.make ~meth:O.Endpoint.Get ~path:"health" ()

(* [probe] also calls every declared endpoint that was not selected, under the
   run's own scope: it demonstrates the refusal and cannot widen anything. *)
let call_endpoints ~probe ~selected call =
  let called = List.filter (fun e -> probe || List.mem (O.Endpoint.name e) selected) endpoints in
  report ~selected (List.map (fun e -> O.Endpoint.name e, call e) called)

let check json probe (selected, scope) =
  finish ~json (with_settings
    (fun env settings run -> Bootstrap.with_client env settings registry (fun client _states -> run client))
    (fun client -> call_endpoints ~probe ~selected (fun e -> O.call client scope e request)))

let status json =
  Cli_output.emit ~json "outbound:status" (with_settings
    (fun env settings run -> Bootstrap.with_started env settings registry run)
    (fun started -> Ok (Startup.state_json started.states)))

(* The selection comes from the registry's own options, and in production the
   scope from the grant whose bound argv names it. *)
let select ~external_ ~internal =
  match Grant.select ~declared:endpoints { external_endpoints = external_; internal_endpoints = internal } with
  | Error (Grant.Endpoint_not_declared | Grant.Endpoint_class_mismatch) -> None
  | Ok selected ->
      Some (function
        | None -> selected, Grant.development ~endpoints:selected
        | Some unsigned -> selected, Grant.production unsigned ~endpoints:selected)

let class_label endpoint = match O.Endpoint.endpoint_class endpoint with
  | O.Endpoint.External -> "external"
  | O.Endpoint.Internal _ -> "internal"

let check_exits = Cli_command.exits [
  0, "when every selected endpoint's result is ok.";
  1, "when at least one selected endpoint's result is not ok (audit outcome calls_failed). With $(b,--json) the \
      envelope still holds every row.";
  2, "on invalid_outbound_selection, invalid_environment or invalid_configuration.";
  3, "on production_guard or an operator grant refusal.";
  4, "when the audit or grant store refuses, before any call.";
  5, "on outcome_unknown: a request may have been delivered. Also on operation_failed, for example when the private \
      helper snapshot cannot be removed: the rows are then lost and requests may have been sent." ]

let status_exits = Cli_command.exits [
  0, "when the state was reported, also when endpoints are disabled.";
  2, "on invalid_configuration.";
  5, "on operation_failed, for example when the private helper snapshot cannot be removed." ]

let commands =
  let json = Arg.(value & flag & info ["json"] ~doc:"Emit one versioned JSON envelope.") in
  let probe = Arg.(value & flag & info ["probe-unlisted"]
    ~doc:"Also call every declared endpoint that was not selected, to show that each such call is refused.") in
  [
    Cli_command.make_external ~exits:check_exits ~name:"outbound:check"
      ~doc:"Send one GET to each selected endpoint and report each result. In production it needs --force and a single-use external grant for this exact invocation."
      ~json
      ~endpoints:{ endpoints = List.map (fun e -> O.Endpoint.name e, class_label e) endpoints; select }
      Term.(const check $ json $ probe);
    Cli_command.make ~exits:status_exits ~name:"outbound:status"
      ~doc:"Report each compiled endpoint's trust state from the operator settings. It runs the helper's startup checks and makes no network call."
      ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      Term.(const (fun json _context -> status json) $ json);
  ]
