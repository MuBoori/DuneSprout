open Cmdliner
module Online = Framework_migrate.Migrator.Online

(* A write body takes the registry's parsed [force] and [pretend]: the
   registry owns those flags, decides from them whether the invocation is
   audited and passes the same values to the body, so the body's guard and
   the audit scope read one value. A [Write] has no [--pretend] (its body
   receives [pretend = false]); a [Write_with_preview] mutates only without
   it. No term evaluates anything until its thunk is called. *)
type kind =
  | Offline of (unit -> int) Term.t
  | Read of (unit -> int) Term.t
  | Write of (force:bool -> pretend:bool -> int) Term.t
  | Write_with_preview of (force:bool -> pretend:bool -> int) Term.t
type command = { name : string; doc : string; kind : kind }

module type Host = sig
  type failure
  val plans : Online.plan list
  val error : int -> string -> string -> failure
  val connection : force:bool -> mutation:bool ->
    (Framework_db.Postgres.migration Framework_db.Postgres.Config.t, failure) result
  val emit : json:bool -> string -> (Yojson.Basic.t, failure) result -> int
end

module Make (Host : Host) = struct
  let ( let* ) = Result.bind
  let fail status code message = Error (Host.error status code message)
  let emit = Host.emit
  let run ~json operation f =
    let result = try Eio_main.run (fun env -> f (env :> Caqti_eio.stdenv)) with
      | Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ ->
          fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted" in
    emit ~json operation result
  let json_string value = `String value

  let registry =
    if List.compare_length_with Host.plans 1024 > 0 then None
    else
      let names = List.map Online.name Host.plans in
      if List.length names = List.length (List.sort_uniq String.compare names) then Some Host.plans else None

  let online_plans () = match registry with
    | Some plans -> Ok plans
    | None -> fail 2 "invalid_index_registry" "The online index registry is invalid"

  let online_plan name =
    let* plans = online_plans () in
    match List.find_opt (fun plan -> Online.name plan = name) plans with
    | Some plan -> Ok plan
    | None -> fail 2 "unknown_index_plan" "The online index plan is not registered"

  let online_report plan (report : Online.report) = `Assoc [
    "name", `String (Online.name plan);
    "checksum", `String (Online.checksum plan);
    "sql", `String (Online.sql plan);
    "state", `String (Online.state_name report.state);
    "oid", Option.fold ~none:`Null ~some:(fun id -> `String (Int64.to_string id)) report.oid;
    "attempt", Option.fold ~none:`Null ~some:json_string report.attempt;
  ]

  let index_plans json () =
    let describe plan = `Assoc [
      "name", `String (Online.name plan);
      "checksum", `String (Online.checksum plan);
      "sql", `String (Online.sql plan)] in
    emit ~json "migrate:index-plans" (Result.map (fun plans -> `List (List.map describe plans)) (online_plans ()))

  let online_error status error = Host.error status (Online.error_code error) (Online.error_message error)
  let check_index_pin plan expected =
    if expected = Online.checksum plan then Ok ()
    else fail 2 "index_checksum_mismatch" "The reviewed index plan checksum is required and must match"

  let index_status name json () = run ~json "migrate:index-status" (fun env ->
    let* plan = online_plan name in
    let* config = Host.connection ~force:false ~mutation:false in
    Online.status ~stdenv:env config plan
    |> Result.map (online_report plan) |> Result.map_error (online_error 4))

  let index_apply name checksum json ~force ~pretend = run ~json "migrate:index" (fun env ->
    let* plan = online_plan name in
    let* () = match checksum with None when pretend -> Ok () | Some pin -> check_index_pin plan pin
      | None -> fail 2 "index_checksum_required" "Preview and supply the exact index plan checksum" in
    let* config = Host.connection ~force ~mutation:(not pretend) in
    let run = if pretend then Online.status else Online.apply in
    run ~stdenv:env config plan
    |> Result.map (online_report plan) |> Result.map_error (online_error 4))

  let index_recover name checksum attempt confirmed_oid confirmed_absent json ~force ~pretend:_ =
    run ~json "migrate:index-recover" (fun env ->
      let* plan = online_plan name in
      let* () = check_index_pin plan checksum in
      let input_error = online_error 2 in
      let* id = Result.map_error input_error (Online.attempt attempt) in
      let* decision = match confirmed_oid,confirmed_absent with
        | Some oid,false -> Result.map_error input_error (Online.confirm_oid id oid)
        | None,true -> Ok (Online.confirm_absence id)
        | _ -> fail 2 "invalid_index_recovery" "Confirm exactly one inspected OID or absence" in
      let* config = Host.connection ~force ~mutation:true in
      Online.recover ~stdenv:env config plan decision
      |> Result.map (online_report plan) |> Result.map_error (online_error 4))

  let index_name = Arg.(required & pos 0 (some string) None & info [] ~docv:"INDEX")
  let index_pin = Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256")
  let commands ~json =
    let command ~name ~doc kind = {name; doc; kind} in
    [
    command ~name:"migrate:index" ~doc:"Build a pinned, registered B-tree concurrently outside a migration transaction."
      (Write_with_preview Term.(const index_apply $ index_name $ index_pin $ json));
    command ~name:"migrate:index-plans" ~doc:"List registered concurrent index plans and checksums offline."
      (Offline Term.(const index_plans $ json));
    command ~name:"migrate:index-status" ~doc:"Inspect a registered concurrent index and its durable intent."
      (Read Term.(const index_status $ index_name $ json));
    command ~name:"migrate:index-recover" ~doc:"Reconcile a pinned concurrent index intent with separately reviewed catalog evidence."
      (Write Term.(const index_recover $ index_name
        $ Arg.(required & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256")
        $ Arg.(required & opt (some string) None & info ["expect-attempt"] ~docv:"UUID")
        $ Arg.(value & opt (some int64) None & info ["confirm-oid"] ~docv:"OID")
        $ Arg.(value & flag & info ["confirm-absent"]) $ json));
  ]
end
