open Framework_db
module O = Framework_db_pq_operator
module R = Postgres.Read_router
module A = O.Standby_reader

type endpoint = { role : string; directory : string; generation : O.generation; floor : int64 }
type phase = Paused | Caught_up
type config = {
  helper : string;
  database : string;
  primary : endpoint;
  standby : endpoint;
  phase : phase;
  fence : int64;
}

exception Refused of string

let checked stage = function Ok value -> value | Error _ -> raise (Refused stage)
let require stage yes = if not yes then raise (Refused stage)

let lsn text =
  let word value =
    if String.length value < 1 || String.length value > 8 ||
       not (String.for_all (function '0'..'9' | 'A'..'F' -> true | _ -> false) value)
    then None else Int64.of_string_opt ("0x" ^ value) in
  match String.split_on_char '/' text with
  | [high; low] ->
      Option.bind (word high) (fun high ->
        Option.map (fun low -> Int64.logor (Int64.shift_left high 32) low) (word low))
  | _ -> None

let invalid () = raise (Refused "configuration")

let read_input env =
  let raw = Eio.Buf_read.(take_all (of_flow ~initial_size:1024 ~max_size:8193 (Eio.Stdenv.stdin env))) in
  require "configuration" (String.length raw <= 8192);
  raw

let read_fields env =
  let raw = read_input env in
  require "configuration" (String.ends_with ~suffix:"\n" raw);
  let lines = String.split_on_char '\n' raw in
  let fields = Hashtbl.create 16 in
  let rec parse = function
    | [""] -> ()
    | line :: rest -> (
        match String.index_opt line '=' with
        | Some index when index > 0 ->
            let key = String.sub line 0 index in
            let value = String.sub line (index + 1) (String.length line - index - 1) in
            if value = "" || String.length value > 1024 ||
               not (String.for_all (fun c -> c >= ' ' && c <= '~') value) || Hashtbl.mem fields key
            then invalid ();
            Hashtbl.add fields key value;
            parse rest
        | _ -> invalid ())
    | [] -> invalid () in
  parse lines;
  fields

let take_field fields key =
  match Hashtbl.find_opt fields key with
  | None -> invalid ()
  | Some value -> Hashtbl.remove fields key; value

let counter get key =
  let value = get key in
  match Int64.of_string_opt value with
  | Some parsed when parsed >= 0L && Int64.to_string parsed = value -> parsed
  | _ -> invalid ()

let read_config env =
  let fields = read_fields env in
  let get = take_field fields in
  let identifier key =
    let value = get key in
    let alpha = function 'a'..'z' -> true | _ -> false in
    if String.length value > 63 || not (alpha value.[0]) ||
       not (String.for_all (function '0'..'9' | '_' -> true | c -> alpha c) value)
    then invalid ();
    value in
  let absolute key =
    let value = get key in
    match String.split_on_char '/' value with
    | "" :: (_ :: _ as parts)
      when List.for_all (fun part -> part <> "" && part <> "." && part <> "..") parts -> value
    | _ -> invalid () in
  let endpoint prefix =
    let role = identifier (prefix ^ "_role") in
    let directory = absolute (prefix ^ "_directory") in
    let sequence = counter get (prefix ^ "_sequence") in
    let floor = counter get (prefix ^ "_floor") in
    let bundle = absolute (prefix ^ "_bundle") in
    let sha384 = get (prefix ^ "_sha384") in
    if sequence <= floor then invalid ();
    let generation = checked "configuration" (O.generation ~sequence ~bundle ~sha384) in
    { role; directory; generation; floor } in
  let helper = absolute "helper" in
  let database = identifier "database" in
  let phase = match get "phase" with
    | "paused" -> Paused | "caught_up" -> Caught_up | _ -> invalid () in
  let fence = match lsn (get "fence") with Some n when n <> 0L -> n | _ -> invalid () in
  let primary = endpoint "primary" and standby = endpoint "standby" in
  if Hashtbl.length fields <> 0 || primary.role = standby.role || primary.directory = standby.directory
  then invalid ();
  { helper; database; primary; standby; phase; fence }

