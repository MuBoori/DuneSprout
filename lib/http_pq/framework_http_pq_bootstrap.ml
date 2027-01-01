open Framework_http_internal

type endpoint = {helper : string; work_directory : string; dns_name : string; port : int}
type configuration = {endpoint : endpoint; credentials : string}
type public_routes = Contract.t

type error =
  | Invalid_configuration | Invalid_environment | Production_disabled | Nonpublic_routes
  | Helper_refused | Credentials_refused | Bind_refused | Accept_refused
  | Peer_refused | Request_refused | Output_refused | Timed_out | Transport_refused
  | Cleanup_failed

exception Refused of error
exception Retired

let head_limit = 4096
let header_limit = 99
let response_limit = 8192
let connection_limit_ms = 2500
let helper_limit = 32 * 1024 * 1024

let canonical_path path =
  String.length path <= 4095 && not (String.contains path '\000') &&
  match String.split_on_char '/' path with
  | "" :: (_ :: _ as rest) -> List.for_all (fun p -> p <> "" && p <> "." && p <> "..") rest
  | _ -> false

let letter = function 'a' .. 'z' -> true | _ -> false

let canonical_dns name =
  let label part =
    let length = String.length part in
    length > 0 && length <= 63 && part.[0] <> '-' && part.[length - 1] <> '-' &&
    String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' -> true | _ -> false) part in
  String.length name <= 253 && String.exists letter name &&
  List.for_all label (String.split_on_char '.' name)

let endpoint ~helper ~work_directory ~dns_name ~port =
  if port < 0 || port > 65535 || not (List.for_all canonical_path [helper; work_directory]) ||
     not (canonical_dns dns_name) then Error Invalid_configuration
  else Ok {helper; work_directory; dns_name; port}

let configuration ~helper ~work_directory ~credentials ~dns_name ~port =
  if work_directory = credentials || not (canonical_path credentials) then Error Invalid_configuration
  else Result.map (fun endpoint -> {endpoint; credentials})
      (endpoint ~helper ~work_directory ~dns_name ~port)

let public_routes app =
  if Contract.ordinary_public_reads app then Ok app else Error Nonpublic_routes

let trusted_directories path =
  let rec loop dir =
    let st = Unix.lstat dir in
    st.st_kind = Unix.S_DIR && (st.st_uid = 0 || st.st_uid = Unix.geteuid ()) &&
    (st.st_perm land 0o022 = 0 || (st.st_uid = 0 && st.st_perm land 0o1000 <> 0)) &&
    (dir = "/" || loop (Filename.dirname dir)) in
  loop path

let private_directory path =
  let st = Unix.lstat path in
  st.st_kind = Unix.S_DIR && st.st_uid = Unix.geteuid () && st.st_perm land 0o077 = 0 &&
  trusted_directories (Filename.dirname path)

let file_operation error f =
  match f () with
  | value -> value
  | exception (Unix.Unix_error _ | Sys_error _) -> raise (Refused error)

let executable st =
  let open Unix in
  st.st_kind = S_REG && (st.st_uid = 0 || st.st_uid = geteuid ()) &&
  st.st_perm land 0o022 = 0 && st.st_perm land 0o100 <> 0 &&
  st.st_size > 0 && st.st_size <= helper_limit

let file path flags perm f =
  let fd = Unix.openfile path flags perm in
  Fun.protect (fun () -> f fd) ~finally:(fun () -> Unix.close fd)

