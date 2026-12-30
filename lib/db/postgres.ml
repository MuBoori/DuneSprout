type runtime
type migration
type database_authority = {socket_directory : string; port : string; database : string}

module Config = struct
  (* Security fixes published through 2026-11; refresh at every release. *)
  let supported_server_version version =
    match version / 10000 with
    | 15 -> version >= 150020 | 16 -> version >= 160016
    | 17 -> version >= 170012 | 18 -> version >= 180007
    | 19 -> version >= 190000 | _ -> false
  type 'role t = {
    uri : Uri.t; authority : database_authority; dedicated_login : string option; runtime : bool; max_connections : int; max_waiting : int;
    checkout_timeout : float; statement_timeout_ms : int; lock_timeout_ms : int;
  }
  let valid_text value = String.length value <= 4096 && not (String.contains value '\000')
  let parse_uri ~runtime value =
    if String.length value > 8192 then invalid_arg "uri";
    let uri = Uri.of_string value in
    if Uri.scheme uri <> Some "postgresql" || Uri.fragment uri <> None then invalid_arg "scheme";
    let allowed = ["host"; "port"; "dbname"; "user"; "password"; "sslmode"; "sslrootcert"] in
    let query = Uri.query uri in
    let keys = List.map fst query in
    if List.length keys <> List.length (List.sort_uniq String.compare keys) then invalid_arg "duplicate";
    List.iter (fun (key, values) -> if not (List.mem key allowed) || List.length values <> 1 then invalid_arg "parameter") query;
    let resolve key authority =
      match List.assoc_opt key query, authority with
      | Some _, Some _ -> invalid_arg "ambiguous"
      | Some [value], None | None, Some value -> Some value
      | None, None -> None
      | _ -> invalid_arg "parameter"
    in
    let path = Uri.path uri in
    let database = if path = "" || path = "/" then None else
      if path.[0] = '/' then Some (Uri.pct_decode (String.sub path 1 (String.length path - 1))) else invalid_arg "database" in
    let host = match Uri.host uri with Some "" -> None | host -> host in
    let fields = ["host", resolve "host" host; "port", resolve "port" (Option.map string_of_int (Uri.port uri));
      "dbname", resolve "dbname" database; "user", resolve "user" (Uri.user uri);
      "password", resolve "password" (Uri.password uri); "sslmode", resolve "sslmode" None;
      "sslrootcert", resolve "sslrootcert" None] in
    List.iter (fun (_, v) -> Option.iter (fun s -> if not (valid_text s) then invalid_arg "value") v) fields;
    let required key = match List.assoc key fields with Some s when s <> "" -> s | _ -> invalid_arg "required" in
    let host = required "host" in
    let database = required "dbname" in
    ignore (required "user");
    if String.contains host ',' then invalid_arg "multihost";
    (* Verified conventional TLS alone cannot enforce the framework's PQ/no-RSA
       contract. Keep local IPC available until the network adapter is qualified. *)
    if host.[0] <> '/' then invalid_arg "post-quantum transport not qualified";
    let port = Option.fold ~none:5432 ~some:int_of_string (List.assoc "port" fields) in
    if port < 1 || port > 65535 then invalid_arg "port";
    let port = string_of_int port in
    let fields = List.filter_map (function
      | "port", _ -> Some ("port", [port])
      | key, value -> Option.map (fun value -> key, [value]) value) fields in
    let uri = Uri.make ~scheme:"framework-postgresql" ~query:(fields @ ["connect_timeout", ["5"]; "notice_processing", ["quiet"];
      "application_name", [if runtime then "framework_runtime" else "framework_migration"]]) () in
    uri, {socket_directory=host; port; database}
  let canonical_directory path =
    match String.split_on_char '/' path with
    | "" :: components -> List.for_all (fun part -> part <> "" && part <> "." && part <> "..") components
    | _ -> false
  let directory_identity config =
    try
      let dir = Unix.lstat config.authority.socket_directory in
      if dir.st_kind = Unix.S_DIR && dir.st_uid = Unix.geteuid () && dir.st_perm land 0o077 = 0
      then Some (dir.st_dev, dir.st_ino) else None
    with Unix.Unix_error _ -> None

  let directory_allowed config = Option.is_some (directory_identity config)

  let pin_socket_directory config =
    Option.map (fun identity () -> directory_identity config = Some identity)
      (directory_identity config)

  let create ~runtime ?(max_connections = 4) ?(max_waiting = 16) ?(checkout_timeout = 2.)
      ?(statement_timeout_ms = 2000) ?(lock_timeout_ms = 1000) ~uri () =
    try
      if max_connections < 1 || max_connections > 64 || max_waiting < 0 || max_waiting > 1024 ||
         not (Float.is_finite checkout_timeout) || checkout_timeout <= 0. || checkout_timeout > 60. ||
         statement_timeout_ms < 1 || statement_timeout_ms > 60000 ||
         lock_timeout_ms < 1 || lock_timeout_ms > statement_timeout_ms then invalid_arg "limits";
      let uri,authority = parse_uri ~runtime uri in
      let config = {uri; authority; dedicated_login = None; runtime; max_connections; max_waiting;
        checkout_timeout; statement_timeout_ms; lock_timeout_ms} in
      if canonical_directory authority.socket_directory && directory_allowed config
      then Ok config else Error Error.Invalid_config
    with Invalid_argument _ | Failure _ -> Error Error.Invalid_config
  let runtime = create ~runtime:true
  let max_connections config = config.max_connections
  let max_waiting config = config.max_waiting

  let partition_runtime ~parts (config : runtime t) =
    if parts < 1 || parts > 4 || parts > config.max_connections then Error Error.Invalid_config
    else
      let split total =
        let each = total / parts and extra = total mod parts in
        fun index -> if index < extra then each + 1 else each
      in
      let connections = split config.max_connections and waiting = split config.max_waiting in
      Ok (List.init parts (fun index ->
        {config with max_connections = connections index; max_waiting = waiting index}))

  let uses_login ~user config = Uri.get_query_param config.uri "user" = Some user
  let local_runtime ~user ~uri () =
    Result.bind (runtime ~uri ()) (fun config ->
      if uses_login ~user config then Ok {config with dedicated_login = Some user}
      else Error Error.Invalid_config)
  let migration ?statement_timeout_ms ?lock_timeout_ms ~uri () =
    create ~runtime:false ?statement_timeout_ms ?lock_timeout_ms ~uri ()
  let local_migration ~uri () = migration ~uri ()
  let lock_timeout_ms config = config.lock_timeout_ms

  let same_database a b = a.authority = b.authority

  let local_runtime_like ~primary ~user ~uri () =
    match local_runtime ~user ~uri () with
    | Ok candidate when same_database primary candidate ->
        Ok {primary with uri=candidate.uri; dedicated_login=candidate.dedicated_login}
    | _ -> Error Error.Invalid_config
end

module T = Caqti.Template.Row_type
module M = Caqti.Template.Row_mult
module R = Caqti.Template.Request
let request params row mult sql = R.create R.Direct (params, row, mult) (fun _ -> Caqti.Template.Query.lit sql)
let command sql = request T.unit T.unit M.zero sql
let begin_query = command "BEGIN"
type isolation = Read_committed | Repeatable_read | Serializable
let begin_read_committed = command "BEGIN ISOLATION LEVEL READ COMMITTED"
let begin_repeatable_read = command "BEGIN ISOLATION LEVEL REPEATABLE READ"
let begin_serializable = command "BEGIN ISOLATION LEVEL SERIALIZABLE"
let commit_query = command "COMMIT"
let rollback_query = command "ROLLBACK"
let server_version_query = request T.unit T.int M.one "SELECT pg_catalog.current_setting('server_version_num')::integer"
(* Caqti query AST, unlike raw syntax, uses zero-based parameter nodes. *)
let configure_query = R.create R.Direct (T.t2 T.int T.int, T.t2 T.string T.string, M.one) (fun _ ->
  let open Caqti.Template.Query in
  concat [lit "SELECT pg_catalog.set_config('statement_timeout', "; param 0;
    lit "::text, false), pg_catalog.set_config('lock_timeout', "; param 1; lit "::text, false)"])
(* PostgreSQL 15's MEMBER check includes SET ROLE reachability. From 16,
   SET follows only memberships with SET enabled. USAGE is still used for
   effective ownership, including ownership inherited by an assumable role. *)
(* Reuse the plan, and execute the proof under current PostgreSQL
   privileges on every checkout. *)
let role_query = R.create R.Static (T.unit, T.t2 T.bool T.string, M.one) (fun _ -> Caqti.Template.Query.lit {|
WITH RECURSIVE login AS (
  SELECT oid, CASE WHEN pg_catalog.current_setting('server_version_num')::integer >= 160000
    THEN 'SET' ELSE 'MEMBER' END AS assume_privilege
  FROM pg_catalog.pg_roles WHERE rolname = SESSION_USER
), membership(oid) AS (
  SELECT m.roleid FROM pg_catalog.pg_auth_members m JOIN login l ON m.member=l.oid
  UNION
  SELECT m.roleid FROM pg_catalog.pg_auth_members m JOIN membership parent ON m.member=parent.oid
), authority(oid, can_assume, can_administer) AS (
  SELECT oid, true, false FROM login
  UNION ALL
  SELECT m.oid, pg_catalog.pg_has_role(l.oid,m.oid,l.assume_privilege),
    pg_catalog.pg_has_role(l.oid,m.oid,'MEMBER WITH ADMIN OPTION')
  FROM membership m CROSS JOIN login l
)
SELECT SESSION_USER <> CURRENT_USER OR EXISTS (
  SELECT FROM authority a JOIN pg_catalog.pg_roles r ON r.oid=a.oid
  WHERE a.can_administer OR (a.can_assume AND (
       r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls
    OR pg_catalog.has_schema_privilege(r.oid, 'public', 'CREATE')
    OR pg_catalog.has_database_privilege(r.oid, pg_catalog.current_database(), 'CREATE')
    OR EXISTS (SELECT FROM pg_catalog.pg_namespace n WHERE n.nspname='framework_internal'
       AND pg_catalog.has_schema_privilege(r.oid, n.oid, 'USAGE,CREATE'))
    OR EXISTS (SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
       WHERE n.nspname='public' AND c.relkind IN ('r','p','v','m','S','f')
       AND pg_catalog.pg_has_role(r.oid, c.relowner, 'USAGE'))))
), SESSION_USER::text
|})

type retry_cause = Serialization_failure | Deadlock_detected

(* Only error frames from the server establish that this transaction was aborted.
   Local timeouts, transport failures and application results carry no such evidence. *)
let retry_cause_of_sqlstate = function
  | "40001" -> Some Serialization_failure
  | "40P01" -> Some Deadlock_detected
  | _ -> None

let confirmed_retry_cause = function
  | `Request_failed (e : Caqti.Error.query_error) | `Response_failed e ->
      (match e.Caqti.Error.msg with
       | Framework_pg_driver.Result_error_msg {sqlstate; _} -> retry_cause_of_sqlstate sqlstate
       | _ -> None)
  | _ -> None

let classify_message ~upsert = function
  | Framework_pg_driver.Result_error_msg {sqlstate; _} ->
      if sqlstate = "57014" || sqlstate = "55P03" then Error.Timeout
      else if upsert && (sqlstate = "42P10" || sqlstate = "55000") then Error.Invalid_config
      else if upsert && sqlstate = "21000" then Error.Conflict
      else if String.starts_with ~prefix:"22" sqlstate then Error.Invalid_data
      else if String.starts_with ~prefix:"23" sqlstate || Option.is_some (retry_cause_of_sqlstate sqlstate) then Error.Conflict
      else Error.Database
  | _ -> Error.Database
let classify_request ~upsert = function
  | `Encode_rejected _ | `Encode_failed _ | `Decode_rejected _ -> Error.Invalid_data
  | `Request_failed (e : Caqti.Error.query_error) | `Response_failed e | `Response_rejected e -> classify_message ~upsert e.Caqti.Error.msg
  | _ -> Error.Database

let classify = classify_request ~upsert:false

type raw = { connection : Caqti_eio.connection; mutable healthy : bool; mutable closed : bool }
(* A lease is registered before admission, so shutdown also reaches queued and
   connecting fibers. Only framework I/O is drained; user callbacks cannot keep
   the executor alive after their lexical scope has returned. *)
type lease = {
  mutable alive : bool; mutable raw : raw option; mutable login : string option;
  mutable pending : (Eio.Cancel.t * unit Eio.Promise.t) option;
  mutable in_transaction : bool; mutable rollback_only : bool;
}
type work_view = { work_open : bool ref; mutable join_open : bool }
type 'role session = {
  page_scope : Query.Adapter.page_scope;
  raw : raw; lease : lease; stdenv : Caqti_eio.stdenv; domain : Domain.id; timeout : float;
  view : work_view option; retry_evidence : retry_cause option ref option;
}
type pool = {
  page_scope : Query.Adapter.page_scope;
  stdenv : Caqti_eio.stdenv; config : runtime Config.t; sw : Eio.Switch.t;
  domain : Domain.id; permits : Eio.Semaphore.t; mutable admitted : int;
  mutable idle : raw list; mutable leases : lease list; mutable alive : bool;
}
let database_authority pool = pool.config.authority
let matches_database_authority pool authority = database_authority pool = authority

let new_lease () = {alive = true; raw = None; login = None; pending = None; in_transaction = false; rollback_only = false}
let close raw =
  if not raw.closed then begin
    raw.closed <- true; raw.healthy <- false;
    let module D = (val raw.connection : Caqti_eio.CONNECTION) in
    D.disconnect ()
  end
let deadline stdenv seconds f =
  try Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds stdenv#mono_clock seconds) f
  with Eio.Time.Timeout -> Error Error.Timeout
exception Scope_revoked
let pending (lease : lease) f =
  if not lease.alive then Error Error.Closed
  else if Option.is_some lease.pending then begin
    if lease.in_transaction then lease.rollback_only <- true;
    Error Error.Concurrent_use
  end else
    let finished, finish = Eio.Promise.create () in
    Fun.protect ~finally:(fun () -> lease.pending <- None; Eio.Promise.resolve finish ()) (fun () ->
      try Eio.Cancel.sub (fun cc -> lease.pending <- Some (cc, finished); f ())
      with Eio.Cancel.Cancelled Scope_revoked -> Error Error.Closed)
(* Called with cancellation masked. Completion belongs to the framework I/O
   call, so draining never waits for the surrounding user callback. *)
let drain_pending (lease : lease) =
  match lease.pending with
  | None -> ()
  | Some (cc, finished) -> Eio.Cancel.cancel cc Scope_revoked; Eio.Promise.await finished
let revoke ~close_all (lease : lease) = Eio.Cancel.protect (fun () ->
  let unfinished = Option.is_some lease.pending || lease.in_transaction in
  lease.alive <- false;
  drain_pending lease;
  if close_all || unfinished then Option.iter close lease.raw;
  unfinished)
let session_open (session : _ session) =
  session.domain = Domain.self () && session.lease.alive && not session.raw.closed &&
  match session.view with
  | None -> true
  | Some view -> !(view.work_open) && view.join_open && session.lease.in_transaction
let execute_checked (session : _ session) f =
  if not (session_open session) then Error Error.Closed
  else pending session.lease (fun () ->
    try
      let result = deadline session.stdenv session.timeout (fun () -> f session.raw.connection) in
      (match result with Error _ -> close session.raw; session.lease.rollback_only <- session.lease.in_transaction | Ok _ -> ());
      result
    with
    | T.Reject _ -> close session.raw; session.lease.rollback_only <- session.lease.in_transaction; Error Error.Invalid_data
    | exn -> close session.raw; session.lease.rollback_only <- session.lease.in_transaction; raise exn)
let record_conflict session cause =
  match session.retry_evidence with
  | Some evidence when session.lease.in_transaction -> evidence := Some cause
  | _ -> ()