let approve_private_pair fields =
  let get = take_field fields in
  let port = counter get "port" in
  if port > 65535L then invalid ();
  let input : O.Private_pair.declaration = {
    primary_host = get "primary_host"; standby_host = get "standby_host";
    primary_address = get "primary_address"; standby_address = get "standby_address";
    port = Int64.to_int port; system_identifier = get "system_identifier"; timeline = counter get "timeline";
    server_dns = get "server_dns"; physical_role = get "physical_role"; client_cn = get "client_cn";
    server_ca_spki = get "server_ca_spki"; sql_client_ca_spki = get "sql_client_ca_spki";
    wal_client_ca_spki = get "wal_client_ca_spki"; authority = get "authority";
    floor_reader = get "floor_reader"; endpoint_key = get "endpoint_key"; evidence = get "evidence";
  } in
  let expected = get "expected" in
  if Hashtbl.length fields <> 0 then invalid ();
  checked "configuration" (O.Private_pair.approve ~expected input)

let read_pair_json env =
  let module J = Framework_core.Structured_json in
  let limits = J.limits ~bytes:8192 ~depth:2 ~nodes:32 ~width:18 ~string_bytes:1024 () in
  let schema = J.dictionary ~min_items:18 ~max_items:18 (J.string ~min_bytes:1 ~max_bytes:1024 ()) in
  let entries = checked "configuration" (J.decode ~limits schema (read_input env)) in
  approve_private_pair (Hashtbl.of_seq (List.to_seq entries))

let observation_columns view =
  let open Query in
  let text max_bytes field_name = field (column view field_name (Sql_type.text ~max_bytes ())) in
  let bool field_name = field (column view field_name Sql_type.bool) in
  let identity = pair (text 63 "session_login")
      (pair (text 63 "effective_login") (text 63 "database_name")) in
  let status = pair (bool "read_only") (pair (bool "recovery") (bool "fixture_read_only")) in
  let visibility = pair (text 36 "baseline_witness") (pair (text 36 "marker_witness") (text 15 "replay_state")) in
  let positions = pair (text 17 "flushed") (pair (text 17 "received") (text 17 "replayed")) in
  pair identity (pair status (pair visibility positions))

let observation =
  let view = Query.table "fw_deploy_route_status" in
  Query.Read.find view ~params:Sql_type.unit (observation_columns view) ~where:Query.all

let private_observation =
  let open Query in
  let view = table "fw_deploy_route_status_v2" in
  let bigint name = field (column view name Sql_type.int64) in
  let insert_timeline = field (column view "insertion_timeline" (Sql_type.text ~max_bytes:8 ())) in
  let metadata = pair (bigint "system_identifier") (pair (bigint "database_oid")
      (pair insert_timeline (pair (bigint "checkpoint_timeline") (bigint "receiver_timeline")))) in
  Read.find view ~params:Sql_type.unit (pair (observation_columns view) metadata) ~where:all

let compare stage position fence = match lsn position with
  | None -> raise (Refused stage)
  | Some position -> Int64.unsigned_compare position fence

let observe_row ~stage ~database:expected_database ~role ~phase ~fence ~standby = function
  | Some ((session, (effective, database)), ((read_only, (recovery, restricted)),
           ((baseline, (marker, replay_state)), (flushed, (received, replayed))))) ->
      require stage (session = role && effective = role && database = expected_database &&
                     read_only && recovery = standby && restricted && String.length baseline = 36);
      (if not standby then
        require stage (String.length marker = 36 && replay_state = "" && compare stage flushed fence >= 0)
      else (
        require stage (compare stage received fence >= 0);
        let replay = compare stage replayed fence in
        match phase with
        | Paused -> require stage (replay_state = "paused" && replay < 0 && marker = "")
        | Caught_up -> require stage (replay_state = "not paused" && replay >= 0 && String.length marker = 36)));
      baseline, marker
  | None -> raise (Refused stage)

let observe config endpoint ~standby router =
  let stage = if standby then "standby_observation" else "primary_observation" in
  let consistency = if standby then R.May_lag else R.Fresh in
  observe_row ~stage ~database:config.database ~role:endpoint.role ~phase:config.phase
    ~fence:config.fence ~standby (checked stage (R.find_opt ~consistency router observation ()))

