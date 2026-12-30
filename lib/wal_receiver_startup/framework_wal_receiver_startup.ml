module O = Framework_db_pq_operator
module W = O.Wal_receiver
module F = W.Floor_store
module A = O.Private_pair.Receiver_admission
module B = O.Private_pair.Binding_store

type error = Configuration | Private_input | Receiver_directory | Floor_unavailable
  | Floor_binding_missing | Generation_refused

type relay = {
  bundle : string;
  sha384 : string;
  sequence : int64;
  system : string;
  timeline : int64;
  physical_role : string;
}

type observer_config = {directory : string; database : string; login : string}

type t = {
  relay : relay;
  observer : observer_config option;
  sql_role : string;
  sql_generation : O.generation;
  generation : O.generation;
  key : F.key;
  endpoint_key : string;
  receiver_directory : string;
  authority_directory : string;
  authority_login : string;
  authority_database : string;
  reconnect : W.reconnect;
}

type approval = {
  floor : F.approval;
  receiver : W.receiver;
  authority : W.receiver;
}

let error_code = function
  | Configuration -> "configuration"
  | Private_input -> "private_input"
  | Receiver_directory -> "receiver_directory"
  | Floor_unavailable -> "floor_unavailable"
  | Floor_binding_missing -> "floor_binding_missing"
  | Generation_refused -> "generation_refused"

let ( let* ) = Result.bind

let alpha = function 'a'..'z' -> true | _ -> false
let identifier text =
  String.length text > 0 && String.length text <= 63 && alpha text.[0]
  && String.for_all (function '0'..'9' | '_' -> true | c -> alpha c) text

let absolute_path text =
  match String.split_on_char '/' text with
  | "" :: (_ :: _ as parts) ->
      List.for_all (fun part -> part <> "" && part <> "." && part <> "..") parts
  | _ -> false

exception Invalid_config
let config_require condition = if not condition then raise Invalid_config
let config_value = function Ok x -> x | Error _ -> raise Invalid_config

let parse raw =
  let fields = Hashtbl.create 24 in
  let add line =
    match String.index_opt line '=' with
    | Some split when split > 0 ->
        let key = String.sub line 0 split in
        let value = String.sub line (split + 1) (String.length line - split - 1) in
        config_require (value <> "" && String.length value <= 4095
                        && String.for_all (fun c -> c >= ' ' && c <= '~') value
                        && not (Hashtbl.mem fields key));
        Hashtbl.add fields key value
    | _ -> raise Invalid_config in
  let get name =
    match Hashtbl.find_opt fields name with
    | Some value -> Hashtbl.remove fields name; value
    | None -> raise Invalid_config in
  let validated name predicate =
    let value = get name in
    config_require (predicate value);
    value in
  let number name =
    let value = get name in
    match Int64.of_string_opt value with
    | Some n when n >= 0L && Int64.to_string n = value -> n
    | _ -> raise Invalid_config in
  let int name maximum =
    let n = number name in
    config_require (n <= Int64.of_int maximum);
    Int64.to_int n in
  let generation prefix =
    let sequence = number (prefix ^ "_sequence") in
    let bundle = validated (prefix ^ "_bundle") absolute_path in
    let sha384 = get (prefix ^ "_sha384") in
    config_value (O.generation ~sequence ~bundle ~sha384), bundle, sha384, sequence in
  try
    let lines = String.split_on_char '\n' raw in
    (match List.rev lines with "" :: (_ :: _ as reversed) -> List.iter add (List.rev reversed)
     | _ -> raise Invalid_config);
    let observer = match get "version" with
      | "1" -> None
      | "2" ->
          let directory = validated "observer_directory" absolute_path in
          let database = validated "observer_database" identifier in
          let login = validated "observer_login" identifier in
          Some {directory;database;login}
      | _ -> raise Invalid_config in
    let sql_role = validated "sql_role" identifier in
    let physical_role = validated "physical_role" identifier in
    let authority_login = validated "authority_login" identifier in
    config_require (authority_login <> sql_role && authority_login <> physical_role);
    let authority_database = validated "authority_database" identifier in
    let authority_directory = validated "authority_directory" absolute_path in
    let receiver_directory = validated "receiver_directory" absolute_path in
    config_require (authority_directory <> receiver_directory);
    Option.iter (fun observer ->
      config_require (observer.login <> sql_role && observer.login <> physical_role
                      && observer.login <> authority_login && observer.directory <> authority_directory
                      && observer.directory <> receiver_directory)) observer;
    let system = get "system_identifier" in
    let cluster = config_value (W.cluster_id system) in
    let timeline = number "timeline" in
    let pin = W.identity ~cluster ~timeline:(config_value (W.timeline timeline)) in
    let endpoint_key = get "endpoint_key" in
    let key = config_value (F.key ~pin ~physical_role ~endpoint_key) in
    let sql_generation, _, _, _ = generation "sql" in
    let generation, bundle, sha384, sequence = generation "physical" in
    let relay = {bundle;sha384;sequence;system;timeline;physical_role} in
    let retries = int "retry_count" 8 in
    let initial_ms = int "retry_initial_ms" 30_000 in
    let maximum_ms = int "retry_maximum_ms" 30_000 in
    let reconnect = config_value (W.reconnect ~retries ~initial_ms ~maximum_ms) in
    config_require (Hashtbl.length fields = 0 && sql_role <> physical_role);
    Ok {relay;observer;sql_role;sql_generation;generation;key;endpoint_key;receiver_directory;
        authority_directory;authority_login;authority_database;reconnect}
  with Invalid_config -> Error Configuration

