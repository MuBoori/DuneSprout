open Framework_db
module P = Postgres
let get = function Ok x -> x | Error e -> failwith (Error.message e)
let expect e = function Error v when e = v -> () | _ -> failwith "unexpected database outcome"
let text = Sql_type.text ~max_bytes:128 ()
let table = Query.table "fw_driver_test"
let id = Query.column table "id" Sql_type.int
let body = Query.column table "body" text
let select = Query.find table ~params:(Sql_type.scalar Sql_type.int) (Query.field body)
    ~where:(Query.equal id (Query.param Sql_type.int))
let insert = Query.insert table ~params:(Sql_type.pair (Sql_type.scalar Sql_type.int) (Sql_type.scalar text))
    [Query.set id (Query.left (Query.param Sql_type.int));
     Query.set body (Query.right (Sql_type.scalar Sql_type.int) (Query.param text))] ~returning:(Query.field body)
let large = Sql_type.text ~max_bytes:60000 ()
let large_body = Query.column table "body" large
let large_insert = Query.insert table ~params:(Sql_type.pair (Sql_type.scalar Sql_type.int) (Sql_type.scalar large))
    [Query.set id (Query.left (Query.param Sql_type.int));
     Query.set large_body (Query.right (Sql_type.scalar Sql_type.int) (Query.param large))] ~returning:(Query.field large_body)
let update = Query.update table ~params:(Sql_type.scalar Sql_type.int)
    [Query.set id (Query.param Sql_type.int)] ~where:(Query.equal id (Query.param Sql_type.int))
let uri ?(port="5432") dir = let dbport = port in Uri.(make ~scheme:"postgresql" ~path:"/" ~query:["host",[dir];"user",["fw_driver"];
    "dbname",["postgres"]; "port",[dbport]] () |> to_string)
let with_pool env dir ?port ?(max_connections=1) f =
  let config = get (P.Config.runtime ~max_connections ~max_waiting:0 ~checkout_timeout:1.
    ~statement_timeout_ms:5000 ~lock_timeout_ms:4500 ~uri:(uri ?port dir) ()) in
  get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config f)

let with_helper ?(expect_kill=false) env config f =
  match Driver_transport.Qualification.with_endpoint env config f with
  | result, `Exited 0 when not expect_kill -> result
  | result, `Signaled signal when expect_kill && signal=Sys.sigkill -> result
  | _ -> failwith "private transport helper exited"

let first_frame =
  let fields = "user\000fw_driver\000database\000postgres\000\000" in
  let b = Bytes.create (8 + String.length fields) in
  Bytes.set_int32_be b 0 (Int32.of_int (Bytes.length b)); Bytes.set_int32_be b 4 196608l;
  Bytes.blit_string fields 0 b 8 (String.length fields); b

let raw dir f =
  let fd = Unix.socket ~cloexec:true Unix.PF_UNIX Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
    Unix.setsockopt_float fd Unix.SO_RCVTIMEO 2.; Unix.setsockopt_float fd Unix.SO_SNDTIMEO 2.;
    Unix.connect fd (Unix.ADDR_UNIX (Filename.concat dir ".s.PGSQL.5432")); f fd)

let send fd bytes =
  if Unix.write fd bytes 0 (Bytes.length bytes) <> Bytes.length bytes then failwith "partial fixture startup"
let recv_closed fd =
  let b = Bytes.create 1024 in
  let rec drain n = if n > 8192 then failwith "unexpected downstream data" else
    match Unix.read fd b 0 (Bytes.length b) with 0 -> n | k -> drain (n+k)
    | exception Unix.Unix_error (Unix.ECONNRESET,_,_) -> n in
  drain 0
let refused dir packet = raw dir (fun fd ->
    (try send fd packet with Unix.Unix_error ((Unix.EPIPE | Unix.ECONNRESET),_,_) -> ());
    if recv_closed fd <> 0 then failwith "unexpected downstream response")