let execute_classified classify_error session f = execute_checked session (fun connection ->
  Result.map_error (fun error ->
    let result = classify_error error in
    if result = Error.Conflict then Option.iter (record_conflict session) (confirmed_retry_cause error);
    result) (f connection))
let execute session f = execute_classified classify session f
(* The pinned Caqti connector caches drivers by scheme on first connect. Every
   URI admitted here uses the same statically linked driver. Publish the cache
   initialization before other domains enter the connector. *)
let driver_initialized = Atomic.make false
let first_connection = Eio.Semaphore.make 1
let connect_driver ~sw ~stdenv ~settings uri =
  let dial () = Caqti_eio_unix.connect ~sw ~stdenv ~config:settings uri in
  if Atomic.get driver_initialized then dial () else (
    Eio.Semaphore.acquire first_connection;
    if Atomic.get driver_initialized then (Eio.Semaphore.release first_connection; dial ())
    else Fun.protect ~finally:(fun () -> Eio.Semaphore.release first_connection) (fun () ->
      let result = dial () in
      if Result.is_ok result then Atomic.set driver_initialized true;
      result))

let connect ~sw ~stdenv config =
  if not (Config.directory_allowed config) then Error Error.Invalid_config else
  let settings = Caqti.Connect.Config.(default |> set dynamic_prepare_capacity 64 |> set enable_query_annotations false) in
  match deadline stdenv 5. (fun () -> Result.map_error (fun _ -> Error.Database)
      (connect_driver ~sw ~stdenv ~settings config.Config.uri)) with
  | Error _ as e -> e
  | Ok connection ->
      let raw = {connection; healthy = true; closed = false} in
      let module D = (val connection : Caqti_eio.CONNECTION) in
      let initialize () =
        let ( let* ) = Result.bind in
        let* version = Result.map_error (fun _ -> Error.Database) (D.find server_version_query ()) in
        if not (Config.supported_server_version version) then Error Error.Unsupported_version else
        match D.find configure_query (config.statement_timeout_ms, config.lock_timeout_ms) with
        | Error _ -> Error Error.Database
        | Ok _ ->
            match D.exec (command "SET search_path TO pg_catalog") () with
            | Error _ -> Error Error.Database
            | Ok () -> match D.exec (command "SET idle_in_transaction_session_timeout TO '10s'") () with
              | Error _ -> Error Error.Database
              | Ok () -> if not config.runtime then Ok raw else
              match D.find role_query () with
              | Ok (false, _) -> Ok raw
              | Ok (true, _) -> Error Error.Unsafe_role
              | Error _ -> Error Error.Database
      in
      (match deadline stdenv 5. initialize with
       | Ok _ as result -> result
       | Error _ as result -> close raw; result
       | exception exn -> close raw; raise exn)
let session ~stdenv ~page_scope config lease raw =
  {raw; lease; stdenv; page_scope; domain = Domain.self (); timeout = float config.Config.statement_timeout_ms /. 1000. +. 0.25;
   view = None; retry_evidence = None}
let borrow session f =
  match f session with
  | result ->
      let was_closed = not session.lease.alive in
      let unfinished = revoke ~close_all:false session.lease in
      (match result with
       | Ok _ when was_closed -> Error Error.Closed
       | Ok _ when unfinished -> Error Error.Concurrent_use
       | _ -> result)
  | exception exn -> ignore (revoke ~close_all:true session.lease); raise exn
let with_connection ~stdenv config f = Eio.Switch.run (fun sw ->
  let lease = new_lease () in
  Fun.protect ~finally:(fun () -> ignore (revoke ~close_all:true lease)) (fun () ->
    match pending lease (fun () ->
      match connect ~sw ~stdenv config with
      | Ok raw -> lease.raw <- Some raw; Ok raw
      | Error _ as e -> e) with
    | Error _ as e -> e
    | Ok raw -> borrow (session ~stdenv ~page_scope:(Query.Adapter.page_scope ()) config lease raw) f))
let with_pool ~stdenv config f = Eio.Switch.run (fun sw ->
  let pool = {stdenv; config; sw; domain = Domain.self (); permits = Eio.Semaphore.make config.Config.max_connections;
    admitted = 0; idle = []; leases = []; alive = true; page_scope = Query.Adapter.page_scope ()} in
  Fun.protect ~finally:(fun () -> Eio.Cancel.protect (fun () ->
    pool.alive <- false;
    List.iter (fun lease -> ignore (revoke ~close_all:true lease)) pool.leases;
    List.iter close pool.idle; pool.idle <- [])) (fun () -> f pool))
let use pool f =
  if pool.domain <> Domain.self () || not pool.alive then Error Error.Closed
  else if pool.admitted >= pool.config.max_connections + pool.config.max_waiting then Error Error.Busy
  else begin
    let lease = new_lease () and acquired = ref false in
    pool.leases <- lease :: pool.leases;
    pool.admitted <- pool.admitted + 1;
    Fun.protect ~finally:(fun () -> Eio.Cancel.protect (fun () ->
      ignore (revoke ~close_all:(not pool.alive) lease);
      (match lease.raw with
       | Some raw when pool.alive && raw.healthy && not raw.closed -> pool.idle <- raw :: pool.idle
       | Some raw -> close raw
       | None -> ());
      pool.leases <- List.filter (fun other -> other != lease) pool.leases;
      if !acquired then Eio.Semaphore.release pool.permits;
      pool.admitted <- pool.admitted - 1)) (fun () ->
      match pending lease (fun () -> deadline pool.stdenv pool.config.checkout_timeout (fun () ->
        Eio.Semaphore.acquire pool.permits; acquired := true; Ok ())) with
      | Error _ as e -> e
      | Ok () ->
          let connection = pending lease (fun () ->
            let result = match pool.idle with
              | [] -> connect ~sw:pool.sw ~stdenv:pool.stdenv pool.config
              | raw :: rest ->
                  pool.idle <- rest;
                  if Config.directory_allowed pool.config then Ok raw
                  else (close raw; Error Error.Invalid_config) in
            match result with Ok raw -> lease.raw <- Some raw; Ok raw | Error _ as e -> e) in
          match connection with
          | Error _ as e -> e
          | Ok raw ->
              let session = session ~stdenv:pool.stdenv ~page_scope:pool.page_scope pool.config lease raw in
              (* An idle backend may have acquired unsafe grants since its last use. *)
              match execute session (fun connection ->
                let module D = (val connection : Caqti_eio.CONNECTION) in D.find role_query ()) with
              | Error _ as e -> e
              | Ok (true, _) -> close raw; Error Error.Unsafe_role
              | Ok (false, login) ->
                  lease.login <- Option.some login;
                  borrow session f)
  end
module Domain_pools = struct
  type slot = {config : runtime Config.t; claimed : bool Atomic.t}

  let prepare ~stdenv (config : runtime Config.t) =
    if config.max_connections < 2 then Error Error.Invalid_config else
    Result.map (fun () ->
      let slot connections waiting =
        {config = {config with max_connections = connections; max_waiting = waiting};
         claimed = Atomic.make false} in
      let connections = config.max_connections / 2 and waiting = config.max_waiting / 2 in
      (slot (config.max_connections - connections) (config.max_waiting - waiting),
       slot connections waiting))
      (with_connection ~stdenv config (fun _ -> Ok ()))

  let with_pool ~stdenv slot f =
    if not (Atomic.compare_and_set slot.claimed false true) then Error Error.Closed else
    with_pool ~stdenv slot.config (fun pool ->
      Result.bind (use pool (fun _ -> Ok ())) (fun () -> f pool))
end

let control session query = execute_checked session (fun connection ->
  let module D = (val connection : Caqti_eio.CONNECTION) in
  Result.map_error classify (D.exec query ()))
let commit session =
  let classify_commit error = match confirmed_retry_cause error with
    | Some cause -> record_conflict session cause; Error.Conflict
    | None -> Error.Commit_unknown in
  execute_checked session (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in
    Result.map_error classify_commit (D.exec commit_query ()))

(* Contexts can be inherited by child fibers that outlive their caller. Keep only
   a liveness flag, so an expired scope does not retain a session or forbid new work. *)
let transaction_scopes : bool Atomic.t list Eio.Fiber.key = Eio.Fiber.create_key ()
let live_transactions () =
  List.filter Atomic.get (Option.value ~default:[] (Eio.Fiber.get transaction_scopes))
let with_transaction_scope f =
  let active = Atomic.make true in
  Fun.protect ~finally:(fun () -> Atomic.set active false) (fun () ->
    Eio.Fiber.with_binding transaction_scopes (active :: live_transactions ()) f)

let run_transaction begin_statement (session : _ session) f =
  if not (session_open session) then Error Error.Closed else
  if session.lease.in_transaction then Error Error.Nested_transaction else
  with_transaction_scope (fun () ->
    match control session begin_statement with
    | Error _ as e -> e
    | Ok () ->
      session.lease.in_transaction <- true; session.lease.rollback_only <- false;
      let rollback () = Eio.Cancel.protect (fun () ->
        ignore (control session rollback_query); session.lease.in_transaction <- false) in
      match f () with
      | Error _ as e -> rollback (); e
      | Ok _ when not session.lease.alive -> rollback (); Error Error.Closed
      | Ok _ when session.lease.rollback_only -> rollback (); Error Error.Rollback_only
      | Ok value ->
          (* A cancelled COMMIT is also uncertain; propagate cancellation, discard. *)
          (match commit session with
           | Ok () -> session.lease.in_transaction <- false; Ok value
           | Error cause ->
               session.lease.in_transaction <- false;
               session.raw.healthy <- false;
               (* Local deadline or scope failure may also interrupt the acknowledgment. *)
               Error (if cause = Error.Conflict then Error.Conflict else Error.Commit_unknown)
           | exception exn -> session.lease.in_transaction <- false; session.raw.healthy <- false; raise exn)
      | exception exn -> rollback (); raise exn)
let transaction session f = run_transaction begin_query session f
let transaction_at isolation session f =
  let statement = match isolation with
    | Read_committed -> begin_read_committed
    | Repeatable_read -> begin_repeatable_read
    | Serializable -> begin_serializable in
  run_transaction statement session f
module Retry = struct
  type cause = retry_cause = Serialization_failure | Deadlock_detected
  type error = Failed of Error.t | Exhausted of {cause : cause; attempts : int}

  let run ~pool ~isolation ~max_attempts callback =
    if max_attempts < 1 || max_attempts > 3 then Error (Failed Error.Invalid_config)
    else if pool.domain <> Domain.self () || not pool.alive then Error (Failed Error.Closed)
    else if live_transactions () <> [] then Error (Failed Error.Nested_transaction)
    else
      let rec attempt number =
        let evidence = ref None in
        let result = use pool (fun session ->
          let session = {session with retry_evidence = Some evidence} in
          transaction_at isolation session (fun () -> callback session)) in
        match result, !evidence with
        | Ok value, _ -> Ok value
        | Error Error.Conflict, Some cause ->
            if number = max_attempts then Error (Exhausted {cause; attempts = number})
            else (Eio.Fiber.yield (); attempt (number + 1))
        | Error error, _ -> Error (Failed error) in
      attempt 1
end