let private_file stats =
  stats.Unix.st_kind = Unix.S_REG && stats.st_uid = Unix.geteuid ()
  && stats.st_perm land 0o7777 = 0o600 && stats.st_nlink = 1

let read_private fd =
  let limit = 8192 in
  try
    let start = Unix.fstat fd in
    if not (private_file start) then Error Private_input
    else if start.st_size < 1 || start.st_size > limit then Error Configuration
    else
      let bytes = Bytes.create (start.st_size + 1) in
      let rec read used =
        if used = Bytes.length bytes then used
        else match Unix.read fd bytes used (Bytes.length bytes - used) with
          | 0 -> used
          | length -> read (used + length)
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> read used in
      let count = read 0 in
      let finish = Unix.fstat fd in
      if not (private_file finish) || count <> start.st_size || finish.st_size <> start.st_size
         || finish.st_mtime <> start.st_mtime || finish.st_ctime <> start.st_ctime
      then Error Private_input
      else parse (Bytes.sub_string bytes 0 count)
  with Unix.Unix_error _ -> Error Private_input

let floor_error = function
  | F.Missing -> Floor_binding_missing
  | F.Policy_refused _ -> Generation_refused
  | F.Invalid | F.Unavailable | F.Commit_unknown -> Floor_unavailable

let check_directories approval =
  if not (W.directory_current approval.receiver) then Error Receiver_directory
  else if not (W.directory_current approval.authority) then Error Floor_unavailable
  else Ok ()

let authority_uri (config : t) =
  Uri.with_query' (Uri.of_string "postgresql:///")
    ["host", config.authority_directory; "dbname", config.authority_database; "user", config.authority_login]
  |> Uri.to_string

let approve ~stdenv (config : t) =
  let* receiver = Result.map_error (fun _ -> Receiver_directory)
      (W.private_receiver ~directory:config.receiver_directory) in
  let* authority = Result.map_error (fun _ -> Floor_unavailable)
      (W.private_receiver ~directory:config.authority_directory) in
  let* () = if W.same_directory receiver authority then Error Configuration else Ok () in
  let login = config.authority_login in
  let* reader = Result.map_error floor_error (F.reader ~login ~uri:(authority_uri config)) in
  let* floor = Result.map_error floor_error
      (F.approve ~stdenv reader config.key ~sql_role:config.sql_role ~sql_generation:config.sql_generation
         ~generation:config.generation ~receiver ~reconnect:config.reconnect) in
  let approval = {floor; receiver; authority} in
  let* () = check_directories approval in
  Ok approval

let check_current ~stdenv approval =
  let* () = check_directories approval in
  let* () = Result.map_error floor_error (F.check_current ~stdenv approval.floor) in
  check_directories approval

type session_result =
  | Finished | Admission_refused of error | Identity_refused | Socket_refused
  | Relay_unavailable | Relay_refused | Transport_refused | Relay_lost | Deadline
  | Cleanup_failed | Stopped | Observer_unavailable | Observer_binding_missing
  | Observer_required

external monotonic_ns : unit -> int64 = "fw_wal_owner_monotonic_ns"
external stream_socket : Unix.file_descr -> bool = "fw_wal_owner_is_stream" [@@noalloc]