let qualify env config =
  let scope stage endpoint callback =
    let observe operator connector =
      try Ok (callback operator connector) with Refused reason -> Error reason in
    match checked stage (O.with_operator env ~helper:config.helper ~socket_parent:endpoint.directory
      ~role:endpoint.role ~database:config.database ~revoked_through:endpoint.floor observe) with
    | (Ok (), O.Clean) -> ()
    | (Error reason, O.Clean) -> raise (Refused reason)
    | (_, O.Failed) -> raise (Refused "cleanup") in
  scope "primary_operator" config.primary @@ fun po pc ->
  scope "standby_operator" config.standby @@ fun so sc ->
  let router = checked "router" (O.read_router ~primary:pc ~standby:sc) in
  checked "primary_activation" (O.activate po config.primary.generation);
  checked "standby_activation" (O.activate so config.standby.generation);
  let baseline, marker = observe config config.primary ~standby:false router in
  let replica_baseline, replica_marker = observe config config.standby ~standby:true router in
  require "standby_observation" (baseline = replica_baseline &&
    (config.phase = Paused || marker = replica_marker))

let observe_deployment () =
  Eio_main.run @@ fun env ->
  let config = read_config env in
  qualify env config;
  match config.phase with Paused -> "paused" | Caught_up -> "caught_up"

let refuse stage =
  Printf.eprintf {|{"ok":false,"stage":"%s"}|} stage;
  prerr_newline ();
  exit 2

let check_offline operation read =
  match Eio_main.run read with
  | _ -> print_endline (Printf.sprintf {|{"schema_version":1,"operation":"%s","valid":true}|} operation)
  | exception (Refused _ | Eio.Buf_read.Buffer_limit_exceeded) ->
      prerr_endline (Printf.sprintf {|{"schema_version":1,"operation":"%s","valid":false}|} operation);
      exit 2
  | exception (Eio.Io _ | Sys_error _) ->
      prerr_endline (Printf.sprintf {|{"schema_version":1,"operation":"%s","error":"input_unavailable"}|} operation);
      exit 1

type private_declaration = {approved : A.approval; database : string; role : string; system : int64}

let bounded_counter get key minimum maximum =
  let parsed = counter get key in
  require "configuration" (parsed >= minimum && parsed <= maximum);
  parsed

let private_declaration fields =
  let get = take_field fields in
  let port = Int64.to_int (bounded_counter get "port" 1L 65535L) in
  let input : A.declaration = {
    standby_host = get "standby_host"; app_host = get "app_host";
    standby_address = get "standby_address"; app_address = get "app_address"; port;
    system_identifier = get "system_identifier"; server_dns = get "server_dns";
    server_ca_spki = get "server_ca_spki"; reader_role = get "reader_role"; database = get "database";
    reader_cn = get "reader_cn"; reader_ca_spki = get "reader_ca_spki"; evidence = get "evidence";
  } in
  let approved = checked "configuration" (A.approve ~expected:(get "expected") input) in
  {approved; database=input.database; role=input.reader_role;
   system=Int64.of_string ("0u" ^ input.system_identifier)}

let private_fields ~json env =
  if not json then read_fields env else
    let module J = Framework_core.Structured_json in
    let limits = J.limits ~bytes:8192 ~depth:2 ~nodes:24 ~width:14 ~string_bytes:1024 () in
    let schema = J.dictionary ~min_items:14 ~max_items:14 (J.string ~min_bytes:1 ~max_bytes:1024 ()) in
    let entries = checked "configuration" (J.decode ~limits schema (read_input env)) in
    Hashtbl.of_seq (List.to_seq entries)

let private_result operation ok extra =
  Yojson.Safe.to_string (`Assoc ([
    "schema_version", `Int 1; "operation", `String operation; "ok", `Bool ok
  ] @ extra))