let controls env dir =
  Eio.Process.run (Eio.Stdenv.process_mgr env) [Sys.executable_name; "foreign"; dir];
  let cancel = Bytes.make 16 '\000' in Bytes.set_int32_be cancel 0 16l;
  Bytes.set_int32_be cancel 4 80877102l; refused dir cancel;
  let ssl = Bytes.make 8 '\000' in Bytes.set_int32_be ssl 0 8l; Bytes.set_int32_be ssl 4 80877103l;
  refused dir ssl;
  raw dir (fun fd ->
    send fd first_frame;
    let b = Bytes.create 9 in
    let rec read at = if at < 9 then let n = Unix.read fd b at (9-at) in
      if n = 0 then failwith "missing auth" else read (at+n) in
    read 0;
    if Bytes.to_string b <> "R\000\000\000\008\000\000\000\000" then failwith "unverified auth";
    Unix.shutdown fd Unix.SHUTDOWN_SEND; ignore (recv_closed fd))

let payload = "O'Reilly; literal $1"
let select_marker pool =
  if get (P.use pool (fun s -> P.find_opt s select 1)) <> Some "marker" then failwith "marker"
let smoke env dir =
  controls env dir;
  with_pool env dir (fun pool ->
    select_marker pool;
    let value = get (P.use pool (fun s -> P.transaction s (fun () -> P.find s insert (2,payload)))) in
    if value <> payload || get (P.use pool (fun s -> P.find_opt s select 2)) <> Some payload then failwith "bound text";
    let fragmented = String.init 50000 (fun i -> Char.chr (33 + i mod 80)) in
    let returned = get (P.use pool (fun s -> P.find s large_insert (4,fragmented))) in
    if returned <> fragmented then failwith "fragmented bound value";
    let rolled = P.use pool (fun s -> P.transaction s (fun () ->
      ignore (get (P.find s insert (3,"rollback"))); Error Error.Invalid_data)) in
    expect Error.Invalid_data rolled;
    if get (P.use pool (fun s -> P.find_opt s select 3)) <> None then failwith "rollback";
    P.use pool (fun _ ->
      expect Error.Busy (P.use pool (fun _ -> failwith "saturated pool callback"));
      Ok ()));
  print_endline "typed_queries_rollback_pool_admission"

let benchmark ?port env dir =
  let now () = Int64.to_float (Mtime.to_uint64_ns (Eio.Time.Mono.now (Eio.Stdenv.mono_clock env))) /. 1e6 in
  let cold = Array.init 8 (fun _ -> let t=now () in with_pool env dir ?port (fun p -> select_marker p; Ok ()); now () -. t) in
  let warm = with_pool env dir ?port (fun p -> select_marker p;
    Ok (Array.init 48 (fun _ -> let t=now () in select_marker p; now () -. t))) in
  let stats a = Array.sort Float.compare a; a.(Array.length a / 2), a.((Array.length a * 95 - 1) / 100) in
  let c, cp = stats cold and w, wp = stats warm in
  Printf.printf "latency_ms cold_median=%.3f cold_p95=%.3f warm_median=%.3f warm_p95=%.3f\n%!" c cp w wp