let trusted_relay path =
  let current_user = Unix.geteuid () in
  let trusted_owner st = st.Unix.st_uid = 0 || st.st_uid = current_user in
  let rec directory path =
    let st = Unix.lstat path in
    st.st_kind = Unix.S_DIR && trusted_owner st
    && (st.st_perm land 0o022 = 0 || (st.st_uid = 0 && st.st_perm land 0o1000 <> 0))
    && (path = "/" || directory (Filename.dirname path)) in
  let same_file a b =
    a.Unix.st_kind = b.Unix.st_kind && a.st_dev = b.st_dev && a.st_ino = b.st_ino
    && a.st_uid = b.st_uid && a.st_perm = b.st_perm && a.st_size = b.st_size
    && a.st_mtime = b.st_mtime && a.st_ctime = b.st_ctime in
  try
    let st = Unix.lstat path in
    if not (absolute_path path && st.st_kind = Unix.S_REG && trusted_owner st
            && st.st_perm land 0o7022 = 0 && st.st_perm land 0o100 <> 0
            && st.st_size > 0 && st.st_size <= 32 * 1024 * 1024
            && directory (Filename.dirname path)) then false
    else
      let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 in
      Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
        let bytes = Bytes.create 65536 in
        let rec read length =
          match Unix.read fd bytes 0 length with
          | n -> n
          | exception Unix.Unix_error (Unix.EINTR, _, _) -> read length in
        let rec digest remaining acc =
          if remaining = 0 then
            read 1 = 0 && Digestif.SHA256.(to_hex (get acc)) = Wal_relay_digest.sha256
          else
            let length = read (min remaining (Bytes.length bytes)) in
            length > 0
            && digest (remaining - length) (Digestif.SHA256.feed_bytes acc ~len:length bytes) in
        same_file st (Unix.fstat fd) && digest st.st_size (Digestif.SHA256.init ())
        && same_file st (Unix.fstat fd) && same_file st (Unix.lstat path))
  with Unix.Unix_error _ | Sys_error _ -> false

let connected_socket fd directory =
  try
    (Unix.fstat fd).st_kind = Unix.S_SOCK && stream_socket fd &&
    Unix.getsockname fd = Unix.ADDR_UNIX (Filename.concat directory ".s.PGSQL.5432") &&
    (match Unix.getpeername fd with Unix.ADDR_UNIX _ -> true | Unix.ADDR_INET _ -> false)
  with Unix.Unix_error _ -> false

let observed_identity wire =
  match String.split_on_char ' ' wire with
  | [system; timeline] -> (
      match W.cluster_id system, Int64.of_string_opt timeline with
      | Ok cluster, Some n when Int64.to_string n = timeline -> (
          match W.timeline n with
          | Ok timeline -> Some (W.identity ~cluster ~timeline)
          | Error _ -> None)
      | _ -> None)
  | _ -> None

