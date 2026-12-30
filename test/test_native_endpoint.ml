open Framework_db
module P = Postgres

let get = function Ok value -> value | Error error -> Alcotest.fail (Error.message error)

let expect_error expected = function
  | Error actual -> Alcotest.(check string) "database error" (Error.message expected) (Error.message actual)
  | Ok _ -> Alcotest.fail "expected database failure"

let with_connection config f =
  Eio_main.run (fun env -> P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config f)

let runtime () = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ())

let raw_connect uri =
  Eio_main.run (fun env -> Eio.Switch.run (fun sw ->
    Result.map (fun _ -> ()) (Caqti_eio_unix.connect ~sw ~stdenv:(env :> Caqti_eio.stdenv) uri)))

let private_driver_scheme () =
  let uri = Uri.of_string (Sys.getenv "FRAMEWORK_TEST_APP_URI") in
  let query = Uri.query uri in
  List.iter (fun scheme ->
    match raw_connect (Uri.make ~scheme ~query ()) with
    | Error (`Load_failed _) -> ()
    | _ -> Alcotest.fail "driver registered an ordinary PostgreSQL scheme")
    ["postgres"; "postgresql"]

let noncanonical_native_uri () =
  let socket_dir = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let params = ["dbname", ["framework_test"]; "user", ["framework_app"]] in
  let rejected query =
    let uri = Uri.make ~scheme:"framework-postgresql" ~query () in
    match raw_connect uri with
    | Error (`Connect_rejected _) -> ()
    | _ -> Alcotest.fail "driver accepted a URI outside its Unix-socket contract"
  in
  List.iter rejected [
    ("host", ["@" ^ socket_dir]) :: params;
    ("host", [socket_dir ^ "," ^ socket_dir]) :: params;
    ("host", [socket_dir]) :: ("hostaddr", [""]) :: params;
    ("host", [socket_dir]) :: ("host", [socket_dir]) :: params;
  ]

(* The driver's endpoint check is pure and precedes libpq; Connect_rejected is
   produced only there, so each refusal happens before any connection attempt. *)
let native_tcp_variants () =
  let socket = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let login = "dbname=framework_test&user=framework_app" in
  let prefix = "framework-postgresql:?" in
  let rejected (label, uri) =
    match raw_connect (Uri.of_string uri) with
    | Error (`Connect_rejected _) -> ()
    | _ -> Alcotest.failf "driver did not refuse %s before connecting: %s" label uri
  in
  let with_host host = prefix ^ "host=" ^ host ^ "&" ^ login in
  let variants = [
    "IPv4 host parameter", with_host "127.0.0.1";
    "IPv4 authority", "framework-postgresql://127.0.0.1?" ^ login;
    "IPv6 authority", "framework-postgresql://[::1]?" ^ login;
    "IPv6 host parameter", with_host "::1";
    "localhost", with_host "localhost";
    "percent-encoded IPv4", with_host "%31%32%37.0.0.1";
    "socket then TCP list", with_host (socket ^ ",127.0.0.1");
    "TCP then socket list", with_host ("127.0.0.1," ^ socket);
    "hostaddr beside socket", with_host (socket ^ "&hostaddr=127.0.0.1");
    "hostaddr alone", prefix ^ "hostaddr=127.0.0.1&" ^ login;
    "uppercase HOST beside socket", with_host (socket ^ "&HOST=127.0.0.1");
    "mixed-case HostAddr beside socket", with_host (socket ^ "&HostAddr=127.0.0.1");
    "service beside socket", with_host (socket ^ "&service=fixture");
    "no host", prefix ^ login;
    "empty host", with_host "";
  ] in
  List.iter rejected variants;
  (* With no host the driver still refuses rather than let libpq fall back to
     PGHOST or PGHOSTADDR. *)
  let ambient = ["PGHOST", "127.0.0.1"; "PGHOSTADDR", "127.0.0.1"] in
  List.iter (fun (key, value) -> Unix.putenv key value) ambient;
  Fun.protect ~finally:(fun () -> List.iter (fun (key, _) -> Unix.putenv key "") ambient) (fun () ->
    List.iter rejected ["no host with ambient TCP", prefix ^ login; "empty host with ambient TCP", with_host ""])

(* The query form a configuration hands the driver, with only the host made
   TCP. A loopback listener on the named port shows libpq never ran: a
   connection attempt would leave a pending connection on it. *)
let bounded_connect uri =
  Eio_main.run (fun env -> Eio.Switch.run (fun sw ->
    match Eio.Time.with_timeout (Eio.Stdenv.clock env) 10.0 (fun () ->
      Ok (Result.map (fun _ -> ()) (Caqti_eio_unix.connect ~sw ~stdenv:(env :> Caqti_eio.stdenv) uri))) with
    | Ok result -> result
    | Error `Timeout -> Alcotest.failf "connection attempt still running after 10 s: %s" (Uri.to_string uri)))