module Recent_password_adapter = struct
  let check = request T.unit T.bool M.one {|
    SELECT EXISTS (
      SELECT FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='public' AND c.relname='fw_recent_password'
        AND c.relkind='r' AND c.relpersistence='p'
        AND SESSION_USER='framework_account_recent' AND CURRENT_USER=SESSION_USER
        AND pg_catalog.has_schema_privilege(current_user,n.oid,'USAGE')
        AND pg_catalog.has_table_privilege(current_user,c.oid,'SELECT')
        AND pg_catalog.has_table_privilege(current_user,c.oid,'INSERT')
        AND NOT pg_catalog.has_table_privilege(current_user,c.oid,'DELETE,TRUNCATE')
        AND NOT pg_catalog.has_column_privilege(current_user,c.oid,'session_id','UPDATE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,'purpose','UPDATE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,'generation','UPDATE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,'credential_revision','UPDATE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,'confirmed_ms','UPDATE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,'expires_ms','UPDATE'))|}

  let can_attest (session : runtime session) =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.find check ())
end

module Audit_adapter = struct
  (* Fixed text: the audit relations, the expected login and the exact
     privilege set. Relations in every non-system schema other than the two
     audit tables must grant this login nothing. The login must exist, be
     able to log in and hold none of the role attributes the runtime checkout
     refuses (SUPERUSER, CREATEDB, CREATEROLE, REPLICATION, BYPASSRLS), nor
     CREATE on the current database: the checkout already refuses them on the
     login's own session, and these terms carry the same refusal into the
     check of the writer by name from a migration transaction. TEMPORARY on
     the database is not refused, as at checkout: temporary relations are
     session-local and outside every checked schema. The login must be a
     member of no role (privileges reachable by SET ROLE escape the has_*_privilege
     functions for a NOINHERIT login or an INHERIT FALSE grant, and predefined
     roles carry server-side capabilities), must not be able to execute a
     SECURITY DEFINER function outside pg_catalog and information_schema, and
     must neither hold CREATE on nor own any schema outside pg_catalog,
     information_schema and the pg_toast/pg_temp schemas. Ownership is checked
     separately because an owner may have revoked its own CREATE and can grant
     it back. Outside relations, the login must own no large object, no large
     object may grant it or PUBLIC any privilege, lo_compat_privileges must be
     off, and it must hold USAGE on no foreign-data wrapper or foreign server.
     Privileges in other databases are not checked. *)
  let audit_relations = {|
    WITH rel AS (
      SELECT c.oid, n.nspname, c.relname, c.relkind
      FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname NOT IN ('pg_catalog','information_schema')
        AND n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp\_%'
        AND c.relkind IN ('r','p','v','m','f','S')
    ), audit AS (
      SELECT (SELECT oid FROM rel WHERE nspname='public' AND relname='fw_audit_entry' AND relkind='r') AS entry,
             (SELECT oid FROM rel WHERE nspname='public' AND relname='fw_audit_head' AND relkind='r') AS head,
             (SELECT oid FROM rel WHERE nspname='public' AND relname='fw_operator_grant_use' AND relkind='r')
               AS uses
    )|}
  (* The use table of audit store v2 is excluded with IS DISTINCT FROM, never
     NOT IN, so a v1 store (no use table, a NULL oid) still checks every
     other relation. *)
  let nothing_else = {|
      AND NOT EXISTS (SELECT FROM rel r WHERE r.oid NOT IN (a.entry, a.head)
        AND r.oid IS DISTINCT FROM a.uses AND CASE WHEN r.relkind='S'
        THEN pg_catalog.has_sequence_privilege(current_user, r.oid, 'USAGE,SELECT,UPDATE')
        ELSE pg_catalog.has_table_privilege(current_user, r.oid,
               'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
          OR pg_catalog.has_any_column_privilege(current_user, r.oid, 'SELECT,INSERT,UPDATE,REFERENCES') END)
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.entry,
        'SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION,REFERENCES WITH GRANT OPTION')
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.head,
        'SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION,REFERENCES WITH GRANT OPTION')
      AND NOT pg_catalog.has_table_privilege(current_user, a.entry,
        'DELETE WITH GRANT OPTION,TRUNCATE WITH GRANT OPTION,TRIGGER WITH GRANT OPTION')
      AND NOT pg_catalog.has_table_privilege(current_user, a.head,
        'DELETE WITH GRANT OPTION,TRUNCATE WITH GRANT OPTION,TRIGGER WITH GRANT OPTION')
      AND (a.uses IS NULL OR (NOT pg_catalog.has_any_column_privilege(current_user, a.uses,
        'SELECT WITH GRANT OPTION,INSERT WITH GRANT OPTION,UPDATE WITH GRANT OPTION,REFERENCES WITH GRANT OPTION')
        AND NOT pg_catalog.has_table_privilege(current_user, a.uses,
          'DELETE WITH GRANT OPTION,TRUNCATE WITH GRANT OPTION,TRIGGER WITH GRANT OPTION'))), false)
    FROM audit a|}
  let identity_core login = Printf.sprintf {|
    SELECT COALESCE(SESSION_USER='%s' AND CURRENT_USER=SESSION_USER
      AND EXISTS (SELECT FROM pg_catalog.pg_roles r WHERE r.rolname=SESSION_USER AND r.rolcanlogin
        AND NOT (r.rolsuper OR r.rolcreatedb OR r.rolcreaterole OR r.rolreplication OR r.rolbypassrls))
      AND NOT pg_catalog.has_database_privilege(SESSION_USER, pg_catalog.current_database(), 'CREATE')
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_auth_members m JOIN pg_catalog.pg_roles r ON r.oid=m.member
        WHERE r.rolname=SESSION_USER)
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace pn ON pn.oid=p.pronamespace
        WHERE p.prosecdef AND pn.nspname NOT IN ('pg_catalog','information_schema')
          AND pg_catalog.has_function_privilege(SESSION_USER, p.oid, 'EXECUTE'))
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_namespace n
        WHERE n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg\_toast%%'
          AND n.nspname NOT LIKE 'pg\_temp\_%%'
          AND (pg_catalog.has_schema_privilege(SESSION_USER, n.oid, 'CREATE')
               OR pg_catalog.pg_has_role(SESSION_USER, n.nspowner, 'MEMBER')))
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_largeobject_metadata l
        WHERE l.lomowner = (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname=SESSION_USER)
           OR EXISTS (SELECT FROM pg_catalog.aclexplode(l.lomacl) x WHERE x.grantee = 0
             OR x.grantee = (SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname=SESSION_USER)))
      AND pg_catalog.current_setting('lo_compat_privileges') = 'off'
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_foreign_data_wrapper w
        WHERE pg_catalog.has_foreign_data_wrapper_privilege(SESSION_USER, w.oid, 'USAGE'))
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_foreign_server s
        WHERE pg_catalog.has_server_privilege(SESSION_USER, s.oid, 'USAGE'))|} login
  let identity login = identity_core login ^ {|
      AND a.entry IS NOT NULL AND a.head IS NOT NULL
      AND pg_catalog.has_schema_privilege(current_user, 'public', 'USAGE')|}
  (* The writer's privileges split in two: those it must hold
     ([writer_required]) and the bound nothing may exceed ([writer_bounds]).
     The exact check is both. *)
  let writer_required = {|
      AND pg_catalog.has_table_privilege(current_user, a.entry, 'INSERT')
      AND (SELECT pg_catalog.count(*) FROM pg_catalog.pg_attribute t WHERE t.attrelid=a.entry AND t.attnum > 0
        AND NOT t.attisdropped AND t.attname IN ('position','phase','trace','message_version','grant')
        AND pg_catalog.has_column_privilege(current_user, a.entry, t.attnum, 'SELECT')) = 5
      AND pg_catalog.has_table_privilege(current_user, a.head, 'SELECT')
      AND pg_catalog.has_column_privilege(current_user, a.head, 'position', 'UPDATE')
      AND pg_catalog.has_column_privilege(current_user, a.head, 'last_signature', 'UPDATE')
      AND pg_catalog.has_column_privilege(current_user, a.head, 'last_time_ms', 'UPDATE')
      AND pg_catalog.has_table_privilege(current_user, a.uses, 'INSERT')
      AND pg_catalog.has_column_privilege(current_user, a.uses, 'grant', 'SELECT')
      AND pg_catalog.has_column_privilege(current_user, a.uses, 'position', 'SELECT')|}
  let writer_bounds = {|
      AND NOT pg_catalog.has_table_privilege(current_user, a.entry, 'SELECT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.entry, 'UPDATE,REFERENCES')
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_attribute t WHERE t.attrelid=a.entry AND t.attnum > 0
        AND NOT t.attisdropped AND t.attname NOT IN ('position','phase','trace','message_version','grant')
        AND pg_catalog.has_column_privilege(current_user, a.entry, t.attnum, 'SELECT'))
      AND NOT pg_catalog.has_table_privilege(current_user, a.head, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.head, 'INSERT,REFERENCES')
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_attribute t WHERE t.attrelid=a.head AND t.attnum > 0
        AND NOT t.attisdropped AND t.attname NOT IN ('position','last_signature','last_time_ms')
        AND pg_catalog.has_column_privilege(current_user, a.head, t.attnum, 'UPDATE'))
      AND a.uses IS NOT NULL
      AND NOT pg_catalog.has_table_privilege(current_user, a.uses, 'SELECT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.uses, 'UPDATE,REFERENCES')
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_attribute t WHERE t.attrelid=a.uses AND t.attnum > 0
        AND NOT t.attisdropped AND t.attname NOT IN ('grant','position')
        AND pg_catalog.has_column_privilege(current_user, a.uses, t.attnum, 'SELECT'))|}
  let writer_text = audit_relations ^ identity "framework_audit_writer" ^ writer_required ^ writer_bounds ^ nothing_else
  let writer_check = request T.unit T.bool M.one writer_text
  let writer_bounded_text = audit_relations ^ identity "framework_audit_writer" ^ writer_bounds ^ nothing_else
  let writer_bounded_check = request T.unit T.bool M.one writer_bounded_text
  (* The same bound, evaluated for the writer role by name from another
     login's transaction: the session identity terms name the writer, and
     the CURRENT_USER = SESSION_USER term (true on the writer's own
     session) is dropped. Every other privilege, membership, function,
     schema, large-object and foreign-data term is unchanged. *)
  let named_writer text =
    let replace ~sub ~by text =
      let n = String.length sub in
      let b = Buffer.create (String.length text) in
      let rec go i =
        if i > String.length text - n then Buffer.add_string b (String.sub text i (String.length text - i))
        else if String.sub text i n = sub then (Buffer.add_string b by; go (i + n))
        else (Buffer.add_char b text.[i]; go (i + 1)) in
      go 0; Buffer.contents b in
    let writer = "'framework_audit_writer'" in
    text |> replace ~sub:"AND CURRENT_USER=SESSION_USER" ~by:""
    |> replace ~sub:"SESSION_USER" ~by:writer |> replace ~sub:"current_user" ~by:writer
  let writer_bounded_named_check = request T.unit T.bool M.one (named_writer writer_bounded_text)
  let reader_check = request T.unit T.bool M.one (audit_relations ^ identity "framework_audit_reader" ^ {|
      AND pg_catalog.has_table_privilege(current_user, a.entry, 'SELECT')
      AND pg_catalog.has_table_privilege(current_user, a.head, 'SELECT')
      AND NOT pg_catalog.has_table_privilege(current_user, a.entry, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT pg_catalog.has_table_privilege(current_user, a.head, 'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.entry, 'INSERT,UPDATE,REFERENCES')
      AND NOT pg_catalog.has_any_column_privilege(current_user, a.head, 'INSERT,UPDATE,REFERENCES')
      AND (a.uses IS NULL OR (pg_catalog.has_table_privilege(current_user, a.uses, 'SELECT')
        AND NOT pg_catalog.has_table_privilege(current_user, a.uses,
          'INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
        AND NOT pg_catalog.has_any_column_privilege(current_user, a.uses, 'INSERT,UPDATE,REFERENCES')))|}
    ^ nothing_else)
  (* Before installation: the same identity checks and no privilege at all on
     any relation in a non-system schema other than the audit tables, which
     the installation refuses separately when they already exist. *)
  let unbound login = request T.unit T.bool M.one (audit_relations ^ identity_core login ^ {|
      AND NOT EXISTS (SELECT FROM rel r WHERE r.oid IS DISTINCT FROM a.entry AND r.oid IS DISTINCT FROM a.head
        AND r.oid IS DISTINCT FROM a.uses AND CASE WHEN r.relkind='S'
        THEN pg_catalog.has_sequence_privilege(current_user, r.oid, 'USAGE,SELECT,UPDATE')
        ELSE pg_catalog.has_table_privilege(current_user, r.oid,
               'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
          OR pg_catalog.has_any_column_privilege(current_user, r.oid, 'SELECT,INSERT,UPDATE,REFERENCES') END), false)
    FROM audit a|})
  let check query (session : _ session) =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.find query ())
  let writer_exact = check writer_check
  let writer_bounded = check writer_bounded_check
  let writer_bounded_named (session : migration session) = check writer_bounded_named_check session
  let reader_exact = check reader_check
  let writer_unbound = check (unbound "framework_audit_writer")
  let reader_unbound = check (unbound "framework_audit_reader")
  let store_absent = check (request T.unit T.bool M.one
    "SELECT pg_catalog.to_regclass('public.fw_audit_entry') IS NULL AND pg_catalog.to_regclass('public.fw_audit_head') IS NULL")
  (* A store installed before add_operator_grants: the entry table exists
     and the use table does not. Read from the catalog, which needs no
     privilege on the store. *)
  let store_v1_query = request T.unit T.bool M.one {|
    SELECT EXISTS (SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relname='fw_audit_entry' AND c.relkind='r')
      AND NOT EXISTS (SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        WHERE n.nspname='public' AND c.relname='fw_operator_grant_use')|}
  let store_v1 session = check store_v1_query session
  let clock_query = request T.unit T.int64 M.one
    "SELECT pg_catalog.floor(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000)::bigint"
  let clock_ms (session : migration session) = check clock_query session
  (* The fixed grants of config/postgresql/audit-grants.sql. *)
  let grants = List.map (fun sql -> request T.unit T.unit M.zero sql) [
    "GRANT USAGE ON SCHEMA public TO framework_audit_writer, framework_audit_reader";
    "GRANT INSERT, SELECT (position, phase, trace, message_version, \"grant\") ON public.fw_audit_entry TO framework_audit_writer";
    "GRANT SELECT, UPDATE (position, last_signature, last_time_ms) ON public.fw_audit_head TO framework_audit_writer";
    "GRANT SELECT ON public.fw_audit_entry, public.fw_audit_head TO framework_audit_reader";
    "GRANT INSERT, SELECT (\"grant\", position) ON public.fw_operator_grant_use TO framework_audit_writer";
    "GRANT SELECT ON public.fw_operator_grant_use TO framework_audit_reader"]
  let grant_store (session : migration session) =
    List.fold_left (fun acc query -> Result.bind acc (fun () ->
      execute session (fun connection ->
        let module D = (val connection : Caqti_eio.CONNECTION) in D.exec query ()))) (Ok ()) grants
end

module Monitor_adapter = struct
  (* Fixed text: the monitored relations, the expected login and the exact
     column grants. The identity, membership, SECURITY DEFINER and schema
     checks are the audit logins' (Audit_adapter.identity_core). Every
     relation in a non-system schema must grant the login nothing at table
     level, no sequence privilege, no INSERT, UPDATE or REFERENCES column
     privilege and no grant option, and SELECT on exactly these columns:
     fw_jobs (state, next_ms), and once the audit store exists fw_audit_head
     (position, capacity) and fw_audit_entry (position, phase, trace). The
     identity core also refuses large-object and foreign-data privileges.
     Privileges in other databases are not checked. *)
  let exact_check = request T.unit (T.t2 T.bool T.bool) M.one ({|
    WITH rel AS (
      SELECT c.oid, n.nspname, c.relname, c.relkind
      FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname NOT IN ('pg_catalog','information_schema')
        AND n.nspname NOT LIKE 'pg\_toast%' AND n.nspname NOT LIKE 'pg\_temp\_%'
        AND c.relkind IN ('r','p','v','m','f','S')
    ), fixed AS (
      SELECT (SELECT oid FROM rel WHERE nspname='public' AND relname='fw_jobs' AND relkind='r') AS jobs,
             (SELECT oid FROM rel WHERE nspname='public' AND relname='fw_audit_entry' AND relkind='r') AS entry,
             (SELECT oid FROM rel WHERE nspname='public' AND relname='fw_audit_head' AND relkind='r') AS head
    ), allowed(relname, attname) AS (
      VALUES ('fw_jobs','state'), ('fw_jobs','next_ms'), ('fw_audit_head','position'),
             ('fw_audit_head','capacity'), ('fw_audit_entry','position'), ('fw_audit_entry','phase'),
             ('fw_audit_entry','trace')
    ) SELECT q.exact, q.audit FROM (|} ^ Audit_adapter.identity_core "framework_monitor" ^ {|
      AND f.jobs IS NOT NULL AND (f.entry IS NULL) = (f.head IS NULL)
      AND pg_catalog.has_schema_privilege(current_user, 'public', 'USAGE')
      AND NOT EXISTS (SELECT FROM rel r WHERE CASE WHEN r.relkind='S'
        THEN pg_catalog.has_sequence_privilege(current_user, r.oid, 'USAGE,SELECT,UPDATE')
        ELSE pg_catalog.has_table_privilege(current_user, r.oid,
               'SELECT,INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER') END)
      AND NOT EXISTS (SELECT FROM rel r JOIN pg_catalog.pg_attribute a ON a.attrelid=r.oid
        WHERE r.relkind <> 'S' AND a.attnum > 0 AND NOT a.attisdropped
          AND (pg_catalog.has_column_privilege(current_user, r.oid, a.attnum, 'INSERT,UPDATE,REFERENCES')
            OR pg_catalog.has_column_privilege(current_user, r.oid, a.attnum, 'SELECT WITH GRANT OPTION')
            OR pg_catalog.has_column_privilege(current_user, r.oid, a.attnum, 'SELECT') <>
               (r.nspname='public' AND EXISTS (SELECT FROM allowed w
                  WHERE w.relname=r.relname::text AND w.attname=a.attname::text)))), false) AS exact,
      f.head IS NOT NULL AS audit
    FROM fixed f) q|})

  (* One database time for the whole snapshot. Phases are the persisted
     lifecycle codes: 0 waiting, 1 leased (expired once next_ms is reached),
     3 rejected or exhausted, 4 quarantined. *)
  let queue_query = request T.unit
    (T.t6 T.int64 T.int64 T.int64 T.int64 T.int64 (T.option T.int64)) M.one {|
    WITH clock AS (
      SELECT pg_catalog.floor(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000)::bigint AS ms)
    SELECT k.ms,
      pg_catalog.count(*) FILTER (WHERE j.state = 0),
      pg_catalog.count(*) FILTER (WHERE j.state = 1 AND j.next_ms > k.ms),
      pg_catalog.count(*) FILTER (WHERE j.state = 1 AND j.next_ms <= k.ms),
      pg_catalog.count(*) FILTER (WHERE j.state IN (3, 4)),
      k.ms - pg_catalog.min(j.next_ms) FILTER (WHERE j.state = 0 AND j.next_ms <= k.ms)
    FROM clock k LEFT JOIN public.fw_jobs j ON true GROUP BY k.ms|}

  (* An intent is resolved by a later outcome with the same trace: every
     entry of one invocation carries its trace. *)
  let audit_query = request T.unit (T.t3 T.int64 T.int64 T.int64) M.one {|
    SELECT h.position, h.capacity,
      (SELECT pg_catalog.count(*) FROM public.fw_audit_entry i WHERE i.phase = 'intent'
         AND NOT EXISTS (SELECT FROM public.fw_audit_entry o
           WHERE o.phase = 'outcome' AND o.trace = i.trace AND o.position > i.position))
    FROM public.fw_audit_head h|}

  type queue = {waiting : int64; leased : int64; expired_leases : int64; failed : int64;
                oldest_waiting_ms : int64 option}
  type audit = {head_position : int64; capacity : int64; remaining : int64; unresolved_intents : int64}
  type status = {database_time_ms : int64; queue : queue; audit : audit option}

  let find query (session : runtime session) =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.find query ())

  let begin_snapshot = command "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"

  let status (session : runtime session) =
    run_transaction begin_snapshot session (fun () ->
      match find exact_check session with
      | Error _ as e -> e
      | Ok (false, _) -> Error Error.Unsafe_role
      | Ok (true, installed) ->
          match find queue_query session with
          | Error _ as e -> e
          | Ok (database_time_ms, waiting, leased, expired_leases, failed, oldest_waiting_ms) ->
              let queue = {waiting; leased; expired_leases; failed; oldest_waiting_ms} in
              if not installed then Ok {database_time_ms; queue; audit = None} else
              match find audit_query session with
              | Error _ as e -> e
              | Ok (head_position, capacity, unresolved_intents) ->
                  if head_position < 0L || capacity < 1L || capacity > 1048576L || head_position > capacity
                  then Error Error.Invalid_data
                  else Ok {database_time_ms; queue; audit = Some {head_position; capacity;
                    remaining = Int64.sub capacity head_position; unresolved_intents}})
