(* Independently built qualification consumer. Its stdin is the fixture
   supervisor's private command pipe, never the PostgreSQL protocol socket. *)
module O = Framework_db_pq_operator
module W = O.Wal_receiver
module F = W.Floor_store

let ok = Result.get_ok
let physical_role = "fw_wal_receiver"
let endpoint_key = "tested_primary"

let line () =
  let out = Buffer.create 64 in
  let rec read () =
    match input_char stdin with
    | '\n' -> Some (Buffer.contents out)
    | c when Buffer.length out < 96 -> Buffer.add_char out c; read ()
    | _ -> exit 2
    | exception End_of_file -> None in
  read ()

let identity system timeline =
  Option.bind (Int64.of_string_opt timeline) (fun number ->
    if timeline <> Int64.to_string number then None else
    match W.cluster_id system, W.timeline number with
    | Ok cluster, Ok timeline -> Some (W.identity ~cluster ~timeline)
    | _ -> None)

let reply text = print_endline text; flush stdout

let key system timeline =
  let pin = Option.get (identity system timeline) in
  ok (F.key ~pin ~physical_role ~endpoint_key)

let refusal = function
  | F.Unavailable -> "store_unavailable"
  | F.Missing -> "binding_missing"
  | F.Policy_refused W.Revoked_generation -> "generation_revoked"
  | _ -> "primary_or_receiver_refused"

let receive ~stdenv uri directory bundle digest sql_bundle sql_digest system timeline =
  let generation = ok (O.generation ~sequence:7L ~bundle ~sha384:digest) in
  let sql_generation = ok (O.generation ~sequence:6L ~bundle:sql_bundle ~sha384:sql_digest) in
  let key = key system timeline in
  let reader = ok (F.reader ~login:"fw_floor_reader" ~uri) in
  let receiver = ok (W.private_receiver ~directory) in
  let reconnect = ok (W.reconnect ~retries:2 ~initial_ms:200 ~maximum_ms:400) in
  let approve () =
    F.approve ~stdenv reader key ~sql_role:"fw_sql" ~sql_generation ~generation ~receiver ~reconnect in
  let rec supervise state =
    match line (), state with
    | Some "admit", None ->
        (match approve () with
         | Ok approval ->
             let policy = F.policy approval in
             if W.check_receiver policy ~directory = Ok () then (
               reply "admitted"; supervise (Some (approval, W.start policy)))
             else reply "primary_or_receiver_refused"
         | Error err -> reply (refusal err))
    | Some command, Some (approval, attempt) ->
        let policy = F.policy approval in
        (match String.split_on_char ' ' command with
         | ["admit"] ->
             (match F.check_current ~stdenv approval with
              | Ok () when W.check_receiver policy ~directory = Ok () ->
                  reply "admitted"; supervise state
              | Ok () -> reply "primary_or_receiver_refused"
              | Error err -> reply (refusal err))
         | ["identity"; system; timeline] ->
             (match identity system timeline with
              | Some observed when W.check_identity policy observed = Ok () ->
                  (match F.check_current ~stdenv approval with
                   | Ok () -> reply "verified"; supervise state
                   | Error err -> reply (refusal err))
              | _ -> reply "identity_refused")
         | ["connect_refused"] ->
             (match W.after_failure attempt W.Transport_lost with
              | W.Retry {delay_ms;attempt} ->
                  reply ("retry " ^ string_of_int delay_ms); supervise (Some (approval, attempt))
              | W.Stop _ -> reply "exhausted")
         | ["unknown"] ->
             (match W.after_failure attempt W.Unknown with
              | W.Stop W.Inspect_current_state -> reply "inspect"
              | _ -> exit 2)
         | _ -> exit 2)
    | Some _, None -> exit 2
    | None, _ -> () in
  supervise None

let () =
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let uri = Sys.getenv "FW_WAL_FLOOR_URI" in
  let raise_floor system timeline requested =
    let writer = ok (F.writer ~login:"fw_floor_writer" ~uri) in
    match F.raise_to ~stdenv writer (key system timeline) ~requested with
    | Ok actual when actual = requested -> reply "raised"
    | _ -> exit 2 in
  match Array.to_list Sys.argv with
  | [_; "raise"; system; timeline] -> raise_floor system timeline 7L
  | [_; "raise-to"; system; timeline; amount] ->
      (match Int64.of_string_opt amount with
       | Some requested when Int64.to_string requested = amount -> raise_floor system timeline requested
       | _ -> exit 2)
  | [_; directory; bundle; digest; sql_bundle; sql_digest; system; timeline] ->
      receive ~stdenv uri directory bundle digest sql_bundle sql_digest system timeline
  | _ -> exit 2