let native_tcp_host_before_libpq () =
  let listener = Unix.socket Unix.PF_INET Unix.SOCK_STREAM 0 in
  Fun.protect ~finally:(fun () -> Unix.close listener) (fun () ->
    Unix.setsockopt listener Unix.SO_REUSEADDR true;
    Unix.bind listener (Unix.ADDR_INET (Unix.inet_addr_loopback, 0));
    Unix.listen listener 8;
    Unix.set_nonblock listener;
    let port = match Unix.getsockname listener with
      | Unix.ADDR_INET (_, port) -> port | Unix.ADDR_UNIX _ -> Alcotest.fail "listener has no port" in
    let params sslmode = ["port", [string_of_int port]; "dbname", ["framework_test"]; "user", ["framework_app"];
      "sslmode", [sslmode]; "connect_timeout", ["5"]; "application_name", ["framework_runtime"];
      "notice_processing", ["quiet"]] in
    let untouched label =
      match Unix.accept listener with
      | client, _ -> Unix.close client; Alcotest.failf "a TCP connection reached the loopback listener (%s)" label
      | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK), _, _) -> () in
    List.iter (fun (host, sslmode) ->
      let query = ("host", [host]) :: params sslmode in
      (match bounded_connect (Uri.make ~scheme:"framework-postgresql" ~query ()) with
       | Error (`Connect_rejected _) -> ()
       | Error _ -> Alcotest.failf "driver failed host %s with something other than Connect_rejected" host
       | Ok () -> Alcotest.failf "driver connected to host %s" host);
      untouched host)
      ["127.0.0.1", "disable"; "localhost", "disable"; "127.0.0.1", "verify-full"; "localhost", "verify-full"];
    (* sslmode=verify-full beside a socket host reaches libpq, which tries only
       the (absent) Unix socket in an owned empty directory and opens no TCP. *)
    let root = Filename.temp_dir "fw-pg-nosock-" "" in
    Fun.protect ~finally:(fun () -> Sys.rmdir root) (fun () ->
      Unix.chmod root 0o700;
      (match bounded_connect (Uri.make ~scheme:"framework-postgresql"
                                ~query:(("host", [root]) :: params "verify-full") ()) with
       | Ok () -> Alcotest.fail "connected through an empty socket directory"
       | Error _ -> ());
      untouched "sslmode=verify-full beside a socket host"))

let private_directory_recheck () =
  let directory = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let root = Filename.dirname directory in
  let stat = Unix.lstat root in
  if Filename.dirname root <> "/tmp" || not (String.starts_with ~prefix:"fwpg-" (Filename.basename root))
     || Filename.basename directory <> "socket" || stat.st_kind <> Unix.S_DIR
     || stat.st_uid <> Unix.geteuid () || stat.st_perm land 0o077 <> 0
  then Alcotest.fail "expected a socket under the owned test root";
  let uri = Sys.getenv "FRAMEWORK_TEST_APP_URI" in
  let configs = [get (P.Config.runtime ~uri ()); get (P.Config.local_runtime ~user:"framework_app" ~uri ())] in
  let migration = get (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  Eio_main.run (fun env ->
    let stdenv = (env :> Caqti_eio.stdenv) in
    List.iter (fun config -> get (P.with_pool ~stdenv config (fun pool ->
      let borrow () = P.use pool (fun _ -> Ok ()) in
      get (borrow ());
      Fun.protect ~finally:(fun () -> Unix.chmod directory 0o700) (fun () ->
        Unix.chmod directory 0o750;
        expect_error Error.Invalid_config (borrow ());
        expect_error Error.Invalid_config (P.with_connection ~stdenv config (fun _ -> Ok ()));
        expect_error Error.Invalid_config (P.with_connection ~stdenv migration (fun _ -> Ok ())));
      borrow ()))) configs)

let ambient_hostaddr () =
  Unix.putenv "PGHOSTADDR" "invalid-numeric-address";
  Fun.protect ~finally:(fun () -> Unix.putenv "PGHOSTADDR" "") (fun () ->
    get (with_connection (runtime ()) (fun _ -> Ok ())))

let ambient_port () =
  Unix.putenv "PGPORT" "invalid-port";
  Fun.protect ~finally:(fun () -> Unix.putenv "PGPORT" "") (fun () ->
    get (with_connection (runtime ()) (fun _ -> Ok ())))

let ambient_options () =
  Unix.putenv "PGOPTIONS" "-c framework_invalid_test_value";
  Fun.protect ~finally:(fun () -> Unix.putenv "PGOPTIONS" "") (fun () ->
    get (with_connection (runtime ()) (fun _ -> Ok ())))

let ambient_service_file () =
  (* This test runs last because an empty PGSERVICE still selects a service. *)
  let service_file = Filename.temp_file "fwpg-service-" ".conf" in
  Fun.protect ~finally:(fun () -> Sys.remove service_file) (fun () ->
    let out = open_out service_file in
    Fun.protect ~finally:(fun () -> close_out out) (fun () -> output_string out "[fixture]\n");
    Unix.putenv "PGSERVICEFILE" service_file;
    let config = runtime () in
    let connect () = with_connection config (fun _ -> Ok ()) in
    let with_service_file = connect () in
    Unix.putenv "PGSERVICE" "fixture";
    expect_error Error.Database (connect ());
    expect_error Error.Database with_service_file)

let null_query row =
  let open Caqti.Template in
  Request.create Request.Direct (Row_type.unit, row, Row_mult.one)
    (fun _ -> Query.lit "SELECT NULL::text")

let required_null () =
  let config = get (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let required = null_query Caqti.Template.Row_type.string in
  expect_error Error.Invalid_data (with_connection config (fun session -> P.Adapter.find session required ()))

let optional_null () =
  let config = get (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let optional = null_query Caqti.Template.Row_type.(option string) in
  let value = get (with_connection config (fun session -> P.Adapter.find session optional ())) in
  Alcotest.(check (option string)) "optional SQL null" None value

let fixture_environment () =
  let check_env key expected = Alcotest.(check bool) key true (Sys.getenv_opt key = Some expected) in
  check_env "FRAMEWORK_DATABASE_URL" (Sys.getenv "FRAMEWORK_TEST_APP_URI");
  check_env "FRAMEWORK_MIGRATION_DATABASE_URL" (Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI");
  check_env "FRAMEWORK_ENV" "test"

let () =
  let open Alcotest in
  run "native PostgreSQL" [
    "connection", [
      test_case "registers only the private scheme" `Quick private_driver_scheme;
      test_case "checks the endpoint again at the native boundary" `Quick noncanonical_native_uri;
      test_case "refuses every TCP form at the native boundary" `Quick native_tcp_variants;
      test_case "refuses a TCP host before libpq runs" `Quick native_tcp_host_before_libpq;
      test_case "rechecks private directory on checkout and connect" `Quick private_directory_recheck;
      test_case "ignores ambient host address" `Quick ambient_hostaddr;
      test_case "ignores ambient port" `Quick ambient_port;
      test_case "ignores ambient startup options" `Quick ambient_options;
    ];
    "decoding", [
      test_case "rejects SQL null for required text" `Quick required_null;
      test_case "decodes SQL null for optional text" `Quick optional_null;
    ];
    "fixture", [test_case "uses owned database URLs" `Quick fixture_environment];
    "libpq services", [test_case "rejects ambient service configuration" `Quick ambient_service_file];
  ]