let private_refuse operation stage exit_code =
  prerr_endline (private_result operation false ["stage", `String stage]);
  exit exit_code

let private_offline ~json ~project =
  let operation = if project then "project-private-standby" else "check-private-standby" in
  match Eio_main.run (fun env ->
    let fields = private_fields ~json env in
    let approved = (private_declaration fields).approved in
    require "configuration" (Hashtbl.length fields = 0);
    approved) with
  | approved ->
      let extra = if not project then [] else
        let {A.snapshot; sha384; enrollment_sha384} = A.stage_server approved in
        let policy = Printf.sprintf "version=5\nstandby_reader_sha384=%s\nenrollment_sha384=%s\n"
            sha384 enrollment_sha384 in
        ["snapshot", `String snapshot; "policy", `String policy] in
      print_endline (private_result operation true extra)
  | exception (Refused _ | Eio.Buf_read.Buffer_limit_exceeded) -> private_refuse operation "configuration" 2
  | exception (Eio.Io _ | Sys_error _) -> private_refuse operation "input_unavailable" 1

type private_config = {
  profile : private_declaration;
  primary_config : Postgres.runtime Postgres.Config.t;
  primary_role : string;
  helper : string;
  directory : string;
  floor : int64;
  generation : O.generation;
  database_oid : int64;
  timeline : int64;
  phase : phase;
  fence : int64;
}

let read_private_config env =
  let fields = read_fields env in
  let profile = private_declaration fields in
  let get = take_field fields in
  let absolute key =
    let value = get key in
    match String.split_on_char '/' value with
    | "" :: (_ :: _ as parts)
      when List.for_all (fun part -> part <> "" && part <> "." && part <> "..") parts -> value
    | _ -> invalid () in
  let helper = absolute "helper" and directory = absolute "standby_directory" in
  let primary_socket = absolute "primary_socket" in
  let primary_port = Int64.to_string (bounded_counter get "primary_port" 1L 65535L) in
  let primary_role = get "primary_role" in
  let bundle = absolute "standby_bundle" in
  let sequence = counter get "standby_sequence" and floor = counter get "standby_floor" in
  require "configuration" (sequence > floor && directory <> primary_socket && primary_role <> profile.role);
  let sha384 = get "standby_sha384" in
  let generation = checked "configuration" (O.generation ~sequence ~bundle ~sha384) in
  let database_oid = bounded_counter get "database_oid" 1L 0xffff_ffffL in
  let timeline = bounded_counter get "timeline" 1L 0xffff_ffffL in
  let phase = match get "phase" with "paused" -> Paused | "caught_up" -> Caught_up | _ -> invalid () in
  let fence = match lsn (get "fence") with Some n when n <> 0L -> n | _ -> invalid () in
  require "configuration" (Hashtbl.length fields = 0);
  let primary_uri = Uri.(make ~scheme:"postgresql" ~path:"/" ~query:[
      "host",[primary_socket]; "port",[primary_port]; "user",[primary_role]; "dbname",[profile.database]
    ] () |> to_string) in
  let primary_config = checked "configuration"
      (Postgres.Config.local_runtime ~user:primary_role ~uri:primary_uri ()) in
  {profile; primary_config; primary_role; helper; directory; floor; generation; database_oid; timeline; phase; fence}

let private_row config ~standby stage = function
  | None -> raise (Refused stage)
  | Some (row, (system, (database_oid, (insert_timeline, (checkpoint, receiver))))) ->
      let aligned_timeline =
        if standby then checkpoint = config.timeline && receiver = config.timeline
        else lsn ("0/" ^ insert_timeline) = Some config.timeline in
      require stage (system = config.profile.system && database_oid = config.database_oid && aligned_timeline);
      let role = if standby then config.profile.role else config.primary_role in
      observe_row ~stage ~database:config.profile.database ~role ~phase:config.phase
        ~fence:config.fence ~standby (Some row)

let qualify_private env config =
  let stdenv = (env :> Caqti_eio.stdenv) in
  checked "primary_observation" (Postgres.with_pool ~stdenv config.primary_config (fun primary ->
    let source : R.source = {use = (fun f -> Postgres.use primary f)} in
    let stage = "primary_observation" in
    let baseline, marker = private_row config ~standby:false stage
        (checked stage (R.find_primary_opt source private_observation ())) in
    let observed standby =
      try
        checked "standby_activation" (A.activate standby config.generation);
        let router = checked "router" (A.read_router ~primary ~standby) in
        let stage = "standby_observation" in
        let seen_baseline, seen_marker = private_row config ~standby:true stage
            (checked stage (R.find_opt ~consistency:R.May_lag router private_observation ())) in
        require stage (baseline = seen_baseline && (config.phase = Paused || marker = seen_marker));
        Ok ()
      with Refused stage -> Error stage in
    match checked "standby_operator" (A.with_reader env ~helper:config.helper ~socket_parent:config.directory
      ~profile:config.profile.approved ~revoked_through:config.floor observed) with
    | Ok (), O.Clean -> Ok config.phase
    | Error stage, O.Clean -> raise (Refused stage)
    | _, O.Failed -> raise (Refused "cleanup")))

let run_private_live () =
  let operation = "qualify-private-standby" in
  match Eio_main.run (fun env ->
    let clock = Eio.Stdenv.mono_clock env in
    let started = Eio.Time.Mono.now clock in
    let deadline = match Mtime.add_span started (Mtime.Span.of_uint64_ns 20_000_000_000L) with
      | Some deadline -> deadline
      | None -> raise (Refused "deadline") in
    (* Reserve a bounded tail of the same deadline for cancellation and the
       operator helper's existing graceful-stop/SIGKILL cleanup. *)
    let budget = Eio.Time.Timeout.seconds clock 15. in
    let check_deadline () = require "deadline" (Mtime.compare (Eio.Time.Mono.now clock) deadline < 0) in
    match Eio.Time.Timeout.run_exn budget (fun () -> qualify_private env (read_private_config env)) with
    | phase -> check_deadline (); phase
    | exception exn ->
        let backtrace = Printexc.get_raw_backtrace () in
        check_deadline ();
        Printexc.raise_with_backtrace exn backtrace) with
  | phase ->
      let phase_name = match phase with Paused -> "paused" | Caught_up -> "caught_up" in
      print_endline (private_result operation true ["phase", `String phase_name])
  | exception Eio.Time.Timeout -> private_refuse operation "deadline" 2
  | exception Eio.Buf_read.Buffer_limit_exceeded -> private_refuse operation "configuration" 2
  | exception Refused stage -> private_refuse operation stage 2
  | exception _ -> private_refuse operation "unavailable" 2