let child_status = function
  | `Exited 0 -> Finished
  | `Exited 5 -> Transport_refused
  | `Exited _ -> Relay_refused
  | `Signaled signal when signal = Sys.sigalrm -> Deadline
  | `Signaled _ -> Relay_lost

type resume = Initial | Exact of string | At_least of string

let resume_arg = function
  | Initial -> "-"
  | Exact segment -> "=" ^ segment
  | At_least segment -> ">" ^ segment

type peer_outcome = Peer_result of session_result | Rotation_ready of string | Private_staging_ready
type private_stage_result = Private_staging_disabled | Private_stage_session of session_result
type private_stage = {policy : A.policy; descriptor : string; live : bool}

let private_error = function
  | A.Expired -> Deadline
  | A.Identity_mismatch -> Identity_refused
  | A.Binding_missing | A.Floor_missing -> Admission_refused Floor_binding_missing
  | A.Unavailable -> Admission_refused Floor_unavailable
  | A.Revoked -> Admission_refused Generation_refused
  | A.Invalid | A.Forbidden | A.Binding_mismatch -> Admission_refused Configuration
  | A.Consumed -> Relay_refused

let ordinary_peer_result = function
  | Peer_result result -> result
  | Rotation_ready _ | Private_staging_ready -> Relay_refused

let rotation_segment wire =
  match String.split_on_char '/' wire with
  | [high; low] when String.length high = 8 && String.length low = 8 ->
      (match Int64.of_string_opt ("0x" ^ high ^ low) with
       | Some boundary when Printf.sprintf "%08LX/%08LX" (Int64.shift_right_logical boundary 32)
                             (Int64.logand boundary 0xffff_ffffL) = wire ->
           let segment = Int64.logand boundary 0xffff_ffff_ff00_0000L in
           if segment = 0L then None
           else Some (Printf.sprintf "%08LX/%08LX" (Int64.shift_right_logical segment 32)
                        (Int64.logand segment 0xffff_ffffL))
       | _ -> None)
  | _ -> None

let serve_peer ?approval ?private_stage ?(check_peer_scope=(fun () -> Ok ())) ?(watch_floor=false) ?rotation
    ~env ~stop_requested ~relay_path ~peer_pid ~socket (config : t) =
  let clock = Eio.Stdenv.clock env in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let check approval =
    let* () = check_peer_scope () in
    let* () = Result.map_error (fun reason -> Admission_refused reason) (check_current ~stdenv approval) in
    check_peer_scope () in
  let admit () =
    match private_stage, approval with
    | Some stage, None ->
        let* () = check_peer_scope () in
        Ok (`Private stage)
    | None, None ->
        let* () = check_peer_scope () in
        let* started = Result.map_error (fun reason -> Admission_refused reason) (approve ~stdenv config) in
        let* () = check_peer_scope () in
        Ok (`Ordinary started)
    | None, Some original ->
        let* () = check original in
        Ok (`Ordinary original)
    | Some _, Some _ -> Error (Admission_refused Configuration) in
  if stop_requested () then Peer_result Stopped
  else if peer_pid < 2 || peer_pid > 2147483647 || not (connected_socket socket config.receiver_directory)
  then Peer_result Socket_refused
  else if not (trusted_relay relay_path) then Peer_result Relay_unavailable
  else try
    match Eio.Time.with_timeout_exn clock 3. admit with
    | Error refusal -> Peer_result refusal
    | Ok _ when stop_requested () -> Peer_result Stopped
    | Ok admission ->
        Eio.Switch.run (fun sw ->
          let local = Eio_unix.Fd.of_unix ~sw ~close_unix:false socket in
          let evidence, report = Eio_unix.pipe sw in
          let launch, release_launch = Eio_unix.pipe sw in
          let stream, release_stream = Eio_unix.pipe sw in
          let allowance =
            match private_stage with
            | Some stage when stage.live -> Int64.mul (Int64.of_int (A.attempt_limit_ms stage.policy)) 1_000_000L
            | _ -> 8_000_000_000L in
          let native_deadline = Int64.add (monotonic_ns ()) allowance in
          let fd = Eio_unix.Resource.fd in
          let descriptor = Option.map (fun _ -> Eio_unix.pipe sw) private_stage in
          let devnull = Unix.openfile "/dev/null" [Unix.O_WRONLY; Unix.O_CLOEXEC] 0 in
          let diagnostics = Eio_unix.Fd.of_unix ~sw ~close_unix:true devnull in
          let child = Eio.Time.with_timeout_exn clock 3. (fun () ->
            Eio_unix.Process.spawn_unix ~sw (Eio.Stdenv.process_mgr env)
              ~executable:relay_path ~env:[|"LC_ALL=C"; "OPENSSL_CONF=/dev/null"|]
              ~fds:([0, local, `Blocking; 1, fd report, `Blocking; 2, diagnostics, `Blocking;
                     3, fd launch, `Blocking; 4, fd stream, `Blocking]
                    @ (match descriptor with Some (input, _) -> [5, fd input, `Blocking] | None -> []))
              ([relay_path; config.relay.bundle; config.relay.sha384; config.relay.system;
                Int64.to_string config.relay.timeline; config.relay.physical_role; string_of_int peer_pid;
                "3"; Int64.to_string native_deadline; Int64.to_string config.relay.sequence; "4"]
               @ (match private_stage, rotation with
                  | Some stage, _ -> [if stage.live then "serve-private" else "stage-private"]
                  | None, Some resume -> ["rotate"; resume_arg resume]
                  | _ -> []))) in
          Eio.Flow.close report;
          Eio.Flow.close launch;
          Eio.Flow.close stream;
          Option.iter (fun (input, _) -> Eio.Flow.close input) descriptor;
          let await seconds =
            Eio.Time.with_timeout clock seconds (fun () -> Ok (Eio.Process.await child)) in
          let cleanup () =
            Eio.Flow.close release_launch;
            Eio.Flow.close release_stream;
            Option.iter (fun (_, output) -> Eio.Flow.close output) descriptor;
            match await 0.25 with
            | Ok _ -> true
            | Error `Timeout ->
                Eio.Process.signal child Sys.sigterm;
                (match await 1. with
                 | Ok _ -> true
                 | Error `Timeout ->
                     Eio.Process.signal child Sys.sigkill;
                     Result.is_ok (await 1.)) in
          let gate out =
            if stop_requested () then Error Stopped
            else if monotonic_ns () >= native_deadline then Error Deadline
            else (Eio.Flow.copy_string "\001" out; Eio.Flow.close out; Ok ()) in
          let report = Eio.Buf_read.of_flow ~initial_size:34 ~max_size:34 evidence in
          let await_child ~streaming =
            match Eio.Process.await child with
            | `Exited 7 when not streaming && Option.exists (fun stage -> not stage.live) private_stage -> Private_staging_ready
            | `Exited 0 when not streaming -> Peer_result Relay_refused
            | `Exited 6 when streaming && Option.is_some rotation ->
                (match Eio.Buf_read.take 18 report with
                 | wire when wire.[17] = '\n' ->
                     (match rotation_segment (String.sub wire 0 17) with
                     | Some segment when Eio.Buf_read.at_end_of_input report -> Rotation_ready segment
                     | _ -> Peer_result Relay_refused)
                 | _ -> Peer_result Relay_refused
                 | exception (End_of_file | Eio.Buf_read.Buffer_limit_exceeded) -> Peer_result Relay_refused)
            | status -> Peer_result (child_status status) in
          let rec watch_private policy =
            Eio_unix.sleep 1.;
            let check () =
              let* () = check_peer_scope () in
              let* () = Result.map_error private_error (A.check_current ~env policy) in
              check_peer_scope () in
            match Eio.Time.with_timeout_exn clock 2. check with
            | Ok () -> watch_private policy
            | Error refusal -> Peer_result refusal
            | exception Eio.Time.Timeout -> Peer_result (Admission_refused Floor_unavailable) in
          let rec watch_durable_floor approval =
            Eio_unix.sleep 1.;
            match Eio.Time.with_timeout_exn clock 2. (fun () -> check approval) with
            | Ok () -> watch_durable_floor approval
            | Error refusal -> Peer_result refusal
            | exception Eio.Time.Timeout -> Peer_result (Admission_refused Floor_unavailable) in
          let before () =
            match admission with
            | `Ordinary approval ->
                let* () = Eio.Time.with_timeout_exn clock 2. (fun () -> check approval) in
                Ok (`Ordinary approval)
            | `Private stage ->
                let* () = check_peer_scope () in
                let* attempt = Result.map_error private_error (A.before_connect ~env stage.policy) in
                let* () = check_peer_scope () in
                Ok (`Private (stage, attempt)) in
          let after approval observed =
            match approval with
            | `Ordinary approval ->
                if W.check_identity (F.policy approval.floor) observed <> Ok () then Error Identity_refused
                else Eio.Time.with_timeout_exn clock 2. (fun () -> check approval)
            | `Private (stage, attempt) ->
                let* () = check_peer_scope () in
                let* () = Result.map_error private_error (A.after_identity attempt ~observed) in
                let* () = check_peer_scope () in
                if stage.live then Ok () else Error Relay_refused in
          let run () =
            match before () with
            | Error refusal -> Peer_result refusal
            | Ok checkpoint ->
                (match gate release_launch with
                 | Error outcome -> Peer_result outcome
                 | Ok () ->
                     (match descriptor, private_stage with
                      | Some (_, output), Some stage ->
                          Eio.Flow.copy_string stage.descriptor output;
                          Eio.Flow.close output
                      | _ -> ());
                     match Eio.Buf_read.line report with
                     | exception End_of_file -> await_child ~streaming:false
                     | exception Eio.Buf_read.Buffer_limit_exceeded -> Peer_result Identity_refused
                     | wire ->
                         match observed_identity wire with
                         | None -> Peer_result Identity_refused
                         | Some observed ->
                             match after checkpoint observed with
                             | Error refusal -> Peer_result refusal
                             | Ok () ->
                                 match gate release_stream with
                                 | Error outcome -> Peer_result outcome
                                 | Ok () ->
                                     match admission with
                                     | `Ordinary approval when watch_floor ->
                                         Eio.Fiber.first (fun () -> await_child ~streaming:true)
                                           (fun () -> watch_durable_floor approval)
                                     | `Private stage when stage.live ->
                                         Eio.Fiber.first (fun () -> await_child ~streaming:true)
                                           (fun () -> watch_private stage.policy)
                                     | _ -> await_child ~streaming:true) in
          let rec wait_stop () =
            if stop_requested () then Peer_result Stopped
            else (Eio_unix.sleep 0.05; wait_stop ()) in
          match Eio.Fiber.first (fun () -> Eio.Time.with_timeout_exn clock 54. run) wait_stop with
          | decision -> if Eio.Cancel.protect cleanup then decision else Peer_result Cleanup_failed
          | exception ex -> if Eio.Cancel.protect cleanup then raise ex else Peer_result Cleanup_failed)
  with
  | Eio.Time.Timeout -> Peer_result Deadline
  | Eio.Io _ | Unix.Unix_error _ | Sys_error _ -> Peer_result Relay_unavailable


let serve_one ~env ~stop_requested ~relay_path ~peer_pid ~socket (config : t) =
  if Option.is_some config.observer then Observer_required
  else ordinary_peer_result (serve_peer ~env ~stop_requested ~relay_path ~peer_pid ~socket config)

module P = Framework_db.Postgres
module Q = Framework_db.Query
module T = Framework_db.Sql_type

let observer_query view_name field =
  let view = Q.table view_name in
  let system_text = T.text ~max_bytes:20 () and login_text = T.text ~max_bytes:63 () in
  let system = Q.column view "system_identifier" system_text
  and login = Q.column view "login" login_text in
  let system_param = Q.left (Q.param system_text)
  and login_param = Q.right (T.scalar system_text) (Q.param login_text) in
  let params = T.pair (T.scalar system_text) (T.scalar login_text) in
  Q.find view ~params (Q.field (field view system))
    ~where:(Q.and_ (Q.equal system system_param) (Q.equal login login_param))

let receiver_pid view_name = observer_query view_name (fun view _ -> Q.column view "pid" T.int64)
let observed_pid = receiver_pid "fw_wal_receiver_identity"
let rotating_pid = receiver_pid "fw_wal_receiver_rotation_identity"
let seed_ready = observer_query "fw_wal_seed_readiness" (fun _ system -> system)

type observer_scope = {
  directory_pin : W.receiver;
  receiver_pin : W.receiver;
  authority_pin : W.receiver;
  db : P.runtime P.Config.t;
  login : string;
}

let observer_scope ?approval (config : t) observer =
  let* directory_pin = Result.map_error (fun _ -> Observer_unavailable)
      (W.private_receiver ~directory:observer.directory) in
  let* receiver_pin, authority_pin = match approval with
    | Some original -> Ok (original.receiver, original.authority)
    | None ->
        let* receiver = Result.map_error (fun _ -> Socket_refused)
            (W.private_receiver ~directory:config.receiver_directory) in
        let* authority = Result.map_error (fun _ -> Observer_unavailable)
            (W.private_receiver ~directory:config.authority_directory) in
        Ok (receiver, authority) in
  let* () =
    if W.same_directory directory_pin receiver_pin || W.same_directory directory_pin authority_pin
    then Error Observer_unavailable else Ok () in
  let uri = Uri.with_query' (Uri.of_string "postgresql:///")
      ["host", observer.directory; "dbname", observer.database; "user", observer.login]
      |> Uri.to_string in
  let* db = Result.map_error (fun _ -> Observer_unavailable)
      (P.Config.local_runtime ~user:observer.login ~uri ()) in
  Ok {directory_pin;receiver_pin;authority_pin;db;login=observer.login}

let check_observer_scope scope =
  if not (W.directory_current scope.receiver_pin) then Error Socket_refused
  else if not (W.directory_current scope.directory_pin && W.directory_current scope.authority_pin)
  then Error Observer_unavailable
  else Ok ()

let check_seed ~env (config : t) =
  let stdenv = (env :> Caqti_eio.stdenv) in
  match config.observer with
  | None -> Error Observer_required
  | Some observer ->
      let run () =
        let* approval = Result.map_error (fun reason -> Admission_refused reason) (approve ~stdenv config) in
        let* scope = observer_scope ~approval config observer in
        let* () = check_observer_scope scope in
        let* found = Result.map_error (fun _ -> Observer_unavailable)
            (P.with_connection ~stdenv scope.db (fun session ->
              P.find_opt session seed_ready (config.relay.system, scope.login))) in
        let* () = check_observer_scope scope in
        match found with
        | Some system when system = config.relay.system -> Ok ()
        | _ -> Error Observer_binding_missing in
      match Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 3. run with
      | result -> result
      | exception Eio.Time.Timeout -> Error Deadline
      | exception (Eio.Io _ | Unix.Unix_error _ | Sys_error _) -> Error Observer_unavailable

let observe_receiver ~stdenv ~rotating scope (config : t) =
  let* () = check_observer_scope scope in
  let* pid = Result.map_error (fun _ -> Observer_unavailable)
      (P.with_connection ~stdenv scope.db (fun session ->
        P.find_opt session (if rotating then rotating_pid else observed_pid) (config.relay.system, scope.login))) in
  let* () = check_observer_scope scope in
  match pid with
  | Some pid when pid >= 2L && pid <= 2147483647L -> Ok (Int64.to_int pid)
  | _ -> Error Observer_binding_missing

let serve_in_scope ?approval ?private_stage ?watch_floor ?rotation ~env ~stop_requested ~relay_path ~socket scope config =
  let stdenv = (env :> Caqti_eio.stdenv) in
  if stop_requested () then Peer_result Stopped
  else match Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 2.
               (fun () -> observe_receiver ~stdenv ~rotating:(Option.is_some rotation) scope config) with
    | Ok peer_pid ->
        serve_peer ?approval ?private_stage ?watch_floor ?rotation ~check_peer_scope:(fun () -> check_observer_scope scope)
          ~env ~stop_requested ~relay_path ~peer_pid ~socket config
    | Error refusal -> Peer_result refusal
    | exception Eio.Time.Timeout -> Peer_result Deadline

let serve_observed ~env ~stop_requested ~relay_path ~socket (config : t) =
  if stop_requested () then Stopped
  else if not (connected_socket socket config.receiver_directory) then Socket_refused
  else match config.observer with
    | None -> Observer_required
    | Some observer ->
        (match observer_scope config observer with
         | Ok scope -> ordinary_peer_result (serve_in_scope ~env ~stop_requested ~relay_path ~socket scope config)
         | Error refusal -> refusal)

let private_observed ~live policy ~env ~stop_requested ~relay_path ~socket (config : t) =
  let run () =
    if stop_requested () then Error Stopped
    else if not (connected_socket socket config.receiver_directory) then Error Socket_refused
    else
      let* observer = match config.observer with None -> Error Observer_required | Some o -> Ok o in
      let* scope = observer_scope config observer in
      let* reader = Result.map_error (fun _ -> Admission_refused Configuration)
          (B.reader ~login:config.authority_login ~uri:(authority_uri config)) in
      let* identity =
        match W.cluster_id config.relay.system, W.timeline config.relay.timeline with
        | Ok cluster, Ok timeline -> Ok (W.identity ~cluster ~timeline)
        | _ -> Error (Admission_refused Configuration) in
      let* descriptor = Result.map_error private_error
          (A.staging_descriptor policy ~reader ~generation:config.generation ~identity
             ~physical_role:config.relay.physical_role ~endpoint_key:config.endpoint_key) in
      let private_stage = {policy;descriptor;live} in
      Ok (serve_in_scope ~private_stage ~env ~stop_requested ~relay_path ~socket scope config) in
  match run () with
  | Ok Private_staging_ready -> Private_staging_disabled
  | Ok (Peer_result outcome) | Error outcome -> Private_stage_session outcome
  | Ok (Rotation_ready _) -> Private_stage_session Relay_refused

let stage_private_observed = private_observed ~live:false

let serve_private_observed policy ~env ~stop_requested ~relay_path ~socket config =
  match private_observed ~live:true policy ~env ~stop_requested ~relay_path ~socket config with
  | Private_stage_session outcome -> outcome
  | Private_staging_disabled -> Relay_refused

type listener_result =
  | Session of session_result | Socket_occupied | Listener_unavailable
  | Listener_cleanup_failed | Retry_exhausted

type rotation_result = Listener_result of listener_result | Rotation_exhausted

let same_socket expected candidate =
  candidate.Unix.st_kind = Unix.S_SOCK && candidate.st_uid = Unix.geteuid ()
  && expected.Unix.st_dev = candidate.st_dev && expected.st_ino = candidate.st_ino

let socket_stat path =
  match Unix.lstat path with
  | stats -> Some stats
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> None

type rotation_budget = int

let rotation_budget count = if count >= 1 && count <= 4 then Some count else None

let listen ?rotations ~env ~stop_requested ~relay_path (config : t) =
  let clock = Eio.Stdenv.clock env in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let path = Filename.concat config.receiver_directory ".s.PGSQL.5432" in
  let rec wait_stop () =
    if not (stop_requested ()) then (Eio_unix.sleep 0.05; wait_stop ()) in
  let accepted fd =
    let rec loop () =
      if stop_requested () then None
      else
        match Unix.accept ~cloexec:true fd with
        | socket, Unix.ADDR_UNIX _ -> Some socket
        | socket, Unix.ADDR_INET _ -> Unix.close socket; None
        | exception Unix.Unix_error (Unix.EINTR, _, _) -> loop ()
        | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) ->
            Eio.Fiber.first (fun () -> Eio_unix.await_readable fd) wait_stop;
            loop () in
    loop () in
  let with_listener approval scope =
    let fd = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
    let bound = ref None in
    let remove () =
      match !bound with
      | None -> true
      | Some owned when W.directory_current approval.receiver ->
          (match socket_stat path with
           | None -> true
           | Some current when same_socket owned current -> Unix.unlink path; true
           | Some _ -> false)
      | Some _ -> false in
    let valid_binding () =
      W.directory_current approval.receiver &&
      match !bound, socket_stat path with
      | Some expected, Some current -> same_socket expected current
      | _ -> false in
    let initial_rotation = Option.map (fun _ -> Initial) rotations in
    let rec listen rotation remaining attempt =
      if stop_requested () then Listener_result (Session Stopped)
      else if not (valid_binding ()) then Listener_result Listener_unavailable
      else match accepted fd with
        | None -> Listener_result (Session Stopped)
        | Some socket ->
            let result = Fun.protect ~finally:(fun () -> Unix.close socket) (fun () ->
              if not (valid_binding ()) then Peer_result Socket_refused
              else serve_in_scope ~approval ~watch_floor:true ?rotation ~env ~stop_requested ~relay_path ~socket scope config) in
            (match result with
             | Peer_result Finished ->
                 let resume = match rotation with
                   | Some (Exact segment) -> Some (At_least segment)
                   | resume -> resume in
                 retry resume remaining (W.after_clean_disconnect attempt)
             | Private_staging_ready -> Listener_result (Session Relay_refused)
             | Rotation_ready _ when stop_requested () -> Listener_result (Session Stopped)
             | Rotation_ready segment ->
                 if remaining = 0 then Rotation_exhausted else listen (Some (Exact segment)) (remaining - 1) attempt
             | Peer_result Transport_refused -> retry rotation remaining (W.after_failure attempt W.Transport_lost)
             | Peer_result terminal -> Listener_result (Session terminal))
    and retry rotation remaining = function
      | _ when stop_requested () -> Listener_result (Session Stopped)
      | W.Stop _ -> Listener_result Retry_exhausted
      | W.Retry {delay_ms;attempt} ->
          Eio.Fiber.first (fun () -> Eio_unix.sleep (float delay_ms /. 1000.)) wait_stop;
          listen rotation remaining attempt in
    let run () =
      let* () = check_directories approval in
      Ok (if Option.is_some (socket_stat path) then Listener_result Socket_occupied
          else (
            Unix.set_nonblock fd;
            match Unix.bind fd (Unix.ADDR_UNIX path) with
            | exception Unix.Unix_error (Unix.EADDRINUSE, _, _) -> Listener_result Socket_occupied
            | () ->
                (match socket_stat path with
                 | Some stats when stats.st_kind = Unix.S_SOCK && stats.st_uid = Unix.geteuid () ->
                     bound := Some stats;
                     if not (valid_binding ()) then Listener_result Listener_unavailable else (
                       Unix.chmod path 0o600;
                       Unix.listen fd 1;
                       listen initial_rotation (Option.value rotations ~default:0) (W.start (F.policy approval.floor)))
                 | _ -> Listener_result Listener_unavailable))) in
    let cleanup () =
      let closed = try Unix.close fd; true with Unix.Unix_error _ -> false in
      let removed = try remove () with Unix.Unix_error _ -> false in
      closed && removed in
    let execute () =
      match Eio.Fiber.first run (fun () -> Eio_unix.sleep 90.; Ok (Listener_result (Session Deadline))) with
      | Ok result -> result
      | Error error -> Listener_result (Session (Admission_refused error))
      | exception (Unix.Unix_error _ | Eio.Io _) -> Listener_result Listener_unavailable in
    match execute () with
    | result -> if Eio.Cancel.protect cleanup then result else Listener_result Listener_cleanup_failed
    | exception ex -> if Eio.Cancel.protect cleanup then raise ex else Listener_result Listener_cleanup_failed in
  if stop_requested () then Listener_result (Session Stopped)
  else match config.observer with
    | None -> Listener_result (Session Observer_required)
    | Some observer ->
        if not (trusted_relay relay_path) then Listener_result (Session Relay_unavailable)
        else match Eio.Time.with_timeout_exn clock 3. (fun () -> approve ~stdenv config) with
          | Error error -> Listener_result (Session (Admission_refused error))
          | Ok _ when stop_requested () -> Listener_result (Session Stopped)
          | Ok approval ->
              (match observer_scope ~approval config observer with
               | Error refusal -> Listener_result (Session refusal)
               | Ok scope ->
                   try with_listener approval scope with Unix.Unix_error _ -> Listener_result Listener_unavailable)
          | exception Eio.Time.Timeout -> Listener_result (Session Deadline)

let listen_observed ~env ~stop_requested ~relay_path config =
  match listen ~env ~stop_requested ~relay_path config with
  | Listener_result result -> result
  | Rotation_exhausted -> Session Relay_refused
let listen_rotating rotations = listen ~rotations