end

module Catalog = struct
  type column = {name:string; type_schema:string; type_name:string; column_not_null:bool}

  let visible_member = R.create R.Direct
    (T.(t2 string (option string)), T.bool, M.one) (fun _ ->
      let open Caqti.Template.Query in
      concat [lit {|SELECT EXISTS (
        SELECT FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
        WHERE n.nspname='public' AND c.relkind IN ('r','p') AND c.relname::pg_catalog.text COLLATE pg_catalog."C"=|}; param 0;
        lit " AND ("; param 1; lit {|::pg_catalog.text IS NULL OR a.attname::pg_catalog.text COLLATE pg_catalog."C"=|}; param 1;
        lit {|) AND a.attnum>0 AND NOT a.attisdropped
        AND pg_catalog.has_schema_privilege(current_user,n.oid,'USAGE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,a.attnum,'SELECT'))|}])

  let has_member session table column =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.find visible_member (Identifier.name table, Option.map Identifier.name column))

  let has_table session table = has_member session table None
  let has_column session table column = has_member session table (Some column)

  let visible_set = R.create R.Direct (T.(t3 string string int), T.bool, M.one) (fun _ ->
    let open Caqti.Template.Query in
    concat [lit "SELECT pg_catalog.count(*) = "; param 2; lit {| FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
      JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
      WHERE n.nspname='public' AND c.relkind IN ('r','p') AND c.relname::pg_catalog.text COLLATE pg_catalog."C"=|}; param 0;
      lit {| AND a.attname::pg_catalog.text COLLATE pg_catalog."C" = ANY(pg_catalog.string_to_array(|}; param 1;
      lit {|, ',')) AND a.attnum>0 AND NOT a.attisdropped
      AND pg_catalog.has_schema_privilege(current_user,n.oid,'USAGE')
      AND pg_catalog.has_column_privilege(current_user,c.oid,a.attnum,'SELECT')|}])

  let has_columns session table columns =
    if not (session_open session) then Error Error.Closed else
    match columns with
    | [] -> has_table session table
    | [column] -> has_column session table column
    | _ when List.compare_length_with columns 1600 > 0 -> Error Error.Invalid_data
    | _ ->
        (* Identifier.make excludes commas. The entire set is one bound value. *)
        let names = List.map Identifier.name columns |> List.sort_uniq String.compare in
        execute session (fun connection ->
          let module D = (val connection : Caqti_eio.CONNECTION) in
          D.find visible_set (Identifier.name table, String.concat "," names, List.length names))

  let column_request ~paged = R.create R.Direct
    (T.(t2 string string), T.t4 T.string T.string T.string T.bool, M.zero_or_more) (fun _ ->
      let open Caqti.Template.Query in
      concat [lit {|SELECT a.attname::text,tn.nspname::text,t.typname::text,a.attnotnull
        FROM pg_catalog.pg_class c
        JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
        JOIN pg_catalog.pg_attribute a ON a.attrelid=c.oid
        JOIN pg_catalog.pg_type t ON t.oid=a.atttypid
        JOIN pg_catalog.pg_namespace tn ON tn.oid=t.typnamespace
        WHERE n.nspname='public' AND c.relkind IN ('r','p') AND c.relname::pg_catalog.text COLLATE pg_catalog."C"=|};
        param 0; lit {| AND a.attname::pg_catalog.text COLLATE pg_catalog."C" > |}; param 1;
        lit {| AND a.attnum>0 AND NOT a.attisdropped
        AND pg_catalog.has_schema_privilege(current_user,n.oid,'USAGE')
        AND pg_catalog.has_column_privilege(current_user,c.oid,a.attnum,'SELECT') |}; lit (if paged then
          {|ORDER BY a.attname::pg_catalog.text COLLATE pg_catalog."C" LIMIT 65|}
        else "ORDER BY a.attnum LIMIT 257")])

  let visible_columns = column_request ~paged:false
  let paged_columns = column_request ~paged:true

  let index_source =
    let open Caqti.Template.Query in
    concat [lit {| FROM pg_catalog.pg_class tbl
      JOIN pg_catalog.pg_namespace n ON n.oid=tbl.relnamespace
      JOIN pg_catalog.pg_index i ON i.indrelid=tbl.oid
      JOIN pg_catalog.pg_class idx ON idx.oid=i.indexrelid AND idx.relnamespace=n.oid
      WHERE n.nspname::pg_catalog.text COLLATE pg_catalog."C"='public'
        AND tbl.relkind IN ('r','p') AND idx.relkind IN ('i','I')
        AND tbl.relname::pg_catalog.text COLLATE pg_catalog."C"=|}; param 0;
      lit {| AND i.indisvalid AND i.indisready AND i.indislive
        AND pg_catalog.has_schema_privilege(current_user,n.oid,'USAGE')
        AND CASE WHEN i.indexprs IS NOT NULL OR i.indpred IS NOT NULL
          THEN pg_catalog.has_table_privilege(current_user,tbl.oid,'SELECT')
          ELSE i.indnatts>0 AND NOT EXISTS (
            SELECT FROM pg_catalog.unnest(i.indkey) key(attnum)
            WHERE NOT EXISTS (
              SELECT FROM pg_catalog.pg_attribute a
              WHERE a.attrelid=tbl.oid AND a.attnum=key.attnum
                AND a.attnum>0 AND NOT a.attisdropped
                AND pg_catalog.has_column_privilege(current_user,tbl.oid,a.attnum,'SELECT')))
        END|}]

  let visible_index = R.create R.Direct (T.(t2 string string), T.bool, M.one) (fun _ ->
    let open Caqti.Template.Query in
    concat [lit "SELECT EXISTS (SELECT"; index_source;
            lit {| AND idx.relname::pg_catalog.text COLLATE pg_catalog."C"=|}; param 1; lit ")"])

  let paged_indexes = R.create R.Direct
    (T.(t2 string string), T.(t3 string bool bool), M.zero_or_more) (fun _ ->
      let open Caqti.Template.Query in
      concat [lit "SELECT idx.relname::pg_catalog.text, i.indisunique, i.indisprimary"; index_source;
              lit {| AND idx.relname::pg_catalog.text COLLATE pg_catalog."C" > |}; param 1;
              lit {| ORDER BY idx.relname::pg_catalog.text COLLATE pg_catalog."C" LIMIT 65|}])

  let has_index session table index =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.find visible_index (Identifier.name table, Identifier.name index))

  type table_page = {tables:Identifier.t list; next_after:Identifier.t option}

  let visible_tables = R.create R.Direct (T.string, T.string, M.zero_or_more) (fun _ ->
    let open Caqti.Template.Query in
    concat [lit {|SELECT c.relname::text FROM pg_catalog.pg_class c
      JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
      WHERE n.nspname='public' AND c.relkind IN ('r','p')
        AND pg_catalog.octet_length(c.relname::text) <= 63
        AND c.relname::text COLLATE pg_catalog."C" ~ '^[a-z_][a-z0-9_]*$'
        AND c.relname::text COLLATE pg_catalog."C" > |}; param 0;
      lit {| AND pg_catalog.has_schema_privilege(current_user,n.oid,'USAGE')
        AND EXISTS (SELECT 1 FROM pg_catalog.pg_attribute a
          WHERE a.attrelid=c.oid AND a.attnum>0 AND NOT a.attisdropped
            AND pg_catalog.has_column_privilege(current_user,c.oid,a.attnum,'SELECT'))
      ORDER BY c.relname::text COLLATE pg_catalog."C" LIMIT 33|}])

  let tables ?after session =
    let lower_bound = Option.fold ~none:"" ~some:Identifier.name after in
    let ( let* ) = Result.bind in
    let* rows = execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.collect_list visible_tables lower_bound) in
    try
      let tables = List.map Identifier.make (List.take 32 rows) in
      let next_after = if List.compare_length_with rows 32 > 0 then List.nth_opt tables 31 else None in
      Ok {tables; next_after}
    with Invalid_argument _ -> Error Error.Invalid_data

  let valid_name s =
    String.length s > 0 && String.length s <= 63 && String.is_valid_utf_8 s && not (String.contains s '\000')

  module Column_cursor = struct
    type t = string
    let of_string s = if valid_name s then Some s else None
    let to_string cursor = cursor
  end

  module Index_cursor = Column_cursor
  type index_info = {index_name:string; is_unique:bool; is_primary:bool}
  type index_page = {indexes:index_info list; next_index:Index_cursor.t option}

  let indexes_page ?after session table =
    let ( let* ) = Result.bind in
    let* rows = execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.collect_list paged_indexes (Identifier.name table, Option.value ~default:"" after)) in
    if List.for_all (fun (name,_,_) -> valid_name name) rows then
      let indexes = List.map (fun (index_name,is_unique,is_primary) ->
        {index_name;is_unique;is_primary}) (List.take 64 rows) in
      let next_index = if List.compare_length_with rows 64 > 0 then
          Option.map (fun row -> row.index_name) (List.nth_opt indexes 63) else None in
      Ok {indexes;next_index}
    else Error Error.Invalid_data

  type column_page = {columns:column list; next_column:Column_cursor.t option}

  let read_columns request session table after =
    let ( let* ) = Result.bind in
    let* rows = execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.collect_list request (Identifier.name table, after)) in
    if List.for_all (fun (n,s,t,_) -> valid_name n && valid_name s && valid_name t) rows then
      Ok (List.map (fun (name,type_schema,type_name,column_not_null) ->
        {name;type_schema;type_name;column_not_null}) rows)
    else Error Error.Invalid_data

  let columns session table =
    match read_columns visible_columns session table "" with
    | Ok [] -> Error Error.Not_found
    | Ok rows when List.compare_length_with rows 256 > 0 -> Error Error.Invalid_data
    | result -> result

  let columns_page ?after session table =
    let ( let* ) = Result.bind in
    let* rows = read_columns paged_columns session table (Option.value ~default:"" after) in
    let columns = List.take 64 rows in
    let next_column = if List.compare_length_with rows 64 > 0 then
        Option.map (fun c -> c.name) (List.nth_opt columns 63) else None in
    Ok {columns;next_column}
end

let typed_operation (session : _ session) query f =
  if not (session_open session) then Error Error.Closed else
  if Query.Adapter.is_mutation query && not session.lease.in_transaction then transaction session f else f ()
let find session query params = typed_operation session query (fun () -> execute session (fun connection ->
  let module D = (val connection : Caqti_eio.CONNECTION) in D.find (Query.Adapter.request query) params))
let find_opt session query params = typed_operation session query (fun () -> execute session (fun connection ->
  let module D = (val connection : Caqti_eio.CONNECTION) in D.find_opt (Query.Adapter.request query) params))
let collect session query params = typed_operation session query (fun () -> execute session (fun connection ->
  let module D = (val connection : Caqti_eio.CONNECTION) in D.collect_list (Query.Adapter.request query) params))
let exec session query params = typed_operation session query (fun () -> execute session (fun connection ->
  let module D = (val connection : Caqti_eio.CONNECTION) in D.exec_with_affected_count (Query.Adapter.request query) params))
let batch_with (session : _ session) ~classify_error prepare =
  if not (session_open session) then Error Error.Closed else
  match prepare () with
  | Error _ as error -> error
  | Ok None -> Ok 0
  | Ok (Some (Query.Adapter.Batch_request (request,values,expected))) ->
      let insert () =
        let ( let* ) = Result.bind in
        let* count = execute_classified classify_error session (fun connection ->
          let module D = (val connection : Caqti_eio.CONNECTION) in D.exec_with_affected_count request values) in
        if count = expected then Ok count else begin
          session.lease.rollback_only <- true;
          Error Error.Conflict
        end in
      if session.lease.in_transaction then insert () else transaction session insert
let insert_batch_with session batch ~map rows =
  batch_with session ~classify_error:classify (fun () -> Query.Adapter.batch_request batch ~map rows)
let insert_batch session batch rows = insert_batch_with session batch ~map:Fun.id rows

let upsert_batch_with session batch ~tenant ~map rows =
  batch_with session ~classify_error:(classify_request ~upsert:true) (fun () ->
    Query.Adapter.upsert_request batch ~tenant ~map rows)
let upsert_batch session batch rows = upsert_batch_with session batch ~tenant:None ~map:Fun.id rows

let checked_batch session allowed execute =
  if not allowed then begin
    session.lease.rollback_only <- true;
    Error Error.Invalid_config
  end else execute ()
let tenant_insert_batch session layout tenant batch rows =
  checked_batch session (Schema.Tenant_v1.permits_batch_insert layout batch) (fun () ->
    insert_batch_with session batch ~map:(fun row -> tenant,row) rows)
let tenant_upsert_batch session layout tenant batch rows =
  checked_batch session (Schema.Tenant_v1.permits_upsert layout batch) (fun () ->
    upsert_batch_with session batch ~tenant:(Some (Schema.Tenant_v1.tenant_name layout))
      ~map:(fun row -> tenant,row) rows)

let mutate_batch session keys prepare =
  if not (session_open session) then Error Error.Closed else
  match prepare () with
  | Error _ as error -> error
  | Ok None -> Ok 0
  | Ok (Some (Query.Adapter.Keyed_request (request,values))) ->
      let mutate () =
        let ( let* ) = Result.bind in
        let* affected = execute session (fun connection ->
          let module D = (val connection : Caqti_eio.CONNECTION) in D.collect_list request values) in
        if List.sort compare affected = List.sort compare keys then Ok (List.length keys)
        else begin
          session.lease.rollback_only <- true;
          Error Error.Conflict
        end in
      if session.lease.in_transaction then mutate () else transaction session mutate

let update_batch session batch keys params =
  mutate_batch session keys (fun () -> Query.Adapter.update_batch_request batch ~tenant:None keys params)
let delete_batch session batch keys =
  mutate_batch session keys (fun () -> Query.Adapter.delete_batch_request batch ~tenant:None keys)

let tenant_mutate_batch session layout tenant ~allowed keys request =
  if not allowed then begin
    session.lease.rollback_only <- true;
    Error Error.Invalid_config
  end else
    mutate_batch session keys (fun () -> request ~tenant:(Some (Schema.Tenant_v1.tenant_name layout,tenant)))

let tenant_update_batch session layout tenant batch keys params =
  tenant_mutate_batch session layout tenant ~allowed:(Schema.Tenant_v1.permits_batch_update layout batch) keys
    (fun ~tenant -> Query.Adapter.update_batch_request batch ~tenant keys params)
let tenant_delete_batch session layout tenant batch keys =
  tenant_mutate_batch session layout tenant ~allowed:(Schema.Tenant_v1.permits_batch_delete layout batch) keys
    (fun ~tenant -> Query.Adapter.delete_batch_request batch ~tenant keys)

let table_of_batch_key key = Query.Adapter.column_table (Query.Adapter.key_column key)
let page_rows session prepare =
  if not (session_open session) then Error Error.Closed else
  match prepare () with
  | Error _ as error -> error
  | Ok (Query.Adapter.Page_read (query, values)) ->
      collect session (Query.Adapter.read_statement query) values