let () =
  match Sys.argv with
  | [|_; ("--help" | "--help=plain")|] ->
      print_endline "framework-pq-deployment-probe --check-config < approved.conf";
      print_endline "  Check the configuration on stdin offline.";
      print_endline "framework-pq-deployment-probe --check-private-pair < pair.conf";
      print_endline "  Compare the private-pair declaration with its expected approval pin offline.";
      print_endline "framework-pq-deployment-probe --check-private-pair --json-input < pair.json";
      print_endline "  Check a JSON object offline. Input schema: pq-postgres-private-pair-input-v1.";
      print_endline "framework-pq-deployment-probe --authorized-read-only < approved.conf";
      print_endline "  Observe the approved PostgreSQL primary and standby.";
      print_endline "framework-pq-deployment-probe --check-private-standby [--json-input] < standby.conf";
      print_endline "  Validate the independently approved v5 standby declaration offline.";
      print_endline "framework-pq-deployment-probe --project-private-standby [--json-input] < standby.conf";
      print_endline "  Export the approved v5 snapshot and policy bytes offline.";
      print_endline "framework-pq-deployment-probe --authorized-private-standby-read-only < approved.conf";
      print_endline "  Qualify a local read-only primary and the approved v5 standby."
  | [|_; "--check-config"|] -> check_offline "check-config" read_config
  | [|_; "--check-private-pair"|] ->
      check_offline "check-private-pair" (fun env -> approve_private_pair (read_fields env))
  | [|_; "--check-private-pair"; "--json-input"|] -> check_offline "check-private-pair" read_pair_json
  | [|_; "--check-private-standby"|] -> private_offline ~json:false ~project:false
  | [|_; "--check-private-standby"; "--json-input"|] -> private_offline ~json:true ~project:false
  | [|_; "--project-private-standby"|] -> private_offline ~json:false ~project:true
  | [|_; "--project-private-standby"; "--json-input"|] -> private_offline ~json:true ~project:true
  | [|_; "--authorized-private-standby-read-only"|] -> run_private_live ()
  | [|_; "--authorized-read-only"|] ->
      (match observe_deployment () with
       | phase -> Printf.printf "{\"ok\":true,\"phase\":\"%s\"}\n" phase
       | exception Refused stage -> refuse stage
       | exception Eio.Buf_read.Buffer_limit_exceeded -> refuse "configuration"
       | exception _ -> refuse "unavailable")
  | _ -> refuse "authorization"