let run env dir mode supervisor =
  match mode with
  | "smoke" -> smoke env dir
  | "bench" -> benchmark env dir
  | "cold_cancel" ->
      let reader = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
      let result = Eio.Time.with_timeout (Eio.Stdenv.clock env) 0.5 (fun () ->
        let (_ : unit) = with_pool env dir (fun p -> P.use p (fun _ -> Error Error.Invalid_data)) in Ok ()) in
      if result <> Error `Timeout then failwith "cold connect did not cancel";
      print_endline "cold_canceled";
      if Eio.Buf_read.line reader <> "continue" then failwith "missing cold cancellation control"
  | "challenge" -> with_pool env dir (fun p ->
      expect Error.Database (P.use p (fun _ -> failwith "unexpected authentication fallback")); Ok ());
      print_endline "challenge_refused"
  | "lifetime" -> with_pool env dir (fun p ->
      select_marker p; Eio.Time.sleep (Eio.Stdenv.clock env) 61.;
      expect Error.Database (P.use p (fun _ -> failwith "expired helper callback"));
      select_marker p; Ok ()); print_endline "session_lifetime_recovered"
  | "restart" -> with_pool env dir (fun p -> select_marker p; Ok ())
  | "crash" ->
      with_pool env dir (fun p -> select_marker p; Unix.kill supervisor Sys.sigkill;
        Eio.Time.sleep (Eio.Stdenv.clock env) 0.1;
        expect Error.Database (P.use p (fun _ -> failwith "dead helper callback")); Ok ())
  | "unsafe" ->
      let reader = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
      let proceed () = if Eio.Buf_read.line reader <> "continue" then failwith "missing control" in
      with_pool env dir (fun p ->
        select_marker p; Printf.printf "idle %d\n%!" supervisor; proceed ();
        expect Error.Unsafe_role (P.use p (fun _ -> failwith "unsafe checkout callback"));
        print_endline "denied"; proceed (); select_marker p; Ok ());
      print_endline "warm_role_revalidated"
  | "capacity" ->
      let reader = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
      raw dir (fun _ -> raw dir (fun _ -> raw dir (fun _ ->
        Printf.printf "pending %d\n%!" supervisor;
        if Eio.Buf_read.line reader <> "continue" then failwith "missing capacity control")));
      with_pool env dir (fun p -> select_marker p; Ok ());
      print_endline "capacity_recovered"
  | "commit" ->
      Printf.printf "supervisor %d\n%!" supervisor;
      with_pool env dir (fun pool ->
        let calls = ref 0 in
        let result = P.use pool (fun s -> P.transaction s (fun () ->
          incr calls; P.find s insert (9,"durable"))) in
        expect Error.Commit_unknown result;
        if !calls <> 1 then failwith "replay";
        Ok ());
      print_endline "commit_unknown_one_callback"
  | "cancel" ->
      with_pool env dir (fun pool ->
        select_marker pool;
        let started = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
        let canceled = Eio.Time.with_timeout (Eio.Stdenv.clock env) 0.4 (fun () ->
          ignore (get (P.use pool (fun s -> P.transaction s (fun () -> P.exec s update 1)))); Ok ()) in
        if canceled <> Error `Timeout then failwith "query did not cancel";
        let elapsed = Mtime.span started (Eio.Time.Mono.now (Eio.Stdenv.mono_clock env)) in
        if Mtime.Span.to_float_ns elapsed > 2e9 then failwith "late cancellation";
        select_marker pool; Ok ());
      print_endline "canceled_and_pool_recovered"
  | _ -> failwith "unknown fixture mode"

let () =
  match Array.to_list Sys.argv with
  | [_;"router";root;pport;sport;mode] -> Eio_main.run (fun env ->
      Router_probe.main env root (int_of_string pport) (int_of_string sport) mode)
  | [_;"foreign";dir] -> refused dir first_frame
  | [_;"direct";dir;port] -> Eio_main.run (fun env -> benchmark ~port env dir)
  | [_;dir;credentials;port;helper;mode] -> Eio_main.run (fun env ->
      let config = get (Driver_transport.create ~socket_directory:dir ~credential_directory:credentials
        ~port:(int_of_string port) ~helper) in
      if mode="untrusted_helper" then begin
        match Driver_transport.with_pool env config (fun _ -> failwith "unsafe helper callback") with
        | Driver_transport.Unavailable -> print_endline "untrusted_helper_refused"
        | _ -> failwith "unsafe helper admitted"
      end else if mode="separate_cleanup" then begin
        let reader = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
        match Driver_transport.with_pool env config (fun p ->
          select_marker p; print_endline "observed";
          if Eio.Buf_read.line reader <> "continue" then failwith "missing shutdown control"; Ok 7) with
        | Driver_transport.Finished (Ok 7, Failed) -> print_endline "application_result_preserved"
        | _ -> failwith "completion evidence lost"
      end else if mode="composition" then begin
        match Driver_transport.with_pool env config (fun p -> select_marker p; Ok ()) with
        | Driver_transport.Finished (Ok (), Clean) -> print_endline "typed_transport_scope"
        | _ -> failwith "private transport composition failed"
      end else begin
        with_helper ~expect_kill:(mode="crash") env config (run env dir mode);
        if mode="crash" then begin
          with_helper env config (run env dir "restart");
          print_endline "supervisor_crash_recovered"
        end
      end;
      if Sys.file_exists (Filename.concat dir ".s.PGSQL.5432") then failwith "stale socket")
  | _ -> exit 2