let copy_verified helper target =
  let refuse () = raise (Refused Helper_refused) in
  let before = Unix.lstat helper in
  if not (executable before && trusted_directories (Filename.dirname helper)) then refuse ();
  file helper [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 @@ fun source ->
  let opened = Unix.fstat source in
  if not (executable opened) || opened.st_dev <> before.st_dev || opened.st_ino <> before.st_ino
     || opened.st_size <> before.st_size then refuse ();
  file target [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] 0o600 @@ fun destination ->
  let buffer = Bytes.create 65536 in
  let rec copy digest remaining =
    let amount = Unix.read source buffer 0 (min (Bytes.length buffer) (remaining + 1)) in
    if amount > remaining || (amount = 0 && remaining <> 0) then refuse ();
    if amount = 0 then Digestif.SHA256.(to_hex (get digest))
    else (
      if Unix.write destination buffer 0 amount <> amount then refuse ();
      copy (Digestif.SHA256.feed_bytes digest buffer ~len:amount) (remaining - amount)) in
  let actual = copy Digestif.SHA256.empty opened.st_size in
  if actual <> Helper_digest.sha256 then refuse ();
  Unix.fchmod destination 0o500

let require_private_credentials credentials =
  file_operation Credentials_refused (fun () ->
    if not (private_directory credentials) then raise (Refused Credentials_refused))

let with_verified_executable endpoint run =
  file_operation Invalid_configuration (fun () ->
    if not (private_directory endpoint.work_directory) then raise (Refused Invalid_configuration));
  let directory = file_operation Helper_refused (fun () ->
    Filename.temp_dir ~temp_dir:endpoint.work_directory ~perms:0o700 "fw-pq-http-" "") in
  let executable = Filename.concat directory "helper" in
  let cleanup () =
    file_operation Cleanup_failed (fun () ->
      (try Unix.unlink executable with Unix.Unix_error (Unix.ENOENT, _, _) -> ());
      Unix.rmdir directory) in
  match (file_operation Helper_refused (fun () -> copy_verified endpoint.helper executable);
         run executable) with
  | result -> cleanup (); result
  | exception error ->
      let backtrace = Printexc.get_raw_backtrace () in
      (try cleanup () with Refused Cleanup_failed -> ());
      Printexc.raise_with_backtrace error backtrace

let with_verified_helper config run =
  require_private_credentials config.credentials;
  with_verified_executable config.endpoint run

let wire_lines frame =
  let line raw =
    let length = String.length raw in
    if length = 0 || raw.[length - 1] <> '\r' then raise Exit;
    String.sub raw 0 (length - 1) in
  match List.rev (String.split_on_char '\n' frame) with
  | "" :: "\r" :: reversed when List.length reversed <= 1 + header_limit ->
      (try Some (List.rev_map line reversed) with Exit -> None)
  | _ -> None

let upgrade = function
  | "upgrade", _ -> true
  | "connection", value ->
      String.split_on_char ',' value
      |> List.exists (fun token -> String.lowercase_ascii (String.trim token) = "upgrade")
  | _ -> false

let ingress ~dns_name ~port ~peer frame =
  let host = dns_name ^ ":" ^ string_of_int port in
  let parse = Request_head.parse_framed ~host ~allow_default_host:false ~max_body_bytes:0 in
  match Option.map parse (wire_lines frame) with
  | Some (Ok (meth, target, headers, (Request_head.No_body | Fixed 0)))
      when not (List.exists upgrade headers) ->
      let keep (name, _) = match name with
        | "accept" | "accept-language" | "if-none-match" -> true
        | _ -> false in
      Some (Ingress.make_connected ~meth ~target ~headers:(List.filter keep headers) ~body:"" ~peer)
  | _ -> None

let length_prefix length =
  let bytes = Cstruct.create 4 in
  Cstruct.BE.set_uint32 bytes 0 (Int32.of_int length);
  bytes

let respond ~clock ~expires ~guard reply app ~dns_name ~port ~peer frame =
  guard ();
  match ingress ~dns_name ~port ~peer frame with
  | None -> Eio.Flow.write reply [length_prefix 0]
  | Some ingress ->
      let output = Output.create ~write:(fun ~claim (wire : Reply.wire) ->
        let length = String.length wire.head + String.length wire.body in
        if wire.connection <> Reply.Close || length > response_limit then raise (Refused Output_refused);
        let bytes = [length_prefix length; Cstruct.of_string wire.head; Cstruct.of_string wire.body] in
        guard ();
        claim ();
        Eio.Flow.write reply bytes) in
      Scope.with_request ~clock ~expires (fun scope ->
        Dispatch.dispatch_and_write app scope ingress output)

let unsigned ~limit field =
  let invalid () = raise (Refused Transport_refused) in
  if field = "" || String.length field > 5 ||
     not (String.for_all (function '0' .. '9' -> true | _ -> false) field) then invalid ();
  match int_of_string_opt field with
  | Some n when n > 0 && n <= limit && string_of_int n = field -> n
  | _ -> invalid ()

let frame_budget ?(guard=ignore) input line ~clock ~reply app ~dns_name ~port =
  match String.split_on_char ' ' line with
  | ["PEER_FRAME"; time; length] ->
      let millis = unsigned ~limit:connection_limit_ms time in
      let length = unsigned ~limit:head_limit length in
      let span = Mtime.Span.(millis * ms) in
      let expires = match Mtime.add_span (Eio.Time.Mono.now clock) span with
        | Some expires -> expires
        | None -> raise (Refused Transport_refused) in
      let timeout = Eio.Time.Timeout.seconds clock (float_of_int millis /. 1000.) in
      (try Eio.Time.Timeout.run_exn timeout (fun () ->
         let address = Eio.Net.Ipaddr.of_raw (Eio.Buf_read.take 4 input) in
         let peer_port = String.get_uint16_be (Eio.Buf_read.take 2 input) 0 in
         if peer_port = 0 then raise (Refused Transport_refused);
         let frame = Eio.Buf_read.take length input in
         respond ~clock ~expires ~guard reply app ~dns_name ~port ~peer:(`Tcp (address, peer_port)) frame)
       with Eio.Time.Timeout -> ());
      Eio.Buf_read.line input
  | _ -> line

let checked_outcome child line =
  match Eio.Process.await child, line with
  | `Exited 0, "ADMITTED" -> Ok ()
  | `Exited 1, "CONFIG_REFUSED" -> Error Credentials_refused
  | `Exited 1, "BIND_REFUSED" -> Error Bind_refused
  | `Exited 1, "ACCEPT_REFUSED" -> Error Accept_refused
  | `Exited 1, "TLS_REFUSED" -> Error Peer_refused
  | `Exited 1, "HTTP_REFUSED" -> Error Request_refused
  | `Exited 1, "OUTPUT_REFUSED" -> Error Output_refused
  | `Exited 1, "TIMED_OUT" -> Error Timed_out
  | _ -> Error Transport_refused

let start_child ~sw env config ~mode ?peer ~arguments executable =
  let mgr = Eio.Stdenv.process_mgr env in
  let control, reply = Eio_unix.pipe sw and announce, frames = Eio_unix.pipe sw in
  let args = [executable; config.credentials; config.endpoint.dns_name] @ arguments in
  let child_env = [|"LC_ALL=C"; "OPENSSL_CONF=/dev/null"; "FRAMEWORK_ENV=" ^ mode|] in
  let child = match peer with
    | None ->
        Eio.Process.spawn ~sw mgr ~executable ~stdin:control ~stdout:frames
          ~stderr:Eio.Flow.null ~env:child_env args
    | Some peer ->
        let diagnostics = Unix.openfile "/dev/null" [Unix.O_WRONLY; Unix.O_CLOEXEC] 0 in
        let diagnostics = Eio_unix.Fd.of_unix ~sw ~close_unix:true diagnostics in
        let fd = Eio_unix.Resource.fd in
        let fds = [0, fd control, `Nonblocking; 1, fd frames, `Nonblocking;
                   2, diagnostics, `Blocking; 3, peer, `Nonblocking] in
        Eio_unix.Process.spawn_unix ~sw mgr ~executable ~env:child_env ~fds args in
  Eio.Flow.close control;
  Eio.Flow.close frames;
  child, Eio.Buf_read.of_flow ~max_size:head_limit announce, reply

let exchange env config app ~mode ~on_listening executable =
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 7.) @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let child, input, reply = start_child ~sw env config ~mode
      ~arguments:[string_of_int config.endpoint.port] executable in
  let line = Eio.Buf_read.line input in
  let outcome =
    match String.split_on_char ' ' line with
    | ["READY"; port] ->
        let port = unsigned ~limit:65535 port in
        if config.endpoint.port <> 0 && config.endpoint.port <> port then raise (Refused Transport_refused);
        on_listening port;
        frame_budget input (Eio.Buf_read.line input) ~clock ~reply app ~dns_name:config.endpoint.dns_name ~port
    | _ -> line in
  checked_outcome child outcome

let transport run =
  try run () with
  | Refused error -> Error error
  | Eio.Time.Timeout -> Error Timed_out
  | Eio.Io _ | End_of_file | Eio.Buf_read.Buffer_limit_exceeded -> Error Transport_refused

let environment () =
  let module Config = Framework_core.Configuration in
  match Config.environment ~read:Sys.getenv_opt () with
  | Ok Development -> Ok "development"
  | Ok Test -> Ok "test"
  | Ok Production -> Error Production_disabled
  | Error _ -> Error Invalid_environment

let with_development run =
  Result.bind (environment ()) (fun mode -> transport (fun () -> run mode))

let serve_one env config app ~on_listening =
  with_development (fun mode ->
    with_verified_helper config (exchange env config app ~mode ~on_listening))

let connection_timeout clock =
  Eio.Time.Timeout.seconds clock (float_of_int connection_limit_ms /. 1000.)

let is_pin identity =
  String.length identity = 64 &&
  String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) identity

let enrollment env config ~mode executable =
  let clock = Eio.Stdenv.mono_clock env in
  Eio.Time.Timeout.run_exn (connection_timeout clock) @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let child, input, _ = start_child ~sw env config ~mode
      ~arguments:[string_of_int config.endpoint.port; "--check-enrollment"] executable in
  let line = Eio.Buf_read.line input in
  let status = Eio.Process.await child in
  match status, String.split_on_char ' ' line with
  | `Exited 0, ["PROFILE"; identity; client_key] when is_pin identity && is_pin client_key &&
      Eio.Buf_read.at_end_of_input input -> identity, client_key
  | `Exited 1, ["CONFIG_REFUSED"] -> raise (Refused Credentials_refused)
  | _ -> raise (Refused Transport_refused)

let serve_connection ?(guard=ignore) env config app ~mode ~port ~identity executable flow =
  let clock = Eio.Stdenv.mono_clock env in
  let attempt () =
    Eio.Switch.run @@ fun sw ->
    guard ();
    let peer = Eio_unix.Net.fd flow in
    let child, input, reply = start_child ~sw env config ~mode ~peer
        ~arguments:[string_of_int port; "--connected"; identity] executable in
    let line = Eio.Buf_read.line input in
    let outcome = frame_budget ~guard input line ~clock ~reply app ~dns_name:config.endpoint.dns_name ~port in
    match checked_outcome child outcome with
    | Ok () | Error (Peer_refused | Request_refused | Output_refused | Timed_out) -> ()
    | Error error -> raise (Refused error) in
  try Eio.Time.Timeout.run_exn (connection_timeout clock) attempt with
  | Retired | Eio.Time.Timeout | Refused Output_refused
  | Eio.Io (Eio.Net.E (Eio.Net.Connection_reset _), _) -> ()

let valid_limit max_connections = max_connections >= 1 && max_connections <= 8

let run_listener env endpoint ~max_connections ~stop ~on_listening handle =
  let run () =
    Eio.Switch.run @@ fun sw ->
    if not (Eio.Promise.is_resolved stop) then (
      let listener =
        match Eio.Net.listen ~sw ~reuse_addr:true ~backlog:max_connections
            (Eio.Stdenv.net env) (`Tcp (Eio.Net.Ipaddr.V4.loopback, endpoint.port)) with
        | listener -> listener
        | exception Eio.Io _ -> raise (Refused Bind_refused) in
      let port = match Eio.Net.listening_addr listener with
        | `Tcp (ip, port) when ip = Eio.Net.Ipaddr.V4.loopback && port > 0 &&
            (endpoint.port = 0 || endpoint.port = port) -> port
        | _ -> raise (Refused Bind_refused) in
      if not (Eio.Promise.is_resolved stop) then (
        on_listening port;
        let failed, report_failure = Eio.Promise.create () in
        let report error = ignore (Eio.Promise.try_resolve report_failure error) in
        let handle flow _ =
          if not (Eio.Promise.is_resolved stop || Eio.Promise.is_resolved failed) then
            try handle port flow with
            | Refused error -> report error
            | Eio.Io _ | End_of_file | Eio.Buf_read.Buffer_limit_exceeded -> report Transport_refused in
        Eio.Fiber.first
          (fun () -> Eio.Net.run_server ~max_connections ~on_error:raise listener handle)
          (fun () -> raise (Refused (Eio.Promise.await failed))))) in
  Eio.Fiber.first run (fun () -> Eio.Promise.await stop)

let serve env config app ~max_connections ~stop ~on_listening =
  with_development (fun mode ->
    if not (valid_limit max_connections) then Error Invalid_configuration
    else if Eio.Promise.is_resolved stop then Ok ()
    else with_verified_helper config (fun executable ->
      let warmed = Eio.Fiber.first
          (fun () -> Some (enrollment env config ~mode executable))
          (fun () -> Eio.Promise.await stop; None) in
      Option.iter (fun (identity, _) ->
        run_listener env config.endpoint ~max_connections ~stop ~on_listening
          (fun port flow -> serve_connection env config app ~mode ~port ~identity executable flow)) warmed;
      Ok ()))

module Operator = struct
  type transport_error = error
  type error =
    | Invalid_generation | Invalid_roster | Missing_floor | Floor_unconfirmed | Superseded | Unknown_generation
    | No_active_generation | Busy | Closed | Enrollment_mismatch | Transport of transport_error

  type generation = {
    sequence : int64;
    credential_directory : string;
    certificate_sha256 : string;
    client_key_sha256 : string;
  }

  type floor = {directory:string; authority:string; minimum:int64}

  type active = {
    generation : generation;
    config : configuration;
    withdrawn : unit Eio.Promise.t;
    withdraw : unit Eio.Promise.u;
    drained : unit Eio.Promise.t;
    finish : unit Eio.Promise.u;
    mutable admitted : int;
    mutable retired : bool;
  }

  type t = {
    env : Eio_unix.Stdenv.base;
    endpoint : endpoint;
    executable : string;
    mode : string;
    owner_thread : int;
    approved : generation list;
    closing : unit Eio.Promise.t;
    close : unit Eio.Promise.u;
    mutable closed : bool;
    mutable cleanup_failed : bool;
    journal : Retained_floor.t option;
    mutable floor_failed : bool;
    mutable changing : unit Eio.Promise.t option;
    mutable revoked : int64;
    mutable highest : int64;
    mutable current : active option;
    mutable live : active list;
    mutable listener : unit Eio.Promise.t option;
  }

  let peer_scope : t Eio.Fiber.key = Eio.Fiber.create_key ()

  let generation ~sequence ~credential_directory ~certificate_sha256 ~client_key_sha256 =
    if sequence <= 0L || not (canonical_path credential_directory) ||
       not (is_pin certificate_sha256 && is_pin client_key_sha256)
    then Error Invalid_generation
    else Ok {sequence; credential_directory; certificate_sha256; client_key_sha256}

  let valid_roster work_directory approved =
    let distinct projection =
      let values = List.map projection approved in
      List.length (List.sort_uniq compare values) = List.length values in
    approved <> [] && List.compare_length_with approved 16 <= 0 &&
    distinct (fun g -> g.sequence) &&
    distinct (fun g -> g.credential_directory) &&
    distinct (fun g -> g.certificate_sha256) &&
    distinct (fun g -> g.client_key_sha256) &&
    List.for_all (fun g -> g.credential_directory <> work_directory) approved

  let retained_floor ~directory ~authority ~minimum =
    if not (Framework_custody.absolute directory && is_pin authority) || minimum < 0L
    then Error Missing_floor else Ok {directory; authority; minimum}

  let anchor floor ~dns_name ~approved =
    let item g = Printf.sprintf "%Ld %s %s\n"
      g.sequence g.certificate_sha256 g.client_key_sha256 in
    let roster = List.sort (fun a b -> Int64.compare a.sequence b.sequence) approved in
    Framework_custody.sha256 ("dsprout-http-floor-v1\n" ^ floor.authority ^ "\n" ^ dns_name ^
      "\n" ^ String.concat "" (List.map item roster))

  let initial_floor_record floor ~dns_name ~approved =
    if not (canonical_dns dns_name && valid_roster floor.directory approved)
    then Error Invalid_roster
    else Ok (fst (Retained_floor.record (anchor floor ~dns_name ~approved) floor.minimum))

  let manage operator =
    if Thread.id (Thread.self ()) <> operator.owner_thread || operator.closed then Error Closed
    else
      match Eio.Fiber.get peer_scope with
      | Some owner when owner == operator -> Error Busy
      | _ -> Ok ()
      | exception Effect.Unhandled _ -> Error Closed

  let map_transport f =
    Result.map_error (fun error -> Transport error) (transport f)

  let check_transport f = map_transport (fun () -> Ok (f ()))

  let finish_if_drained operator active =
    if active.retired && active.admitted = 0 then (
      operator.live <- List.filter (fun entry -> entry != active) operator.live;
      Eio.Promise.resolve active.finish ())

  let retire operator active =
    if not active.retired then (
      active.retired <- true;
      Eio.Promise.resolve active.withdraw ();
      finish_if_drained operator active)

  let note_cleanup_failure operator =
    if not operator.cleanup_failed then (
      operator.cleanup_failed <- true;
      operator.current <- None;
      List.iter (retire operator) operator.live)

  let available operator =
    if operator.cleanup_failed then Error (Transport Cleanup_failed)
    else if operator.floor_failed then Error Floor_unconfirmed
    else Ok ()

  let drain operator entries =
    Eio.Cancel.protect (fun () -> List.iter (fun active -> Eio.Promise.await active.drained) entries);
    available operator

  let make_active generation config =
    let withdrawn, withdraw = Eio.Promise.create () in
    let drained, finish = Eio.Promise.create () in
    {generation; config; withdrawn; withdraw; drained; finish; admitted=0; retired=false}

  let retain operator through =
    match operator.journal with
    | None -> Ok ()
    | Some _ when operator.floor_failed -> Error Floor_unconfirmed
    | Some journal ->
        match Retained_floor.advance journal through with
        | Ok () -> Ok ()
        | Error _ ->
            operator.floor_failed <- true;
            operator.current <- None;
            let live = operator.live in
            List.iter (retire operator) live;
            drain operator live

  let prepare ~helper ~work_directory ~dns_name ~port ~approved =
    let ( let* ) = Result.bind in
    let* mode = Result.map_error (fun error -> Transport error) (environment ()) in
    let* endpoint = Result.map_error (fun error -> Transport error)
      (endpoint ~helper ~work_directory ~dns_name ~port) in
    if valid_roster work_directory approved then Ok (mode, endpoint) else Error Invalid_roster

  let with_scope env (mode, endpoint) ~revoked ~approved ~journal run =
    let ( let* ) = Result.bind in
    Result.join (check_transport (fun () ->
      with_verified_executable endpoint (fun executable ->
        let closing, close = Eio.Promise.create () in
        let operator = {env; endpoint; executable; mode; approved; closing; close;
          owner_thread=Thread.id (Thread.self ()); closed=false; cleanup_failed=false; changing=None;
          journal; floor_failed=false; revoked; highest=0L; current=None; live=[]; listener=None} in
        let shutdown () =
          operator.closed <- true;
          operator.current <- None;
          Eio.Promise.resolve operator.close ();
          let live = operator.live in
          List.iter (retire operator) live;
          Eio.Cancel.protect (fun () ->
            List.iter (fun active -> Eio.Promise.await active.drained) live;
            Option.iter Eio.Promise.await operator.changing;
            Option.iter Eio.Promise.await operator.listener) in
        let result = Fun.protect (fun () -> run operator) ~finally:shutdown in
        let* () = available operator in
        Ok result)))

  let with_operator env ~helper ~work_directory ~dns_name ~port ~revoked_through ~approved run =
    let ( let* ) = Result.bind in
    let* revoked = match revoked_through with
      | None -> Error Missing_floor
      | Some value when value < 0L -> Error Invalid_generation
      | Some value -> Ok value in
    let* prepared = prepare ~helper ~work_directory ~dns_name ~port ~approved in
    with_scope env prepared ~revoked ~approved ~journal:None run

  let with_retained_operator env ~helper ~work_directory ~dns_name ~port ~floor ~approved run =
    let ( let* ) = Result.bind in
    let* prepared = prepare ~helper ~work_directory ~dns_name ~port ~approved in
    if floor.directory = work_directory || not (valid_roster floor.directory approved)
    then Error Invalid_roster
    else
      let anchor = anchor floor ~dns_name ~approved in
      match Retained_floor.with_open ~directory:floor.directory ~anchor ~minimum:floor.minimum
        (fun journal -> with_scope env prepared ~revoked:journal.through ~approved ~journal:(Some journal) run) with
      | Ok result -> result
      | Error Busy -> Error Busy
      | Error Unavailable -> Error Missing_floor
      | Error Unconfirmed -> Error Floor_unconfirmed

  let superseded operator sequence = sequence <= max operator.revoked operator.highest

  let activate operator ~sequence =
    let ( let* ) = Result.bind in
    let* () = manage operator in
    let* () = available operator in
    if superseded operator sequence then Error Superseded
    else if Option.is_some operator.changing then Error Busy
    else match List.find_opt (fun g -> g.sequence = sequence) operator.approved with
    | None -> Error Unknown_generation
    | Some generation ->
        let completed, complete = Eio.Promise.create () in
        operator.changing <- Some completed;
        Fun.protect ~finally:(fun () ->
          operator.changing <- None;
          Eio.Promise.resolve complete ()) (fun () ->
          let config = {endpoint=operator.endpoint; credentials=generation.credential_directory} in
          let* warmed = check_transport (fun () ->
            Eio.Fiber.first
              (fun () ->
                 require_private_credentials config.credentials;
                 Some (enrollment operator.env config ~mode:operator.mode operator.executable))
              (fun () -> Eio.Promise.await operator.closing; None)) in
          let* identity, client_key = match warmed with None -> Error Closed | Some pins -> Ok pins in
          let* () = manage operator in
          let* () = available operator in
          if superseded operator sequence then Error Superseded
          else if identity <> generation.certificate_sha256 || client_key <> generation.client_key_sha256
          then Error Enrollment_mismatch
          else (
            let active = make_active generation config in
            let old = Option.to_list operator.current in
            let* () = retain operator (Int64.pred sequence) in
            operator.live <- active :: operator.live;
            operator.current <- Some active;
            operator.highest <- sequence;
            List.iter (retire operator) old;
            drain operator old))

  let revoke operator ~through =
    let ( let* ) = Result.bind in
    let* () = manage operator in
    if through < 0L then Error Invalid_generation
    else (
      let* () = retain operator through in
      operator.revoked <- max operator.revoked through;
      let affected entry = entry.generation.sequence <= operator.revoked in
      if Option.exists affected operator.current then operator.current <- None;
      let generations = List.filter affected operator.live in
      List.iter (retire operator) generations;
      drain operator generations)

  let connection operator routes port flow =
    match operator.current with
    | Some active when not operator.closed ->
        (* Capture both the registry and the helper seal from this generation.
           Only an authenticated frame can reach dispatch, under [guard]. *)
        let app = routes active.generation in
        let guard () =
          match operator.current with
          | Some current when current == active && not operator.closed -> ()
          | _ -> raise Retired in
        let close_flow () =
          try Eio.Flow.close flow with error ->
            note_cleanup_failure operator;
            Http_error.propagate error in
        let run () =
          Eio.Fiber.first
            (fun () ->
               Eio.Fiber.with_binding peer_scope operator (fun () ->
                 serve_connection ~guard operator.env active.config app ~mode:operator.mode
                   ~port ~identity:active.generation.certificate_sha256 operator.executable flow))
            (fun () -> Eio.Promise.await active.withdrawn) in
        active.admitted <- active.admitted + 1;
        Fun.protect ~finally:(fun () ->
          Fun.protect close_flow ~finally:(fun () ->
            active.admitted <- active.admitted - 1;
            finish_if_drained operator active))
          (fun () ->
             try run () with
             | (Eio.Cancel.Cancelled _ | Refused _) as error -> raise error
             | error ->
                 let retired = active.retired in
                 note_cleanup_failure operator;
                 if retired then Http_error.propagate error else raise error)
    | _ -> ()

  let serve_using operator routes ~max_connections ~stop ~on_listening =
    let ( let* ) = Result.bind in
    let* () = manage operator in
    let* () = available operator in
    if Option.is_some operator.listener then Error Busy
    else if not (valid_limit max_connections) then Error (Transport Invalid_configuration)
    else if Option.is_none operator.current then Error No_active_generation
    else (
      let done_, finished = Eio.Promise.create () in
      operator.listener <- Some done_;
      Fun.protect ~finally:(fun () -> Eio.Promise.resolve finished ()) (fun () ->
        check_transport (fun () ->
          Eio.Fiber.first
            (fun () -> run_listener operator.env operator.endpoint
                ~max_connections ~stop ~on_listening (connection operator routes))
            (fun () -> Eio.Promise.await operator.closing))))

  let serve operator app = serve_using operator (fun _ -> app)

  let serve_enrolled operator bindings ~max_connections ~stop ~on_listening =
    (* The roster has at most sixteen distinct generations. Compare complete
       records, including both pins, rather than matching sequence numbers. *)
    if List.compare_length_with bindings (List.length operator.approved) <> 0 ||
       not (List.for_all (fun g -> List.mem_assoc g bindings) operator.approved)
    then Error Invalid_roster
    else serve_using operator (fun g -> List.assoc g bindings) ~max_connections ~stop ~on_listening
end