let scoped_page ~scope ?after session layout params =
  Result.map (Query.Adapter.page_result ~scope layout params)
    (page_rows session (fun () -> Query.Adapter.page_request ~scope layout params after))
let page ?after (session : _ session) = scoped_page ~scope:session.page_scope ?after session
let scoped_navigate ~scope ?cursor session layout params =
  Result.map (Query.Adapter.navigation_result ~scope layout params cursor)
    (page_rows session (fun () -> Query.Adapter.navigation_request ~scope layout params cursor))
let navigate ?cursor (session : _ session) = scoped_navigate ~scope:session.page_scope ?cursor session
let simple_paginate session layout params request =
  Result.map (Query.Adapter.simple_page_result request)
    (page_rows session (fun () -> Query.Adapter.simple_page_read layout params request))
let paginate session layout params request =
  Result.bind (page_rows session (fun () -> Query.Adapter.counted_page_read layout params request))
    (Query.Adapter.counted_page_result request)
let schema session action = control session (command (Schema.sql action))

let verify_vector session approval plan ~tenant =
  let request,params = Vector.Adapter.evidence approval (Vector.Adapter.search_column plan) ~tenant in
  match execute session (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in D.find request params) with
  | Ok true -> Ok ()
  | Ok false -> Error Error.Invalid_config
  | Error _ as error -> error

let vector_nearest session approval plan ~tenant value =
  if not (session_open session) then Error Error.Closed
  else if not (Vector.Adapter.accepts plan value) then Error Error.Invalid_data
  else
    let ( let* ) = Result.bind in
    let tenant_column = Option.map fst tenant in
    let column = Vector.Adapter.search_column plan in
    let* () = verify_vector session approval plan ~tenant:tenant_column in
    let* _ = execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.collect_list (Vector.Adapter.pin_table column) ()) in
    let* () = verify_vector session approval plan ~tenant:tenant_column in
    let request,params = Vector.Adapter.request plan ~tenant value in
    Result.bind (execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.collect_list request params))
      (Vector.Adapter.results plan value)

module Vector_read = struct
  type binding = {pool:pool; approval:Vector.approval; plan:Vector.search}
  let read pool callback =
    match use pool (fun session -> run_transaction
      (command "BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY") session (fun () -> callback session)) with
    | Error Error.Commit_unknown -> Error Error.Database
    | result -> result
  let bind ~pool approval plan =
    Result.map (fun () -> {pool;approval;plan})
      (read pool (fun session -> verify_vector session approval plan ~tenant:None))
  let nearest binding value =
    read binding.pool (fun session -> vector_nearest session binding.approval binding.plan ~tenant:None value)
end

let on_owner_fiber owner =
  match Effect.perform Eio.Private.Effects.Get_context with
  | current -> current == owner
  | exception Effect.Unhandled _ -> false

module Tenant = struct
  module Layout = Schema.Tenant_v1
  type binding = {pool : pool; login : string; tenant_id : int64; layout : Layout.t;
                  pin : (unit,int64,M.zero_or_more) R.t; page_scope : Query.Adapter.page_scope}
  type access = {
    binding : binding; session : runtime session; login_oid : int64;
    owner : Eio.Private.Fiber_context.t; live : bool Atomic.t;
  }

  let pin_request layout =
    let identity = Identifier.quoted (Identifier.make (Layout.identity_name layout)) in
    let relation = Query.Adapter.table_sql (Layout.table layout) in
    request T.unit T.int64 M.zero_or_more ("SELECT " ^ identity ^ " FROM ONLY " ^ relation ^ " LIMIT 0")

  let pin_layout session pin =
    match execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.collect_list pin ()) with
    | Ok [] -> Ok ()
    | Ok _ -> Error Error.Invalid_data
    | Error _ as failure -> failure

  let bind ~pool ~login ~tenant_id layout =
    if tenant_id <= 0L then Error Error.Invalid_config else
    try
      ignore (Identifier.make login);
      if pool.config.dedicated_login = Some login && Config.directory_allowed pool.config
      then Ok {pool;login;tenant_id;layout;pin=pin_request layout;page_scope = Query.Adapter.page_scope ()} else Error Error.Invalid_config
    with Invalid_argument _ -> Error Error.Invalid_config

  let authority_query ~standby = R.create R.Direct
    (T.t2 (T.t5 T.string T.int64 T.string T.string T.string) T.bool, T.t2 T.int64 T.int64, M.zero_or_one)
    (fun _ ->
      let open Caqti.Template.Query in
      concat [lit "WITH RECURSIVE expected(login, tenant, relation, id_col, tenant_col, partitioned) AS (VALUES (";
        param 0; lit "::text, "; param 1; lit "::bigint, "; param 2; lit "::text, ";
        param 3; lit "::text, "; param 4; lit "::text, "; param 5; lit {|::boolean)), reachable(oid) AS (
  SELECT r.oid FROM pg_catalog.pg_roles r WHERE r.rolname=SESSION_USER
  UNION SELECT m.roleid FROM pg_catalog.pg_auth_members m JOIN reachable inherited ON inherited.oid=m.member)
SELECT b.tenant_id, b.login_oid FROM public.fw_tenant_bindings AS b CROSS JOIN expected AS e
JOIN pg_catalog.pg_class AS c ON c.oid=pg_catalog.to_regclass(e.relation)
WHERE SESSION_USER=CURRENT_USER AND SESSION_USER::text=e.login
AND b.login_name=e.login AND b.tenant_id=e.tenant AND b.active
AND b.login_oid=(SELECT r.oid::bigint FROM pg_catalog.pg_roles r WHERE r.rolname=SESSION_USER
    AND r.rolcanlogin AND pg_catalog.has_database_privilege(r.oid,pg_catalog.current_database(),'CONNECT'))
AND |}; lit (if standby then "pg_catalog.pg_is_in_recovery()" else "NOT pg_catalog.pg_is_in_recovery()");
lit {|
AND c.relkind::text=(CASE WHEN e.partitioned THEN 'p' ELSE 'r' END)
AND c.relrowsecurity AND c.relforcerowsecurity
AND EXISTS (SELECT FROM pg_catalog.pg_policy p WHERE p.polrelid=c.oid
            AND p.polname='fw_tenant_boundary_v1' AND NOT p.polpermissive AND p.polcmd='*'
            AND p.polroles=ARRAY[0::oid] AND p.polqual IS NOT NULL AND p.polwithcheck IS NOT NULL)
AND NOT EXISTS (
  SELECT FROM reachable JOIN pg_catalog.pg_roles r ON reachable.oid=r.oid
  WHERE (pg_catalog.left(r.rolname::text,3)='pg_' OR r.rolsuper OR r.rolbypassrls OR r.rolcreaterole OR r.rolcreatedb OR r.rolreplication
    OR r.oid=c.relowner OR pg_catalog.has_schema_privilege(r.oid,'public','CREATE')
    OR pg_catalog.has_database_privilege(r.oid,pg_catalog.current_database(),'CREATE')
    OR pg_catalog.has_table_privilege(r.oid,c.oid,'TRUNCATE,REFERENCES,TRIGGER')
    OR pg_catalog.has_any_column_privilege(r.oid,c.oid,'REFERENCES')
    OR pg_catalog.has_column_privilege(r.oid,c.oid,e.id_col,'INSERT,UPDATE')
    OR pg_catalog.has_column_privilege(r.oid,c.oid,e.tenant_col,'UPDATE')
    OR pg_catalog.has_table_privilege(r.oid,'public.fw_tenants','INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR pg_catalog.has_any_column_privilege(r.oid,'public.fw_tenants','INSERT,UPDATE')
    OR pg_catalog.has_table_privilege(r.oid,'public.fw_tenant_bindings','INSERT,UPDATE,DELETE,TRUNCATE,REFERENCES,TRIGGER')
    OR pg_catalog.has_any_column_privilege(r.oid,'public.fw_tenant_bindings','INSERT,REFERENCES')
    OR EXISTS (SELECT FROM pg_catalog.pg_attribute a WHERE a.attrelid='public.fw_tenant_bindings'::regclass
      AND a.attnum>0 AND NOT a.attisdropped AND a.attname<>'lock_slot'
      AND pg_catalog.has_column_privilege(r.oid,a.attrelid,a.attnum,'UPDATE'))))
|}; lit (if not standby then "FOR SHARE OF b" else {|
AND pg_catalog.row_security_active(c.oid)
AND NOT EXISTS (
  SELECT FROM reachable JOIN pg_catalog.pg_roles r ON reachable.oid=r.oid
  WHERE pg_catalog.has_table_privilege(r.oid,c.oid,'DELETE')
     OR pg_catalog.has_any_column_privilege(r.oid,c.oid,'INSERT,UPDATE')
     OR pg_catalog.has_any_column_privilege(r.oid,'public.fw_tenant_bindings','UPDATE')
     OR EXISTS (
       SELECT FROM (VALUES (c.oid),
                           ('public.fw_tenants'::pg_catalog.regclass::pg_catalog.oid),
                           ('public.fw_tenant_bindings'::pg_catalog.regclass::pg_catalog.oid)) AS rel(oid)
       -- The column ACL check also recognizes a table-level SELECT grant option.
       WHERE pg_catalog.has_any_column_privilege(r.oid,rel.oid,'SELECT WITH GRANT OPTION')
          OR CASE WHEN pg_catalog.current_setting('server_version_num')::integer >= 170000
                  THEN pg_catalog.has_table_privilege(r.oid,rel.oid,'MAINTAIN')
                  ELSE false END)
     OR (r.rolname <> SESSION_USER AND pg_catalog.pg_has_role(
           (SELECT voter.oid FROM pg_catalog.pg_roles voter WHERE voter.rolname=SESSION_USER),
           r.oid,'MEMBER WITH ADMIN OPTION')))
|})])

  let authority = authority_query ~standby:false
  let standby_authority = authority_query ~standby:true

  let authority_parameters ~login ~tenant_id layout =
    (login, tenant_id, Query.Adapter.table_sql (Layout.table layout),
     Layout.identity_name layout, Layout.tenant_name layout), Layout.is_partitioned layout

  let authority_identity binding = authority_parameters ~login:binding.login ~tenant_id:binding.tenant_id binding.layout

  let authority_evidence binding session query =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.find_opt query (authority_identity binding))

  let authorize_standby parameters ~tenant_id ~login_oid session =
    match execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.find_opt standby_authority parameters) with
    | Error _ as error -> error
    | Ok (Some (observed, oid)) when observed = tenant_id && oid = login_oid -> Ok ()
    | Ok _ -> Error Error.Unsafe_role

  let authorize binding session callback =
    let ( let* ) = Result.bind in
    let check () =
      let* evidence = authority_evidence binding session authority in
      match evidence with
      | Some (observed, login_oid) when observed = binding.tenant_id -> Ok login_oid
      | _ -> Error Error.Unsafe_role in
    let* _ = check () in
    (* The catalog lookup locks the binding row. Pin the checked table with
       its existing column grant, then observe any DDL that committed while
       acquiring that relation lock in a fresh Read Committed statement. *)
    let* () = pin_layout session binding.pin in
    let* login_oid = check () in
    let live = Atomic.make true in
    let access = {binding;session;login_oid;live;owner=Effect.perform Eio.Private.Effects.Get_context} in
    Fun.protect ~finally:(fun () -> Atomic.set live false) (fun () -> callback access)

  let run binding callback =
    if binding.pool.domain <> Domain.self () || not binding.pool.alive then Error Error.Closed
    else if live_transactions () <> [] then Error Error.Nested_transaction else
    use binding.pool (fun session -> transaction_at Read_committed session (fun () ->
      authorize binding session callback))

  let with_sources access sources f =
    if not (Atomic.get access.live) || access.session.domain <> Domain.self () ||
       not (on_owner_fiber access.owner) then Error Error.Closed
    else if sources <> [Layout.table access.binding.layout] then begin
      access.session.lease.rollback_only <- true; Error Error.Invalid_config
    end else f access.session access.binding.tenant_id
  let with_table access table f = with_sources access [table] f
  let apply operation access query params = with_sources access (Query.Adapter.sources query) (fun session tenant ->
    operation session query (tenant, params))
  let nearest_vector access approval plan value =
    let table = Vector.Adapter.table (Vector.Adapter.search_column plan) in
    with_table access table (fun session tenant ->
      let name = Identifier.make (Layout.tenant_name access.binding.layout) in
      vector_nearest session approval plan ~tenant:(Some (name,tenant)) value)
  let insert_batch access batch rows = with_table access (Query.Adapter.batch_table batch) (fun session tenant ->
    tenant_insert_batch session access.binding.layout tenant batch rows)
  let upsert_batch access batch rows = with_table access (Query.Adapter.upsert_table batch) (fun session tenant ->
    tenant_upsert_batch session access.binding.layout tenant batch rows)
  let update_batch access batch keys params =
    with_table access (table_of_batch_key (Query.Adapter.batch_update_key batch)) (fun session tenant ->
      tenant_update_batch session access.binding.layout tenant batch keys params)
  let delete_batch access batch keys =
    with_table access (table_of_batch_key (Query.Adapter.batch_delete_key batch)) (fun session tenant ->
      tenant_delete_batch session access.binding.layout tenant batch keys)
  let page ?after access layout params = with_table access (Query.Adapter.page_table layout) (fun session tenant ->
    scoped_page ~scope:access.binding.page_scope ?after session layout (tenant, params))
  let navigate ?cursor access layout params = with_table access (Query.Adapter.page_table layout) (fun session tenant ->
    scoped_navigate ~scope:access.binding.page_scope ?cursor session layout (tenant, params))
  let offset_page operation access layout params request =
    with_table access (Query.Adapter.pagination_table layout) (fun session tenant ->
      operation session layout (tenant, params) request)
  let paginate access layout params request = offset_page paginate access layout params request
  let simple_paginate access layout params request = offset_page simple_paginate access layout params request
  let find access query params = apply find access query params
  let find_opt access query params = apply find_opt access query params
  let collect access query params = apply collect access query params
  let exec access query params = apply exec access query params
end

module Read_router = struct
  type source = {use : 'a. (runtime session -> ('a, Error.t) result) -> ('a, Error.t) result}
  type t = {primary : source; standby : source; strict_standby : bool; page_scope : Query.Adapter.page_scope}
  type consistency = Fresh | May_lag
  let create_with_sources ~primary ~standby =
    {primary; standby; strict_standby=false; page_scope = Query.Adapter.page_scope ()}
  let create_with_admitted_standby ~primary ~database ~standby =
    if Uri.get_query_param primary.config.uri "dbname" <> Some database then Error Error.Invalid_config
    else
      let router = create_with_sources ~primary:{use = (fun f -> use primary f)} ~standby in
      Ok {router with strict_standby=true}
  let create ~primary ~standby =
    create_with_sources ~primary:{use = (fun f -> use primary f)} ~standby:{use = (fun f -> use standby f)}
  let begin_read = command "BEGIN ISOLATION LEVEL READ COMMITTED READ ONLY"
  let begin_snapshot = command "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"
  let in_recovery = request T.unit T.bool M.one "SELECT pg_catalog.pg_is_in_recovery()"
  let standby_system = request T.unit T.string M.zero_or_one
    "SELECT setting FROM pg_catalog.pg_settings \
     WHERE name='framework_pq.standby_system_identifier' AND context='internal'"

  let check_standby_system session ~expected =
    let observed = execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.find_opt standby_system ()) in
    Result.bind observed (function
      | Some identifier when String.equal identifier expected -> Ok ()
      | _ -> Error Error.Invalid_config)

  let read_transaction begin_statement session ~expect_recovery f =
    run_transaction begin_statement session (fun () ->
      let observed = execute session (fun connection ->
        let module D = (val connection : Caqti_eio.CONNECTION) in D.find in_recovery ()) in
      Result.bind observed (fun recovery ->
        if recovery = expect_recovery then f session else Error Error.Invalid_config))

  let checked_read result =
    match result with
    | Error Error.Commit_unknown -> Error Error.Database
    | other -> other

  let read_source begin_statement source ~expect_recovery f =
    checked_read (source.use (fun session -> read_transaction begin_statement session ~expect_recovery f))

  let recheck_standby f session =
    let ( let* ) = Result.bind in
    let* value = f session in
    let* recovering = execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in D.find in_recovery ()) in
    if recovering then Ok value else Error Error.Invalid_config
  let read ?(begin_statement=begin_read) consistency router f =
    match consistency with
    | Fresh -> read_source begin_statement router.primary ~expect_recovery:false f
    | May_lag ->
      let read = if router.strict_standby then recheck_standby f else f in
      read_source begin_statement router.standby ~expect_recovery:true read
  let find_standby_opt source query params =
    read_source begin_read source ~expect_recovery:true
      (recheck_standby (fun session -> find_opt session (Query.Adapter.read_statement query) params))
  let collect_standby source query params =
    read_source begin_read source ~expect_recovery:true
      (recheck_standby (fun session -> collect session (Query.Adapter.read_statement query) params))

  type identity = {system_identifier : int64; timeline : int64}
  type fenced = {router : t; writer : source; identity : identity; scope : unit ref}
  type observation = {database_oid : int64; position : int64}
  type fence = {observed : observation; scope : unit ref}
  type 'a confirmed = Fenced of 'a * fence | Committed_without_fence of 'a
  type fence_error = Fence_lag | Fence_refused | Read_failed of Error.t

  let approve_fences router ~writer ~system_identifier ~timeline =
    let size = String.length system_identifier in
    if size = 0 || size > 20 || system_identifier.[0] = '0'
       || not (String.for_all (function '0' .. '9' -> true | _ -> false) system_identifier)
       || timeline <= 0L || timeline > 0xffff_ffffL
    then Error Error.Invalid_config
    else match Int64.of_string_opt ("0u" ^ system_identifier) with
      | Some system_identifier ->
          Ok {router; writer; identity = {system_identifier; timeline}; scope = ref ()}
      | None -> Error Error.Invalid_config

  let hex_word value =
    if String.length value = 0 || String.length value > 8
       || not (String.for_all (function '0' .. '9' | 'A' .. 'F' -> true | _ -> false) value)
    then None else Int64.of_string_opt ("0x" ^ value)

  let wal_position value =
    match String.split_on_char '/' value with
    | [upper; lower] ->
        (match hex_word upper, hex_word lower with
         | Some upper, Some lower ->
             let position = Int64.logor (Int64.shift_left upper 32) lower in
             if position = 0L then None else Some position
         | _ -> None)
    | _ -> None

  (* PostgreSQL projects the uint64 control ID as signed bigint. Compare
     the raw int64 bits against the approved unsigned decimal value. *)
  let primary_observation = request T.unit (T.t4 T.int64 T.int64 T.string T.string) M.one {|
WITH observed AS MATERIALIZED (
  SELECT CASE WHEN NOT pg_catalog.pg_is_in_recovery() THEN pg_catalog.pg_current_wal_flush_lsn() END AS flush
)
SELECT (pg_catalog.pg_control_system()).system_identifier,
       db.oid::bigint,
       COALESCE(pg_catalog.left(pg_catalog.pg_walfile_name(flush), 8), ''),
       COALESCE(flush::text, '')
FROM observed CROSS JOIN pg_catalog.pg_database AS db
WHERE db.datname = pg_catalog.current_database()
|}
  let standby_lineage = {|
       db.oid::bigint,
       (pg_catalog.pg_control_checkpoint()).timeline_id::bigint & 4294967295::bigint,
       framework_read_fence.receiver_timeline(),
       COALESCE(pg_catalog.pg_last_wal_replay_lsn()::text, '')
FROM pg_catalog.pg_database AS db
WHERE db.datname = pg_catalog.current_database()
|}
  let standby_observation =
    request T.unit (T.t5 T.int64 T.int64 T.int64 (T.option T.int64) T.string) M.one
      ("SELECT (pg_catalog.pg_control_system()).system_identifier," ^ standby_lineage)

  let admitted_observation =
    request T.unit (T.t5 (T.option T.string) T.int64 T.int64 (T.option T.int64) T.string) M.one
      ({|SELECT (SELECT setting FROM pg_catalog.pg_settings
        WHERE name='framework_pq.standby_system_identifier' AND context='internal'),|} ^ standby_lineage)

  let durable_commit = request T.unit T.bool M.one {|
SELECT pg_catalog.current_setting('fsync') = 'on'
   AND pg_catalog.current_setting('synchronous_commit') IN ('local','remote_write','on','remote_apply')
|}

  let inspect session query =
    execute session (fun connection ->
      let module D = (val connection : Caqti_eio.CONNECTION) in
      D.find query ())

  let primary_position (fenced : fenced) session =
    Result.bind (inspect session primary_observation) (fun (system, database_oid, timeline, position) ->
      match hex_word timeline, wal_position position with
      | Some timeline, Some position when system = fenced.identity.system_identifier
                                          && timeline = fenced.identity.timeline
                                          && database_oid > 0L && database_oid <= 0xffff_ffffL ->
          Ok {database_oid; position}
      | _ -> Error Error.Invalid_config)

  let require_durability session =
    Result.bind (inspect session durable_commit) (function
      | true -> Ok ()
      | false -> Error Error.Invalid_config)

  let with_writer_view session f =
    let view = {work_open = ref true; join_open = true} in
    Fun.protect (fun () -> f {session with view = Some view})
      ~finally:(fun () ->
        view.join_open <- false;
        if Option.is_some session.lease.pending then begin
          session.lease.rollback_only <- true;
          Eio.Cancel.protect (fun () -> drain_pending session.lease)
        end)

  type 'a write_state = Pending | Started | Unknown | Confirmed of 'a

  let write_fenced (fenced : fenced) f =
    let ( let* ) = Result.bind in
    let state = ref Pending in
    let result = fenced.writer.use (fun session ->
      match !state with
      | Started | Unknown | Confirmed _ -> Error Error.Invalid_config
      | Pending ->
          state := Started;
          match run_transaction begin_read_committed session (fun () ->
            let* before = primary_position fenced session in
            let* () = require_durability session in
            let* value = with_writer_view session f in
            let* () = require_durability session in
            Ok (value, before.database_oid)) with
          | Error Error.Commit_unknown as error -> state := Unknown; error
          | Error error -> Error error
          | Ok (value, database_oid) ->
              state := Confirmed value;
              let observation = Eio.Cancel.protect (fun () -> primary_position fenced session) in
              Ok (match observation with
                | Ok observed when observed.database_oid = database_oid ->
                    Fenced (value, {observed; scope = fenced.scope})
                | Ok _ | Error _ -> Committed_without_fence value)) in
    match !state, result with
    | Unknown, _ -> Error Error.Commit_unknown
    | Confirmed value, Error _ -> Ok (Committed_without_fence value)
    | _ -> result

  let replay_gate ?(admitted_identity=false) (fenced : fenced) (fence : fence) session =
    let ( let* ) = Result.bind in
    let* system_matches, database_oid, checkpoint, receiving, replay =
      if admitted_identity then
        Result.map (fun (setting, oid, checkpoint, receiving, replay) ->
          setting = Some (Printf.sprintf "%Lu" fenced.identity.system_identifier), oid, checkpoint, receiving, replay)
          (inspect session admitted_observation)
      else
        Result.map (fun (system, oid, checkpoint, receiving, replay) ->
          system = fenced.identity.system_identifier, oid, checkpoint, receiving, replay)
          (inspect session standby_observation) in
    match wal_position replay with
    | Some replay when system_matches
                    && database_oid = fence.observed.database_oid
                    && checkpoint = fenced.identity.timeline
                    && receiving = Some fenced.identity.timeline ->
        if Int64.unsigned_compare replay fence.observed.position < 0
        then Ok (Error Fence_lag) else Ok (Ok ())
    | _ -> Ok (Error Fence_refused)

  let fence_result = function
    | Ok result -> result
    | Error error -> Error (Read_failed error)

  let read_after ?(recheck_lineage=false) ?(admitted_identity=false) (fenced : fenced) (fence : fence) f =
    if fence.scope != fenced.scope then Error Fence_refused
    else
      let ( let* ) = Result.bind in
      fence_result (read_source begin_read fenced.router.standby ~expect_recovery:true (fun session ->
        let* admitted = replay_gate ~admitted_identity fenced fence session in
        match admitted with
        | Error reason -> Ok (Error reason)
        | Ok () ->
            let* rows = f session in
            let* recovery = inspect session in_recovery in
            if not recovery then Error Error.Invalid_config
            else if recheck_lineage then
              let* admitted = replay_gate ~admitted_identity fenced fence session in
              Ok (Result.map (fun () -> rows) admitted)
            else Ok (Ok rows)))

  let find_after fenced fence query params =
    read_after fenced fence (fun session -> find session (Query.Adapter.read_statement query) params)
  let find_opt_after fenced fence query params =
    read_after fenced fence (fun session -> find_opt session (Query.Adapter.read_statement query) params)
  let collect_after fenced fence query params =
    read_after fenced fence (fun session -> collect session (Query.Adapter.read_statement query) params)

  let find_primary_opt source query params =
    read_source begin_read source ~expect_recovery:false (fun session ->
      find_opt session (Query.Adapter.read_statement query) params)
  let find_primary_pair source first first_params second second_params =
    read_source begin_snapshot source ~expect_recovery:false (fun session ->
      let ( let* ) = Result.bind in
      let* first = find_opt session (Query.Adapter.read_statement first) first_params in
      let* second = find_opt session (Query.Adapter.read_statement second) second_params in
      Ok (first, second))
  let collect_if router ~admission ~params ~admit query parameters =
    read ~begin_statement:begin_snapshot Fresh router (fun session ->
      let ( let* ) = Result.bind in
      let* identity = find_opt session (Query.Adapter.read_statement admission) params in
      if admit identity then
        let* rows = collect session (Query.Adapter.read_statement query) parameters in
        Ok (identity, Some rows)
      else Ok (identity, None))
  let find ?(consistency=Fresh) router query params =
    read consistency router (fun session -> find session (Query.Adapter.read_statement query) params)
  let find_opt ?(consistency=Fresh) router query params =
    read consistency router (fun session -> find_opt session (Query.Adapter.read_statement query) params)
  let collect ?(consistency=Fresh) router query params =
    read consistency router (fun session -> collect session (Query.Adapter.read_statement query) params)
  let page ?(consistency=Fresh) ?after router layout params =
    read consistency router (fun session -> scoped_page ~scope:router.page_scope ?after session layout params)
  let navigate ?(consistency=Fresh) ?cursor router layout params =
    read consistency router (fun session -> scoped_navigate ~scope:router.page_scope ?cursor session layout params)
  let paginate ?(consistency=Fresh) router layout params request =
    read consistency router (fun session -> paginate session layout params request)
  let simple_paginate ?(consistency=Fresh) router layout params request =
    read consistency router (fun session -> simple_paginate session layout params request)
end

module Unit_of_work = struct
  type manager = pool
  type guard_state = Open | Failed | Closed
  type t = {
    session : runtime session; pool : pool; work_open : bool ref; mutable entered : bool;
    owner : Eio.Private.Fiber_context.t; guards : guard_state Atomic.t;
    rollback_on_join_error : bool;
  }
  type fenced_manager = {manager : manager; approved : Read_router.fenced}
  let current_owner () = Effect.perform Eio.Private.Effects.Get_context
  let veto state () = ignore (Atomic.compare_and_set state Open Failed)
  let close_work work =
    work.work_open := false;
    let lease = work.session.lease in
    if Atomic.exchange work.guards Closed = Failed then lease.rollback_only <- true;
    if work.entered || Option.is_some lease.pending then begin
      lease.rollback_only <- true;
      Eio.Cancel.protect (fun () -> drain_pending lease)
    end
  let active : (manager * bool ref) list Eio.Fiber.key = Eio.Fiber.create_key ()
  let with_manager manager f =
    if manager.domain <> Domain.self () then Error Error.Closed else
    let ancestors = Option.value ~default:[] (Eio.Fiber.get active) in
    if List.exists (fun (other, alive) -> other == manager && !alive) ancestors then Error Error.Nested_transaction
    else
      let alive = ref true in
      Fun.protect ~finally:(fun () -> alive := false) (fun () ->
        Eio.Fiber.with_binding active ((manager, alive) :: ancestors) f)

  let with_work ~rollback_on_join_error pool session f =
    let work = {session; pool; work_open = ref true; entered = false;
                owner = current_owner (); guards = Atomic.make Open;
                rollback_on_join_error} in
    Fun.protect ~finally:(fun () -> close_work work) (fun () -> f work)

  let run manager f =
    with_manager manager (fun () ->
      use manager (fun session -> run_transaction begin_read_committed session (fun () ->
        with_work ~rollback_on_join_error:false manager session f)))

  let approve_fences manager ~router ~system_identifier ~timeline =
    let writer : Read_router.source = {use = (fun f -> use manager f)} in
    Result.map (fun approved -> {manager; approved})
      (Read_router.approve_fences router ~writer ~system_identifier ~timeline)

  let run_fenced {manager; approved} f =
    with_manager manager (fun () ->
      Read_router.write_fenced approved (fun session ->
        with_work ~rollback_on_join_error:true manager session f))

  let find_opt_after {approved; _} fence query params =
    Read_router.find_opt_after approved fence query params
end
let unit_of_work pool = pool
let veto_join_error (work : Unit_of_work.t) =
  if work.rollback_on_join_error then Unit_of_work.veto work.guards ()
let join ~pool work f =
  let reject reason = veto_join_error work; Error reason in
  if pool.domain <> Domain.self () || pool != work.Unit_of_work.pool then reject Error.Closed
  else if not !(work.work_open) || not (session_open work.session) || not work.session.lease.in_transaction then
    reject Error.Closed
  else if work.entered then begin work.session.lease.rollback_only <- true; Error Error.Concurrent_use end
  else
    let lease = work.session.lease in
    let view = {work_open = work.work_open; join_open = true} in
    let session = {work.session with view = Some view} in
    work.entered <- true;
    Fun.protect ~finally:(fun () ->
      view.join_open <- false;
      (* If outer work has closed, it owns cleanup and may already be issuing
         transaction control on its private session. *)
      Fun.protect ~finally:(fun () -> work.entered <- false) (fun () ->
        if !(work.work_open) && Option.is_some lease.pending then begin
          lease.rollback_only <- true;
          Eio.Cancel.protect (fun () -> drain_pending lease)
        end)) (fun () ->
      match f session with
      | Ok _ as result -> if !(work.work_open) then result else reject Error.Closed
      | Error reason -> reject (if !(work.work_open) then reason else Error.Closed)
      | exception exn ->
          let trace = Printexc.get_raw_backtrace () in
          veto_join_error work;
          Printexc.raise_with_backtrace exn trace)
let in_work = join
module Work = struct
  type access = runtime session
  let rollback_veto (work : Unit_of_work.t) =
    Unit_of_work.veto work.guards

  let guard ~pool (work : Unit_of_work.t) f =
    let reject = rollback_veto work in
    let deny error = reject (); Error error in
    (* The atomic state can veto live work from a foreign domain. Only the
       owner touches the session, and closing work consumes the veto once. *)
    if pool != work.pool || pool.domain <> Domain.self () then deny Error.Closed
    else match Atomic.get work.guards with
    | Closed -> Error Error.Closed
    | Failed -> Error Error.Rollback_only
    | Open ->
        if not (on_owner_fiber work.owner) || work.entered then deny Error.Concurrent_use
        else if not (session_open work.session) then deny Error.Closed
        else (match f () with
          | Ok value when Atomic.get work.guards = Open -> Ok value
          | Ok _ -> Error Error.Rollback_only
          | Error error -> deny error
          | exception exn -> reject (); raise exn)

  let with_access ~pool work f = join ~pool work (fun session ->
    match f session with
    | Ok _ as result -> result
    | Error _ as result -> session.lease.rollback_only <- true; result
    | exception exn -> session.lease.rollback_only <- true; raise exn)
  let with_tenant binding work callback =
    let pool = binding.Tenant.pool in
    guard ~pool work (fun () ->
      join ~pool work (fun session -> Tenant.authorize binding session callback))

  let find = find
  let find_opt = find_opt
  let collect = collect
  let page = page
  let navigate = navigate
  let paginate = paginate
  let simple_paginate = simple_paginate
  let exec = exec
  let insert_batch = insert_batch
  let upsert_batch = upsert_batch
  let update_batch = update_batch
  let delete_batch = delete_batch
  let login_is (access : access) expected =
    let length = String.length expected in
    let lower = function 'a' .. 'z' -> true | _ -> false in
    let allowed = function 'a' .. 'z' | '0' .. '9' | '_' -> true | _ -> false in
    if not (session_open access) then Error Error.Closed
    else if length = 0 || length > 63 || not (lower expected.[0]) ||
            not (String.for_all allowed expected) then Error Error.Invalid_config
    else match access.lease.login with
      | Some actual when actual <> "" -> Ok (String.equal actual expected)
      | _ -> Error Error.Unsafe_role
  let take_first access descriptor params = execute access (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in
    D.find_opt (Query.Adapter.skip_locked_request descriptor) params)
  let lock access descriptor key = execute_checked access (fun connection ->
    let column, projection, row = Query.Adapter.locked_shape descriptor in
    let table = Query.Adapter.table_sql (Query.Adapter.column_table column) in
    let name = Identifier.quoted (Query.Adapter.column_name column) in
    let params = Sql_type.scalar (Query.Adapter.column_scalar column) in
    let query = Caqti.Template.Query.(concat [lit ("SELECT " ^ projection ^ " FROM " ^ table ^
        " WHERE " ^ name ^ " = "); param 0; lit " LIMIT 2 FOR UPDATE"]) in
    let req = R.create R.Direct (Sql_type.Adapter.caqti params, Sql_type.Adapter.caqti row, M.zero_or_more)
        (fun _ -> query) in
    let module D = (val connection : Caqti_eio.CONNECTION) in
    match D.collect_list req key with
    | Ok [] -> Ok None
    | Ok [value] -> Ok (Some value)
    | Ok (_ :: _ :: _) -> Error Error.Invalid_data
    | Error e -> Error (classify e))
  let clock_query = request T.unit (Sql_type.Adapter.caqti (Sql_type.scalar Db_time.scalar)) M.one
      "SELECT pg_catalog.floor(EXTRACT(EPOCH FROM pg_catalog.clock_timestamp()) * 1000)::bigint"
  let wall_now access = execute access (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in D.find clock_query ())
end
module Tenant_standby = struct
  module Layout = Schema.Tenant_v1
  type endpoint = Local of pool | Admitted of {database : string; system_identifier : string; source : Read_router.source}
  type reader = {
    endpoint : endpoint; login : string; login_oid : int64; tenant_id : int64; layout : Layout.t;
    pin : (unit,int64,M.zero_or_more) R.t;
  }
  type t = {reader : reader; writer_binding : Tenant.binding; writer : Unit_of_work.fenced_manager}
  type fence = Read_router.fence
  type 'a confirmed = Fenced of 'a * fence | Committed_without_fence of 'a
  type 'a lookup = {
    layout : Layout.t;
    read : (((string * int64 * string * string * string) * bool) * (int64 * int64),
            bool * (bool * 'a) option, [`Zero | `One | `Many]) R.t;
  }

  let reader ~endpoint ~login ~login_oid ~tenant_id layout =
    if login_oid <= 0L || login_oid > 0xffff_ffffL || tenant_id <= 0L
    then Error Error.Invalid_config
    else
      try
        ignore (Identifier.make login);
        Ok {endpoint; login; login_oid; tenant_id; layout; pin=Tenant.pin_request layout}
      with Invalid_argument _ -> Error Error.Invalid_config

  let bind ~pool ~login ~login_oid ~tenant_id layout =
    if pool.config.dedicated_login = Some login && Config.directory_allowed pool.config
    then reader ~endpoint:(Local pool) ~login ~login_oid ~tenant_id layout
    else Error Error.Invalid_config

  let bind_admitted ~source ~database ~system_identifier ~login ~login_oid ~tenant_id layout =
    reader ~endpoint:(Admitted {database;system_identifier;source}) ~login ~login_oid ~tenant_id layout

  let approve ~(writer : Tenant.binding) ~reader ~system_identifier ~timeline =
    if writer.login = reader.login || writer.tenant_id <> reader.tenant_id || writer.layout <> reader.layout
    then Error Error.Invalid_config
    else
      let standby = match reader.endpoint with
        | Local pool when writer.pool != pool -> Ok {Read_router.use = (fun f -> use pool f)}
        | Admitted endpoint when endpoint.system_identifier = system_identifier &&
            Uri.get_query_param writer.pool.config.uri "dbname" = Some endpoint.database -> Ok endpoint.source
        | _ -> Error Error.Invalid_config in
      Result.bind standby (fun standby ->
        let primary : Read_router.source = {use = (fun _ -> Error Error.Invalid_config)} in
        let router = Read_router.create_with_sources ~primary ~standby in
        Result.map (fun manager -> {reader;writer_binding=writer;writer=manager})
          (Unit_of_work.approve_fences writer.pool ~router ~system_identifier ~timeline))

  let lookup layout ~id ~tenant projection =
    let module Q = Query in
    let table = Layout.table layout in
    let matches column name =
      Q.Adapter.column_table column = table && Identifier.name (Q.Adapter.column_name column) = name in
    if not (matches id (Layout.identity_name layout) && matches tenant (Layout.tenant_name layout))
    then Error Error.Invalid_config else
    try
      let alias = Identifier.make "fw_tenant_row" in
      let columns, projection, _ =
        Q.Adapter.relation_projection ~table ~alias ~rows:2 projection in
      let relation = Q.Adapter.table_sql table in
      let qualify column =
        Identifier.quoted alias ^ "." ^ Identifier.quoted (Q.Adapter.column_name column) in
      let authority = Tenant.standby_authority in
      let params = T.t2 (R.param_type authority) (T.t2 T.int64 T.int64) in
      let row = T.t2 T.bool (T.option (T.t2 T.bool (Sql_type.Adapter.caqti projection))) in
      let read = R.create R.Direct (params,row,M.zero_or_more) (fun dialect ->
        let open Caqti.Template.Query in
        let authority_sql = concat (R.queries authority dialect) in
        (* The inner lateral query depends on a proved binding, and LIMIT
           keeps it from being flattened into an unconstrained relation scan. *)
        concat [lit "WITH observed AS MATERIALIZED ("; authority_sql;
          lit {|), approved AS MATERIALIZED (
            SELECT tenant_id FROM observed WHERE login_oid=|}; param 6;
          lit {| AND (SELECT count(*) FROM observed)=1)
          SELECT EXISTS (SELECT FROM approved), scoped.*
          FROM (VALUES (true)) AS singleton(present)
          LEFT JOIN LATERAL (
            SELECT matched.* FROM approved a CROSS JOIN LATERAL (SELECT true, |};
          lit (String.concat ", " columns ^ " FROM " ^ relation ^ " AS " ^ Identifier.quoted alias);
          lit (" WHERE " ^ qualify tenant ^ "=a.tenant_id AND " ^ qualify id ^ "=");
          param 7; lit " LIMIT 2) matched) scoped ON true"]) in
      Ok {layout;read}
    with Invalid_argument _ -> Error Error.Invalid_config

  let run_fenced pair f =
    Result.map (function
      | Read_router.Fenced (value, fence) -> Fenced (value,fence)
      | Read_router.Committed_without_fence value -> Committed_without_fence value)
      (Unit_of_work.run_fenced pair.writer (fun work ->
        Result.bind (Work.with_tenant pair.writer_binding work (fun _ -> Ok ())) (fun () -> f work)))

  let find_opt_after pair fence lookup id =
    let reader = pair.reader in
    if lookup.layout <> reader.layout then Error (Read_router.Read_failed Error.Invalid_config)
    else
      let admitted_identity = match reader.endpoint with Admitted _ -> true | Local _ -> false in
      let parameters = Tenant.authority_parameters ~login:reader.login ~tenant_id:reader.tenant_id reader.layout in
      Read_router.read_after ~recheck_lineage:true ~admitted_identity pair.writer.approved fence (fun session ->
      let ( let* ) = Result.bind in
      (* Pin the approved relation before sampling its catalog and policy.
         SELECT of the declared ID with LIMIT 0 takes AccessShare and works
         with a column grant. The following statements get fresh snapshots. *)
      let* () = Tenant.pin_layout session reader.pin in
      let* () = Tenant.authorize_standby parameters ~tenant_id:reader.tenant_id ~login_oid:reader.login_oid session in
      let* rows = execute session (fun connection ->
        let module D = (val connection : Caqti_eio.CONNECTION) in
        D.collect_list lookup.read (parameters,(reader.login_oid,id))) in
      match rows with
      | [false,None] -> Error Error.Unsafe_role
      | [true,None] -> Ok None
      | [true,Some (true,row)] -> Ok (Some row)
      | _ -> Error Error.Invalid_data)
end

module Portable_adapter = struct
  type seek = Query.Adapter.cursor_seek = After of string | Before of string
  type 'r source = {
    context : string list;
    backward_statement : string;
    navigate : seek option -> ('r list * string option * string option, Error.t) result;
  }

  let max_position_bytes = Query.Adapter.max_cursor_position_bytes
  let endpoint pool =
    let authority = database_authority pool in
    let user = Option.value ~default:"" (Uri.get_query_param pool.config.uri "user") in
    [authority.socket_directory; authority.port; authority.database; user]
  let source ~context layout params run =
    let navigate seek = run (fun session ->
      let ( let* ) = Result.bind in
      let scope = Query.Adapter.page_scope () in
      let* cursor = Query.Adapter.cursor_navigation ~scope layout params seek in
      let* window = scoped_navigate ~scope ?cursor session layout params in
      Query.Adapter.cursor_window layout window) in
    {context;backward_statement=Query.Adapter.cursor_backward_statement layout;navigate}

  let public pool layout params callback =
    Result.bind (Query.Adapter.cursor_context layout params) (fun shape ->
      callback (source ~context:("public" :: endpoint pool @ shape) layout params (use pool)))

  let tenant (binding : Tenant.binding) layout params callback =
    let values = binding.tenant_id,params in
    Result.bind (Query.Adapter.cursor_context layout values) (fun shape ->
      Tenant.run binding (fun access ->
        let table = Query.Adapter.page_table layout in
        Tenant.with_table access table (fun _ tenant ->
          let context = ["tenant"; binding.login; Int64.to_string access.login_oid; Int64.to_string tenant]
            @ endpoint binding.pool @ shape in
          let run query = Tenant.with_table access table (fun session _ -> query session) in
          callback (source ~context layout values run))))
  let context source = source.context
  let backward_statement source = source.backward_statement
  let navigate source seek = source.navigate seek
  let read source after =
    Result.map (fun (items,_,next) -> items,next) (navigate source (Option.map (fun bytes -> After bytes) after))
end

module Adapter = struct
  let exec session query params = execute session (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in D.exec query params)
  let find session query params = execute session (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in D.find query params)
  let collect session query params = execute session (fun connection ->
    let module D = (val connection : Caqti_eio.CONNECTION) in D.collect_list query params)
end

module Relations = struct
  type binding = {pool:pool;models:Relation.Adapter.allowlist}
  type access = {session:runtime session;models:Relation.Adapter.allowlist;tenant:int64 option;actor:int64 option;
    owner:Eio.Private.Fiber_context.t;live:bool Atomic.t;limit:int;mutable used:int;mutable entered:bool}
  let bind ~pool models = Result.map (fun models -> {pool;models}) (Relation.Adapter.public_models models)
  let budget n = n>=1 && n<=32
  let scope ~max_queries models ~tenant ~actor session callback =
    let live=Atomic.make true in
    let access={session;models;tenant;actor;owner=Effect.perform Eio.Private.Effects.Get_context;live;limit=max_queries;used=0;entered=false} in
    Fun.protect ~finally:(fun () -> Atomic.set live false) (fun () -> callback access)
  let read_only = command "BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY"
  let read ~max_queries binding callback =
    if not (budget max_queries) then Error Error.Invalid_config
    else if live_transactions ()<>[] then Error Error.Nested_transaction
    else use binding.pool (fun session -> run_transaction read_only session (fun () ->
      scope ~max_queries binding.models ~tenant:None ~actor:None session callback))
  let opened a = Atomic.get a.live && a.session.domain=Domain.self () &&
    a.owner==Effect.perform Eio.Private.Effects.Get_context && session_open a.session
  let queries_used a = if opened a then Ok a.used else Error Error.Closed
  let guarded a f =
    if not (opened a) then Error Error.Closed
    else if a.entered then (a.session.lease.rollback_only <- true; Error Error.Concurrent_use)
    else if a.session.lease.rollback_only then Error Error.Rollback_only
    else begin
      a.entered <- true;
      Fun.protect ~finally:(fun () -> a.entered <- false) (fun () ->
        match f () with
        | Ok _ when a.session.lease.rollback_only -> Error Error.Rollback_only
        | Ok _ as result -> result
        | Error _ as result -> a.session.lease.rollback_only <- true; result
        | exception exn -> a.session.lease.rollback_only <- true; raise exn)
    end
  let read_query a (Relation.Adapter.Read (query,params,finish)) =
    if a.session.lease.rollback_only then Error Error.Rollback_only
    else if a.used>=a.limit then Error Error.Busy
    else begin
      a.used <- a.used+1;
      Result.bind (execute a.session (fun connection ->
        let module D=(val connection:Caqti_eio.CONNECTION) in D.collect_list query params)) finish
    end
  let select_parents a filter params = guarded a (fun () ->
    Result.bind (Relation.Adapter.prepare_parents_for_database a.models ~database:a.session.page_scope
      ~tenant:a.tenant ~actor:a.actor filter params) (read_query a))
  let eager a edge keys = guarded a (fun () ->
    match Relation.Adapter.prepare_for_database a.models ~database:a.session.page_scope ~tenant:a.tenant ~actor:a.actor edge keys with
    | Error _ as e -> e
    | Ok None -> Ok []
    | Ok (Some query) -> read_query a query)
  let polymorphic a cases keys = guarded a (fun () ->
    Result.bind (Relation.Adapter.prepare_cases_for_database a.models ~database:a.session.page_scope ~tenant:a.tenant ~actor:a.actor cases keys) (fun queries ->
      if List.compare_length_with queries (a.limit-a.used)>0 then Error Error.Busy else
      let rec run rows = function
        | [] -> Relation.Adapter.combine keys rows
        | query::rest -> Result.bind (read_query a query) (fun result -> run (result::rows) rest) in
      run [] queries))
  let load a edge key =
    match eager a edge [key] with Ok [_,value] -> Ok value | Ok _ -> Error Error.Invalid_data | Error _ as e -> e
end

module Model_changes = struct
  module Change = Relation.Change
  type ('s,'t,'v) binding = {pool:pool; operation:('s,'t,'v) Change.t}
  let bind ~pool operation =
    match Change.Adapter.layouts operation with
    | None -> Ok {pool;operation}
    | Some _ -> Error Error.Invalid_config

  let ( let* ) = Result.bind
  let execute_change (session:runtime session) operation ~actor ~tenant ~source ~targets ~expected ~replacement =
    let* plan = Change.Adapter.prepare operation ~database:session.page_scope ~actor ~tenant
      ~source ~targets ~expected ~replacement in
    let* locked = Adapter.collect session plan.lock plan.keys in
    let count = List.length plan.requested in
    if List.length locked > count || List.sort_uniq Int64.compare locked <> locked then Error Error.Invalid_data
    else if locked <> plan.requested then Error Error.Not_found
    else
      let state () = Adapter.find session plan.state plan.values in
      let* total,previous,already = state () in
      if total <> count then Error Error.Invalid_data
      else if already = count then Ok (Change.Already_at_value count)
      else if previous <> count then Error Error.Conflict
      else
        let* updated = execute session (fun connection ->
          let module D = (val connection:Caqti_eio.CONNECTION) in
          D.exec_with_affected_count plan.update plan.values) in
        if updated <> count then Error Error.Conflict else
        let* total,_,now = state () in
        if total = count && now = count then Ok (Change.Changed count) else Error Error.Conflict

  let apply binding ~source ~targets ~expected ~replacement =
    if live_transactions () <> [] then Error Error.Nested_transaction else
    use binding.pool (fun session -> transaction_at Read_committed session (fun () ->
      execute_change session binding.operation ~actor:None ~tenant:None ~source ~targets ~expected ~replacement))
end

module Versioned = struct
  module V = Versioned_model
  type ('m,'v) binding = {pool:pool; model:('m,'v) V.t; hooks:(Unit_of_work.t,'m,'v) V.hooks}
  let bind ~pool ?(hooks=V.no_hooks) model =
    match V.Adapter.layout model with None -> Ok {pool;model;hooks} | Some _ -> Error Error.Invalid_config

  let run ?work binding callback =
    let guarded work = Work.guard ~pool:binding.pool work (fun () ->
      let io = {V.Adapter.rows=(fun request params -> Work.with_access ~pool:binding.pool work
        (fun session -> Adapter.collect session request params))} in
      let scope = V.Adapter.scope ~database:binding.pool.page_scope ~actor:None ~tenant:None in
      callback io scope work) in
    match work with Some work -> guarded work | None -> Unit_of_work.run (unit_of_work binding.pool) guarded

  let find_with_visibility ?work ?scope ~visibility binding key =
    run ?work binding (fun io authority _ -> V.Adapter.find ?scope io authority binding.model visibility key)
  let find ?work ?scope binding key = find_with_visibility ?work ?scope ~visibility:V.Live binding key
  let find_projected ?work ?scope binding projection key =
    run ?work binding (fun io authority _ -> V.Adapter.find_projected ?scope io authority binding.model projection key)
  let restore ?work binding old =
    run ?work binding (fun io scope _ -> V.Adapter.restore io scope binding.model old)
  let force_delete ?work binding old =
    run ?work binding (fun io scope _ -> V.Adapter.force_delete io scope binding.model old)
  let mutate ?work binding change = run ?work binding (fun io scope work ->
    V.Adapter.mutate io scope binding.model binding.hooks work change)
end

module Shared_tenant = struct
  module Layout = Schema.Tenant_v1
  type credentials = {data:pool;issuer:pool}
  type target = {layout:Layout.t; relation:string; pin:(unit,int64,M.zero_or_more) R.t}
  type binding = {credentials:credentials;target:target}
  type relations = {credentials:credentials;models:Relation.Adapter.allowlist;targets:target list}
  type read
  type change
  type authority_identity = { deployment : string; data_role : int64; issuer_role : int64 }
  type 'mode access = {
    session:runtime session; tenant:int64; layout:Schema.Tenant_v1.t;
    actor:int64; authority_identity:authority_identity; endpoint:string list;
    owner:Eio.Private.Fiber_context.t; live:bool Atomic.t;
  }
  let ( let* ) = Result.bind
  let same_database a b = Config.same_database a.config b.config
  let credentials ~data ~issuer =
    if data != issuer && same_database data issuer &&
       data.config.dedicated_login = Some "framework_tenant_shared" &&
       issuer.config.dedicated_login = Some "framework_tenant_issuer" &&
       Config.directory_allowed data.config && Config.directory_allowed issuer.config
    then Ok {data;issuer} else Error Error.Invalid_config
  let target layout =
    {layout;relation=Query.Adapter.table_sql (Layout.table layout);pin=Tenant.pin_request layout}

  let ordered_targets layouts =
    List.map target layouts |> List.sort (fun a b -> String.compare a.relation b.relation)

  let bind ~data ~issuer layout =
    let* credentials = credentials ~data ~issuer in Ok {credentials;target=target layout}
  let bind_relations ~data ~issuer models =
    let* models,layouts=Relation.Adapter.tenant_models models in
    let* credentials=credentials ~data ~issuer in Ok {credentials;models;targets=ordered_targets layouts}

  let context = request T.unit (T.t2 (T.t3 T.string T.int T.string) T.int64) M.zero_or_one
    {|SELECT d.instance::text, pg_catalog.pg_backend_pid(), pg_catalog.pg_current_xact_id()::text,
        SESSION_USER::pg_catalog.regrole::pg_catalog.oid::bigint
      FROM fw_shared.context() AS d(instance) WHERE d.instance IS NOT NULL AND SESSION_USER=CURRENT_USER|}

  let issue = R.create R.Direct
    (T.t2 (T.t3 T.string T.int T.string) (T.t3 T.int64 T.int64 T.bool), T.t2 T.int T.int64, M.one)
    (fun _ -> let open Caqti.Template.Query in
      concat [lit "SELECT fw_shared.issue(";param 0;lit "::uuid,";param 1;lit "::integer,";
        param 2;lit "::xid8,";param 3;lit ",";param 4;lit ",";param 5;
        lit ")::integer, SESSION_USER::pg_catalog.regrole::pg_catalog.oid::bigint WHERE SESSION_USER=CURRENT_USER"])

  let check = R.create R.Direct (T.t5 T.bool T.string T.string T.string T.bool, T.int64, M.zero_or_one)
    (fun _ -> let open Caqti.Template.Query in
      concat [lit "SELECT s.tenant FROM fw_shared.current_tenant(";param 0;
        lit ") AS s(tenant) JOIN pg_catalog.pg_class c ON c.oid=pg_catalog.to_regclass(";
        param 1;lit ") WHERE s.tenant IS NOT NULL AND c.relkind::text=(CASE WHEN ";param 4;
        lit {| THEN 'p' ELSE 'r' END) AND c.relrowsecurity AND c.relforcerowsecurity
          AND NOT pg_catalog.pg_has_role(CURRENT_USER,c.relowner,'USAGE')
          AND NOT pg_catalog.has_table_privilege(CURRENT_USER,c.oid,'TRUNCATE,REFERENCES,TRIGGER')
          AND NOT pg_catalog.has_column_privilege(CURRENT_USER,c.oid,|};param 2;
        lit ",'INSERT,UPDATE') AND NOT pg_catalog.has_column_privilege(CURRENT_USER,c.oid,";
        param 3;lit {|,'UPDATE')
          AND 4=(SELECT count(*) FROM pg_catalog.pg_policy p WHERE p.polrelid=c.oid AND NOT p.polpermissive
            AND p.polroles=ARRAY[0::oid] AND (p.polname,p.polcmd,p.polqual IS NOT NULL,p.polwithcheck IS NOT NULL) IN
            (('fw_shared_all','*',true,true),('fw_shared_insert','a',false,true),
             ('fw_shared_update','w',true,true),('fw_shared_delete','d',true,false)))|}])

  let authorized changing binding targets work ~verified_actor ~tenant callback =
    Work.guard ~pool:binding.data work (fun () ->
      if verified_actor<=0L || tenant<=0L then Error Error.Invalid_data else
      Work.with_access ~pool:binding.data work (fun session ->
        let* target = execute session (fun connection ->
          let module D = (val connection : Caqti_eio.CONNECTION) in D.find_opt context ()) in
        match target with
        | None -> Error Error.Unsafe_role
        | Some (((deployment, _, _) as target), data_role) ->
            let* slot, issuer_role = use binding.issuer (fun issuer -> transaction_at Read_committed issuer (fun () ->
              execute issuer (fun connection ->
                let module D = (val connection : Caqti_eio.CONNECTION) in
                D.find issue (target,(verified_actor,tenant,changing))))) in
            if slot=0 then Error Error.Busy
            else if slot<0 || data_role<=0L || issuer_role<=0L then Error Error.Unsafe_role else
            let verify (target:target) =
              let layout = target.layout in
              let* found = execute session (fun connection ->
                let module D = (val connection : Caqti_eio.CONNECTION) in
                D.find_opt check (changing,target.relation,Layout.identity_name layout,
                                  Layout.tenant_name layout,Layout.is_partitioned layout)) in
              if found=Some tenant then Ok () else Error Error.Not_found in
            let rec each operation = function
              | [] -> Ok ()
              | target::rest -> let* () = operation target in each operation rest in
            let* () = each verify targets in
            (* Pin every declared relation in the bind-time order. Fresh Read
               Committed checks then see any conflicting DDL that won first. *)
            let* () = each (fun target -> Tenant.pin_layout session target.pin) targets in
            let* () = each verify targets in
            callback session {deployment;data_role;issuer_role}))
  let within changing (binding:binding) work ~verified_actor ~tenant callback =
    authorized changing binding.credentials [binding.target] work ~verified_actor ~tenant (fun session authority_identity ->
      let live=Atomic.make true in
      let access={session;tenant;layout=binding.target.layout; actor=verified_actor;
        authority_identity; endpoint=Portable_adapter.endpoint binding.credentials.data;
        owner=Effect.perform Eio.Private.Effects.Get_context;live} in
      Fun.protect ~finally:(fun () -> Atomic.set live false) (fun () -> callback access))
  let with_relations ~max_queries (binding:relations) work ~verified_actor ~tenant callback =
    if not (Relations.budget max_queries) then Error Error.Invalid_config else
    authorized false binding.credentials binding.targets work ~verified_actor ~tenant (fun session _ ->
      Relations.scope ~max_queries binding.models ~tenant:(Some tenant) ~actor:(Some verified_actor) session callback)
  type ('s,'t,'v) change_set = {authority:credentials; protected:target list;
                                  operation:('s,'t,'v) Relation.Change.t}
  let bind_change ~data ~issuer operation =
    match Relation.Change.Adapter.layouts operation with
    | None | Some [] -> Error Error.Invalid_config
    | Some protected -> let* authority = credentials ~data ~issuer in Ok {authority;protected=ordered_targets protected;operation}
  let with_change_set binding work ~verified_actor ~tenant ~source ~targets ~expected ~replacement =
    authorized true binding.authority binding.protected work ~verified_actor ~tenant (fun session _ ->
      Model_changes.execute_change session binding.operation ~actor:(Some verified_actor) ~tenant:(Some tenant)
        ~source ~targets ~expected ~replacement)
  module V = Versioned_model
  type ('m,'v) versioned = {authority:binding; model:('m,'v) V.t; hooks:(change access,'m,'v) V.hooks}
  let bind_versioned ~data ~issuer ?(hooks=V.no_hooks) model =
    match V.Adapter.layout model with
    | None -> Error Error.Invalid_config
    | Some layout -> let* authority = bind ~data ~issuer layout in Ok {authority;model;hooks}
  let versioned_context access actor =
    let io = {V.Adapter.rows=(fun q p -> Adapter.collect access.session q p)} in
    let scope = V.Adapter.scope ~database:access.session.page_scope ~actor:(Some actor) ~tenant:(Some access.tenant) in
    io,scope
  let versioned_find_with_visibility ?scope ~visibility binding work ~verified_actor ~tenant key =
    within false binding.authority work ~verified_actor ~tenant (fun access ->
      let io,authority = versioned_context access verified_actor in
      V.Adapter.find ?scope io authority binding.model visibility key)
  let versioned_find ?scope binding work ~verified_actor ~tenant key =
    versioned_find_with_visibility ?scope ~visibility:V.Live binding work ~verified_actor ~tenant key
  let versioned_find_projected ?scope binding work ~verified_actor ~tenant projection key =
    within false binding.authority work ~verified_actor ~tenant (fun access ->
      let io,authority = versioned_context access verified_actor in
      V.Adapter.find_projected ?scope io authority binding.model projection key)
  let versioned_maintain operation binding work ~verified_actor ~tenant old =
    within true binding.authority work ~verified_actor ~tenant (fun access ->
      let io,scope = versioned_context access verified_actor in operation io scope binding.model old)
  let versioned_restore binding = versioned_maintain V.Adapter.restore binding
  let versioned_force_delete binding = versioned_maintain V.Adapter.force_delete binding
  let versioned_change binding work ~verified_actor ~tenant change =
    within true binding.authority work ~verified_actor ~tenant (fun access ->
      let io,scope = versioned_context access verified_actor in
      V.Adapter.mutate io scope binding.model binding.hooks access change)
  let with_read binding = within false binding
  let with_change binding = within true binding
  let with_sources a sources f =
    if not (Atomic.get a.live) || a.session.domain<>Domain.self () ||
       a.owner != Effect.perform Eio.Private.Effects.Get_context then Error Error.Closed
    else if sources <> [Schema.Tenant_v1.table a.layout] then begin
      a.session.lease.rollback_only <- true; Error Error.Invalid_config
    end else f a.session

  let with_table access table f = with_sources access [table] f
  type quota_identity = read access
  let quota_identity access = access

  let with_quota_key (identity : quota_identity) callback =
    if not (Atomic.get identity.live && session_open identity.session && on_owner_fiber identity.owner)
    then Error Error.Closed
    else
      let namespace = identity.authority_identity.deployment in
      (* PostgreSQL projects the authority UUID in canonical text form.
         Delimit the local bigint so different domains cannot alias. *)
      if String.length namespace <> 36 || identity.tenant <= 0L then Error Error.Invalid_data
      else callback (namespace ^ ":" ^ Int64.to_string identity.tenant)

  let cursor (access : read access) ~policy ~account_generation ~credential_revision layout params callback =
    let table = Query.Adapter.page_table layout in
    with_table access table (fun _ ->
      let values = access.tenant,params in
      let* shape = Query.Adapter.cursor_context layout values in
      let authority = access.authority_identity in
      let scope = ["shared-account"; policy; authority.deployment; Int64.to_string authority.data_role;
        Int64.to_string authority.issuer_role; Int64.to_string access.actor; Int64.to_string access.tenant;
        Int64.to_string account_generation; Int64.to_string credential_revision] @ access.endpoint @ shape in
      callback (Portable_adapter.source ~context:scope layout values (with_table access table)))

  let apply operation a statement rest =
    with_sources a (Query.Adapter.sources statement) (fun session -> operation session statement (a.tenant,rest))
  let find_opt a q = apply find_opt a (Query.Adapter.read_statement q)
  let collect a q = apply collect a (Query.Adapter.read_statement q)
  let nearest_vector access approval plan value =
    let table = Vector.Adapter.table (Vector.Adapter.search_column plan) in
    with_table access table (fun session ->
      let name = Identifier.make (Schema.Tenant_v1.tenant_name access.layout) in
      vector_nearest session approval plan ~tenant:(Some (name,access.tenant)) value)
  let insert_batch access batch rows = with_table access (Query.Adapter.batch_table batch) (fun session ->
    tenant_insert_batch session access.layout access.tenant batch rows)
  let upsert_batch access batch rows = with_table access (Query.Adapter.upsert_table batch) (fun session ->
    tenant_upsert_batch session access.layout access.tenant batch rows)
  let update_batch access batch keys params =
    with_table access (table_of_batch_key (Query.Adapter.batch_update_key batch)) (fun session ->
      tenant_update_batch session access.layout access.tenant batch keys params)
  let delete_batch access batch keys =
    with_table access (table_of_batch_key (Query.Adapter.batch_delete_key batch)) (fun session ->
      tenant_delete_batch session access.layout access.tenant batch keys)
  let insert a q = apply find a q
  let find a q = apply find a (Query.Adapter.read_statement q)
  let exec a q = apply exec a q
end
