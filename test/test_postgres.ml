open Framework_db
module P = Postgres

let get = function Ok value -> value | Error error -> Alcotest.fail (Error.message error)
let expect_error expected = function
  | Error actual -> Alcotest.(check string) "error" (Error.message expected) (Error.message actual)
  | Ok _ -> Alcotest.fail "expected database failure"
let app_uri () = Sys.getenv "FRAMEWORK_TEST_APP_URI"
let migration_uri () = Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI"
let counter = ref 0
let text = Sql_type.text ~max_bytes:256 ()

let admin_command sql =
  [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-X"; "-qAt"; "-v"; "ON_ERROR_STOP=1";
   "-h"; Sys.getenv "FRAMEWORK_TEST_SOCKET"; "-U"; "framework_admin"; "-d"; "framework_test"; "-c"; sql]
let admin env sql = Eio.Process.run (Eio.Stdenv.process_mgr env) (admin_command sql)

let with_case ?(max_connections = 4) ?(max_waiting = 16) ?(statement_timeout_ms = 2000) ?(lock_timeout_ms = 1000) f =
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  incr counter;
  let name = "test_notes_" ^ string_of_int !counter in
  let table = Query.table name in
  get (P.with_connection ~stdenv (get (P.Config.migration ~uri:(migration_uri ()) ())) (fun session ->
    P.schema session (Schema.create_table table [Schema.id "id"; Schema.column ~unique:true "body" text;
      Schema.column "active" Sql_type.bool; Schema.column "nickname" (Sql_type.option text)])));
  admin env ("GRANT SELECT, INSERT, UPDATE, DELETE ON public." ^ name ^ " TO framework_app; " ^
    "GRANT USAGE, SELECT ON SEQUENCE public." ^ name ^ "_id_seq TO framework_app");
  let id = Query.column table "id" Sql_type.int64 and body = Query.column table "body" text in
  let active = Query.column table "active" Sql_type.bool and nickname = Query.column table "nickname" (Sql_type.option text) in
  let row = Query.pair (Query.field id) (Query.pair (Query.field body) (Query.pair (Query.field active) (Query.field nickname))) in
  let params = Sql_type.pair (Sql_type.scalar text) (Sql_type.pair (Sql_type.scalar Sql_type.bool) (Sql_type.scalar (Sql_type.option text))) in
  let insert = Query.insert table ~params [Query.set body (Query.left (Query.param text));
    Query.set active (Query.right (Sql_type.scalar text) (Query.left (Query.param Sql_type.bool)));
    Query.set nickname (Query.right (Sql_type.scalar text) (Query.right (Sql_type.scalar Sql_type.bool) (Query.param (Sql_type.option text))))] ~returning:row in
  let find = Query.find table ~params:(Sql_type.scalar Sql_type.int64) row ~where:(Query.equal id (Query.param Sql_type.int64)) in
  let list = Query.select table ~params:Sql_type.unit row ~where:Query.all ~order_by:[Query.asc id] ~limit:10 in
  let update = Query.update table ~params:(Sql_type.pair (Sql_type.scalar text) (Sql_type.scalar Sql_type.int64))
      [Query.set body (Query.left (Query.param text))]
      ~where:(Query.equal id (Query.right (Sql_type.scalar text) (Query.param Sql_type.int64))) in
  let delete = Query.delete table ~params:(Sql_type.scalar Sql_type.int64) ~where:(Query.equal id (Query.param Sql_type.int64)) in
  let config = get (P.Config.runtime ~max_connections ~max_waiting ~checkout_timeout:0.2 ~statement_timeout_ms ~lock_timeout_ms ~uri:(app_uri ()) ()) in
  get (P.with_pool ~stdenv config (fun pool -> f env pool insert find list update delete))

let configuration () =
  List.iter (fun (version, accepted) -> Alcotest.(check bool) "server security baseline" accepted
    (P.Config.supported_server_version version))
    [150014,false; 150020,true; 160015,false; 160016,true; 170012,true; 180007,true; 190000,true; 200000,false];
  List.iter (fun uri -> expect_error Error.Invalid_config (P.Config.runtime ~uri ()))
    ["sqlite3:data.db"; "postgresql:///implicit"; "postgresql://user@localhost/db";
     "postgresql://user@localhost/db?sslmode=disable";
     "postgresql://user@localhost/db?sslmode=verify-full&options=-c%20statement_timeout=0"];
  (* A conventional verified TLS session does not prove PQ key exchange or
     exclude RSA certificates. TCP is unavailable until that is qualified. *)
  expect_error Error.Invalid_config (P.Config.runtime ~uri:"postgresql://user@example.com/db?sslmode=verify-full" ());
  expect_error Error.Invalid_config (P.Config.runtime ~max_connections:0 ~uri:(app_uri ()) ())

(* Every TCP or ambient-default endpoint form is refused by the pure
   configuration constructors, which take no Eio environment and so cannot
   open a socket. The private directory is created here, so this case needs no
   running server. Each variant differs from an accepted control only in its
   TCP element, so the directory check alone cannot explain the refusal. *)
let tcp_refusal_variants () =
  let root = Filename.temp_dir "fw-pg-tcp-" "" in
  let socket = Filename.concat root "socket" in
  Sys.mkdir socket 0o700;
  Fun.protect ~finally:(fun () -> Sys.rmdir socket; Sys.rmdir root) (fun () ->
  let login = "user=framework_app" in
  let constructors = [
    "runtime", (fun uri -> Result.map ignore (P.Config.runtime ~uri ()));
    "local runtime", (fun uri -> Result.map ignore (P.Config.local_runtime ~user:"framework_app" ~uri ()));
    "migration", (fun uri -> Result.map ignore (P.Config.migration ~uri ()));
    "local migration", (fun uri -> Result.map ignore (P.Config.local_migration ~uri ()));
  ] in
  let check accepted (label, uri) =
    List.iter (fun (name, create) ->
      match create uri, accepted with
      | Ok (), true | Error Error.Invalid_config, false -> ()
      | Ok (), false -> Alcotest.failf "%s accepted TCP or ambient endpoint (%s): %s" name label uri
      | Error error, _ -> Alcotest.failf "%s %s (%s): %s" name (Error.message error) label uri) constructors
  in
  List.iter (check true) [
    "private socket", "postgresql:///db?host=" ^ socket ^ "&" ^ login;
    "private socket with port", "postgresql:///db?host=" ^ socket ^ "&port=5432&" ^ login;
    "private socket with sslmode=disable", "postgresql:///db?host=" ^ socket ^ "&sslmode=disable&" ^ login;
    "private socket with sslmode=verify-full", "postgresql:///db?host=" ^ socket ^ "&sslmode=verify-full&" ^ login;
  ];
  let with_host host = "postgresql:///db?host=" ^ host ^ "&" ^ login in
  let variants = [
    "IPv4 authority", "postgresql://127.0.0.1/db?" ^ login;
    "IPv4 host parameter", with_host "127.0.0.1";
    "hostaddr alone", "postgresql:///db?hostaddr=127.0.0.1&" ^ login;
    "hostaddr beside socket", with_host (socket ^ "&hostaddr=127.0.0.1");
    "empty hostaddr beside socket", with_host (socket ^ "&hostaddr=");
    "IPv6 authority", "postgresql://[::1]/db?" ^ login;
    "IPv6 host parameter", with_host "::1";
    "socket then TCP list", with_host (socket ^ ",127.0.0.1");
    "TCP then socket list", with_host ("127.0.0.1," ^ socket);
    "encoded comma list", with_host (socket ^ "%2C127.0.0.1");
    "localhost host parameter", with_host "localhost";
    "localhost authority", "postgresql://localhost/db?" ^ login;
    "authority with socket parameter", "postgresql://127.0.0.1/db?host=" ^ socket ^ "&" ^ login;
    "percent-encoded IPv4", with_host "%31%32%37.0.0.1";
    "leading space before socket", with_host ("%20" ^ socket);
    "uppercase HOST beside socket", with_host (socket ^ "&HOST=127.0.0.1");
    "mixed-case HostAddr beside socket", with_host (socket ^ "&HostAddr=127.0.0.1");
    "service beside socket", with_host (socket ^ "&service=fixture");
    "TCP with port", with_host "127.0.0.1&port=5432";
    "no host", "postgresql:///db?" ^ login;
    "empty host parameter", with_host "";
    "postgres scheme alias", "postgres:///db?host=" ^ socket ^ "&" ^ login;
    "keyword/value conninfo", "host=" ^ socket ^ " dbname=db " ^ login;
    "keyword/value TCP conninfo", "host=127.0.0.1 dbname=db " ^ login;
    (* Container-host guards: TLS settings never make a TCP host acceptable. *)
    "IPv6 authority with user", "postgresql://framework_app@[::1]/db";
    "IPv4 host with sslmode=verify-full", with_host "127.0.0.1&sslmode=verify-full";
    "IPv4 host with sslmode=disable", with_host "127.0.0.1&sslmode=disable";
    "localhost host with sslmode=verify-full", with_host "localhost&sslmode=verify-full";
    "localhost host with sslmode=disable", with_host "localhost&sslmode=disable";
    "IPv6 authority with sslmode=verify-full", "postgresql://framework_app@[::1]/db?sslmode=verify-full";
    "IPv6 authority with sslmode=disable", "postgresql://framework_app@[::1]/db?sslmode=disable";
  ] in
  List.iter (check false) variants;
  (* The literal forms recorded in the container-host plan, refused by every constructor. *)
  List.iter (check false) [
    "plan IPv4 host parameter", "postgresql:///db?host=127.0.0.1&user=u";
    "plan IPv6 authority", "postgresql://u@[::1]/db";
    "plan localhost host parameter", "postgresql:///db?host=localhost&user=u";
  ];
  (* Configuration never consults libpq's ambient defaults: a missing host
     stays refused even when the environment names a TCP endpoint. *)
  let ambient = ["PGHOST", "127.0.0.1"; "PGHOSTADDR", "127.0.0.1"] in
  List.iter (fun (key, value) -> Unix.putenv key value) ambient;
  Fun.protect ~finally:(fun () -> List.iter (fun (key, _) -> Unix.putenv key "") ambient) (fun () ->
    List.iter (check false) ["no host with ambient TCP", "postgresql:///db?" ^ login;
      "empty host with ambient TCP", with_host ""]))

let partition_budgets () =
  let check_partition ~max_connections ~max_waiting ~parts expected =
    let config = get (P.Config.runtime ~max_connections ~max_waiting ~uri:(app_uri ()) ()) in
    let partitions = get (P.Config.partition_runtime ~parts config) in
    let budgets config = P.Config.max_connections config, P.Config.max_waiting config in
    let actual = List.map budgets partitions in
    let budget = Alcotest.(pair int int) in
    Alcotest.check (Alcotest.list budget) "ordered worker budgets" expected actual;
    let total = List.fold_left (fun (connections, waiting) (c, w) -> connections + c, waiting + w) (0, 0) actual in
    Alcotest.check budget "exact process totals" (max_connections, max_waiting) total;
    Alcotest.check budget "original budget" (max_connections, max_waiting) (budgets config)
  in
  List.iter (fun (parts, expected) -> check_partition ~max_connections:7 ~max_waiting:5 ~parts expected)
    [1, [7, 5]; 2, [4, 3; 3, 2]; 3, [3, 2; 2, 2; 2, 1]; 4, [2, 2; 2, 1; 2, 1; 1, 1]];
  check_partition ~max_connections:4 ~max_waiting:0 ~parts:4 [1, 0; 1, 0; 1, 0; 1, 0];
  check_partition ~max_connections:7 ~max_waiting:2 ~parts:4 [2, 1; 2, 1; 2, 0; 1, 0];
  check_partition ~max_connections:64 ~max_waiting:1024 ~parts:3 [22, 342; 21, 341; 21, 341]

let reject_invalid_partitions () =
  let config = get (P.Config.runtime ~max_connections:7 ~uri:(app_uri ()) ()) in
  List.iter (fun parts -> expect_error Error.Invalid_config (P.Config.partition_runtime ~parts config))
    [min_int; -1; 0; 5; max_int];
  let config = get (P.Config.runtime ~max_connections:2 ~uri:(app_uri ()) ()) in
  List.iter (fun parts -> expect_error Error.Invalid_config (P.Config.partition_runtime ~parts config)) [3; 4]

let partitions_preserve_connection_settings () = Eio_main.run (fun env ->
  admin env {|
    CREATE VIEW public.partition_connection_settings AS
      SELECT current_database()::text AS database_name, session_user::text AS login,
        pg_catalog.current_setting('statement_timeout') AS statement_timeout,
        pg_catalog.current_setting('lock_timeout') AS lock_timeout;
    GRANT SELECT ON public.partition_connection_settings TO framework_account;
  |};
  let primary = get (P.Config.runtime ~max_connections:7 ~max_waiting:5
    ~statement_timeout_ms:2371 ~lock_timeout_ms:643 ~uri:(app_uri ()) ()) in
  let user = "framework_account" in
  let config = get (P.Config.local_runtime_like ~primary ~user ~uri:(Sys.getenv "FRAMEWORK_TEST_ACCOUNT_URI") ()) in
  let settings = Query.table "partition_connection_settings" in
  let field name = Query.field (Query.column settings name text) in
  let read_settings = Query.find settings ~params:Sql_type.unit ~where:Query.all
    (Query.pair (Query.pair (field "database_name") (field "login"))
      (Query.pair (field "statement_timeout") (field "lock_timeout"))) in
  let tenant_fixture = Query.table "partition_tenant_fixture" in
  let layout = Schema.Tenant_v1.layout ~id:(Query.column tenant_fixture "id" Sql_type.int64)
    ~tenant:(Query.column tenant_fixture "tenant_id" Sql_type.int64) ~insert:[] ~update:[] in
  let stdenv = (env :> Caqti_eio.stdenv) in
  List.iter (fun partition ->
    Alcotest.(check bool) "configured endpoint" true (P.Config.same_database config partition);
    get (P.with_pool ~stdenv partition (fun pool ->
      ignore (get (P.Tenant.bind ~pool ~login:user ~tenant_id:1L layout));
      expect_error Error.Invalid_config (P.Tenant.bind ~pool ~login:"framework_app" ~tenant_id:1L layout);
      P.use pool (fun session ->
        let identity, timeouts = match get (P.find_opt session read_settings ()) with
          | Some settings -> settings
          | None -> Alcotest.fail "expected session settings"
        in
        Alcotest.(check (pair string string)) "connected database and login" ("framework_test", user) identity;
        Alcotest.(check (pair string string)) "session statement and lock timeouts" ("2371ms", "643ms") timeouts;
        Ok ())))) (get (P.Config.partition_runtime ~parts:4 config)))

let partitions_preserve_private_directory () =
  let root = Filename.temp_dir "fw-pg-partition-" "" in
  let directory = Filename.concat root "socket" and removed = Filename.concat root "removed" in
  Fun.protect ~finally:(fun () ->
    if Sys.file_exists directory then Sys.rmdir directory;
    if Sys.file_exists removed then Sys.rmdir removed;
    Sys.rmdir root) (fun () ->
    Sys.mkdir directory 0o700;
    let uri = Uri.with_query' (Uri.of_string "postgresql:///")
      ["host", directory; "dbname", "framework_test"; "user", "framework_app"] |> Uri.to_string in
    let config = get (P.Config.runtime ~uri ()) in
    let pin config = match P.Config.pin_socket_directory config with
      | Some check -> check
      | None -> Alcotest.fail "expected a private socket directory"
    in
    let partitions = get (P.Config.partition_runtime ~parts:3 config) in
    let pins = List.map pin partitions in
    Sys.rename directory removed;
    List.iter (fun check -> Alcotest.(check bool) "pinned directory is now invalid" false (check ())) pins;
    let partitions = get (P.Config.partition_runtime ~parts:3 config) in
    Eio_main.run (fun env ->
      let stdenv = (env :> Caqti_eio.stdenv) in
      List.iter (fun partition -> expect_error Error.Invalid_config
        (P.with_connection ~stdenv partition (fun _ -> Alcotest.fail "invalid directory opened a session"))) partitions))

let crud () = with_case (fun _ pool insert find list update delete ->
  P.use pool (fun session ->
    let hostile = "O'Reilly'); DROP TABLE notes; -- <script>" in
    let id, (body, (active, nickname)) = get (P.find session insert (hostile, (true, Some "nullable"))) in
    Alcotest.(check string) "SQL remains data" hostile body;
    Alcotest.(check bool) "nested bool" true active;
    Alcotest.(check (option string)) "nullable parameter" (Some "nullable") nickname;
    ignore (get (P.find_opt session find id));
    Alcotest.(check int) "update count" 1 (get (P.exec session update ("updated", id)));
    Alcotest.(check int) "one row" 1 (List.length (get (P.collect session list ())));
    Alcotest.(check int) "delete count" 1 (get (P.exec session delete id));
    Alcotest.(check bool) "missing row" true (get (P.find_opt session find id) = None);
    Ok ()))

let catalog_presence () = with_case (fun env pool _ _ _ _ _ ->
  admin env {|
    CREATE TABLE public.presence_fixture (visible integer, private_note text);
    CREATE VIEW public.presence_view AS SELECT 1 AS visible;
    GRANT SELECT (visible) ON public.presence_fixture TO framework_app;
    GRANT SELECT ON public.presence_view TO framework_app;
  |};
  let long_prefix = String.make 62 'a' in
  let long_name = long_prefix ^ "x" in
  let names = long_name :: List.init 1599 (Printf.sprintf "c%d") in
  let fields = List.map (fun name -> name ^ " integer") names in
  admin env ("CREATE TABLE public.presence_wide (" ^ String.concat "," fields ^
             "); GRANT SELECT ON public.presence_wide TO framework_app");
  P.use pool (fun session ->
    let has_table table = get (P.Catalog.has_table session (Identifier.make table)) in
    let has_column table name = get (P.Catalog.has_column session (Identifier.make table) (Identifier.make name)) in
    expect_error Error.Invalid_data (P.Catalog.columns session (Identifier.make "presence_wide"));
    Alcotest.(check bool) "single lookup beyond listing bound" true (has_column "presence_wide" "c256");
    let has_columns table names =
      get (P.Catalog.has_columns session (Identifier.make table) (List.map Identifier.make names)) in
    let table = "presence_fixture" in
    Alcotest.(check bool) "wide table, noncontiguous visible columns" true
      (has_columns "presence_wide" ["c256"; "c1"; "c1"]);
    Alcotest.(check bool) "maximum physical column set" true (has_columns "presence_wide" names);
    Alcotest.(check bool) "missing final byte of a maximum-width name" false
      (has_columns "presence_wide" ["c1"; long_prefix ^ "y"]);
    Alcotest.(check bool) "whole requested set visible" false (has_columns table ["visible"; "private_note"]);
    Alcotest.(check bool) "empty visible table request" true (has_columns table []);
    Alcotest.(check bool) "empty absent table request" false (has_columns "absent_presence" []);
    expect_error Error.Invalid_data (P.Catalog.has_columns session (Identifier.make table)
      (List.init 1601 (fun _ -> Identifier.make "visible")));

    Alcotest.(check bool) "one granted column makes the table visible" true (has_table table);
    Alcotest.(check bool) "granted column" true (has_column table "visible");
    List.iter (fun name -> Alcotest.(check bool) "invisible or missing column" false (has_column table name))
      ["private_note"; "missing"];
    List.iter (fun name -> Alcotest.(check bool) "ineligible or missing table" false (has_table name))
      ["presence_view"; "absent_presence"];
    admin env "REVOKE SELECT (visible) ON public.presence_fixture FROM framework_app";
    Alcotest.(check bool) "grant loss on same session" false (has_table table);
    Alcotest.(check bool) "empty request after grant loss" false (has_columns table []);
    Alcotest.(check bool) "set after grant loss" false (has_columns table ["visible";"visible"]);
    Alcotest.(check bool) "column grant loss on same session" false (has_column table "visible");
    Ok ()))

let restrictive_foreign_key () = Eio_main.run @@ fun env ->
  let parent = Query.table "test_fk_parents" and child = Query.table "test_fk_children" in
  let parent_id = Query.column parent "id" Sql_type.int64 in
  let child_id = Query.column child "id" Sql_type.int64 in
  let reference = Query.column child "parent_id" Sql_type.int64 in
  let primary = Query.Key.unique parent_id in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let id = 100L and missing_id = 101L in
  get (P.with_connection ~stdenv (get (P.Config.migration ~uri:(migration_uri ()) ())) (fun session ->
    List.iter (fun action -> get (P.schema session action))
      [Schema.create_table parent [Schema.key_column primary];
       Schema.seed_int64_row parent [parent_id,id];
       Schema.create_table child [Schema.id "id"; Schema.reference reference ~parent:primary]];
    Ok ()));
  admin env ("GRANT SELECT, UPDATE, DELETE ON public.test_fk_parents TO framework_app; " ^
    "GRANT SELECT, INSERT ON public.test_fk_children TO framework_app; " ^
    "GRANT USAGE ON SEQUENCE public.test_fk_children_id_seq TO framework_app");
  let scalar = Sql_type.scalar Sql_type.int64 in
  let parent_by_id = Query.equal parent_id (Query.param Sql_type.int64) in
  let delete = Query.delete parent ~params:scalar ~where:parent_by_id in
  let exists = Query.exists parent ~params:scalar ~where:parent_by_id in
  let insert = Query.insert child ~params:scalar
    [Query.set reference (Query.param Sql_type.int64)] ~returning:(Query.field child_id) in
  let move = Query.update parent ~params:(Sql_type.pair scalar scalar)
    [Query.set parent_id (Query.left (Query.param Sql_type.int64))]
    ~where:(Query.equal parent_id (Query.right scalar (Query.param Sql_type.int64))) in
  let linked_parent = Query.find child ~params:scalar (Query.field reference)
    ~where:(Query.equal child_id (Query.param Sql_type.int64)) in
  get (P.with_pool ~stdenv (get (P.Config.runtime ~uri:(app_uri ()) ())) (fun pool ->
    let use f = P.use pool f in
    let linked = get (use (fun session -> P.find session insert id)) in
    expect_error Error.Conflict (use (fun session -> P.exec session delete id));
    expect_error Error.Conflict (use (fun session -> P.exec session move (missing_id,id)));
    expect_error Error.Conflict (use (fun session -> P.find session insert missing_id));
    assert (get (use (fun session -> P.find session exists id)));
    assert (not (get (use (fun session -> P.find session exists missing_id))));
    assert (get (use (fun session -> P.find_opt session linked_parent linked)) = Some id);
    Ok ()))

let bulk_insert () = with_case (fun env pool _ _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let body = Query.column table "body" text and active = Query.column table "active" Sql_type.bool in
  let codec = Sql_type.scalar text in
  let batch = Query.insert_batch table ~params:(Sql_type.pair codec (Sql_type.scalar Sql_type.bool))
      [Query.set body (Query.left (Query.param text)); Query.set active (Query.right codec (Query.param Sql_type.bool))] in
  let count = Query.count table ~params:Sql_type.unit ~where:Query.all in
  let insert rows = P.use pool (fun session -> P.insert_batch session batch rows) in
  let total () = get (P.use pool (fun session -> P.find session count ())) in
  let name = "test_notes_" ^ string_of_int !counter in
  admin env ("CREATE FUNCTION public.batch_shape_" ^ name ^ "() RETURNS trigger LANGUAGE plpgsql AS " ^
    "'BEGIN IF (SELECT count(*) FROM added) <> 2 THEN RAISE EXCEPTION ''expected two rows in one statement''; END IF; RETURN NULL; END'; " ^
    "CREATE TRIGGER batch_shape AFTER INSERT ON public." ^ name ^
    " REFERENCING NEW TABLE AS added FOR EACH STATEMENT EXECUTE FUNCTION public.batch_shape_" ^ name ^ "()");
  assert (insert [] = Ok 0);
  assert (insert ["one",true; "O'Brien 50%",false] = Ok 2);
  admin env ("DROP TRIGGER batch_shape ON public." ^ name);
  assert (insert ["fresh",true; "one",false] = Error Error.Conflict);
  assert (total () = 2L);
  assert (insert (List.init 33 (fun i -> string_of_int i,true)) = Error Error.Invalid_data);
  assert (insert (List.init 32 (fun i -> string_of_int i,true)) = Ok 32);
  admin env ("CREATE FUNCTION public.skip_bulk_" ^ name ^ "() RETURNS trigger LANGUAGE plpgsql AS " ^
    "'BEGIN IF NEW.body = ''skip'' THEN RETURN NULL; END IF; RETURN NEW; END'; " ^
    "CREATE TRIGGER skip_bulk BEFORE INSERT ON public." ^ name ^
    " FOR EACH ROW EXECUTE FUNCTION public.skip_bulk_" ^ name ^ "()");
  assert (insert ["before skip",true; "skip",true] = Error Error.Conflict);
  let swallowed = P.use pool (fun session -> P.transaction session (fun () ->
    ignore (get (P.insert_batch session batch ["before error",true]));
    assert (P.insert_batch session batch ["skip",false] = Error Error.Conflict);
    Ok ())) in
  assert (swallowed = Error Error.Rollback_only);
  assert (total () = 34L);
  Ok ())

let notes_upsert table ~conflict =
  let body = Query.column table "body" text and active = Query.column table "active" Sql_type.bool in
  let nick_type = Sql_type.option text in
  let nickname = Query.column table "nickname" nick_type in
  let key = Sql_type.scalar text and flag = Sql_type.scalar Sql_type.bool in
  let fields = [Query.set body (Query.left (Query.param text));
    Query.set active (Query.right key (Query.left (Query.param Sql_type.bool)));
    Query.set nickname (Query.right key (Query.right flag (Query.param nick_type)))] in
  Query.upsert_batch table ~params:(Sql_type.pair key (Sql_type.pair flag (Sql_type.scalar nick_type)))
    ~conflict ~update:[Query.Upsert.Field active; Query.Upsert.Field nickname] fields

let bulk_upsert () = with_case (fun env pool insert _ list _ _ ->
  let name = "test_notes_" ^ string_of_int !counter in
  let table = Query.table name in
  let body = Query.column table "body" text in
  let spec = notes_upsert table ~conflict:[Query.Upsert.Field body] in
  let run spec rows = P.use pool (fun session -> P.upsert_batch session spec rows) in
  let current () = get (P.use pool (fun session -> P.collect session list ())) in
  assert (run spec [] = Ok 0);
  let original,_ = get (P.use pool (fun session -> P.find session insert ("one", (true,Some "held")))) in
  let hostile = "O'Brien'); DELETE FROM public.notes; --" in
  assert (run spec ["one",(false,Some "held"); "two",(true,Some hostile)] = Ok 2);
  let expected = current () in
  assert (List.length expected = 2 && List.hd expected = (original,("one",(false,Some "held"))));
  assert (List.exists (fun (_, (body, payload)) -> body="two" && payload=(true,Some hostile)) expected);
  expect_error Error.Invalid_data (run spec (List.init 22 (fun i -> string_of_int i,(true,None))));
  expect_error Error.Conflict (run spec ["fresh",(true,None); "one",(true,None); "one",(false,None)]);
  assert (current () = expected);
  admin env ("ALTER TABLE public." ^ name ^ " ADD UNIQUE(nickname)");
  expect_error Error.Conflict (run spec ["one",(true,Some "held"); "fresh",(true,Some hostile)]);
  assert (current () = expected);
  let missing = Query.column table "active" Sql_type.bool in
  let missing_spec = Query.upsert_batch table
    ~params:(Sql_type.pair (Sql_type.scalar Sql_type.bool) (Sql_type.scalar text))
    ~conflict:[Query.Upsert.Field missing] ~update:[Query.Upsert.Field body]
    [Query.set missing (Query.left (Query.param Sql_type.bool));
     Query.set body (Query.right (Sql_type.scalar Sql_type.bool) (Query.param text))] in
  expect_error Error.Invalid_config (run missing_spec [true,"unchanged"]);
  assert (current () = expected);
  let throws f = match f () with _ -> false | exception Invalid_argument _ -> true in
  assert (throws (fun () -> notes_upsert table ~conflict:[Query.Upsert.Field (Query.column table "nickname" (Sql_type.option text))]));
  assert (throws (fun () -> notes_upsert table ~conflict:[Query.Upsert.Field missing]));
  admin env ("CREATE FUNCTION public.skip_update_" ^ name ^ "() RETURNS trigger LANGUAGE plpgsql AS " ^
    "'BEGIN IF NEW.body = ''one'' THEN RETURN NULL; END IF; RETURN NEW; END'; " ^
    "CREATE TRIGGER skip_upsert BEFORE UPDATE ON public." ^ name ^
    " FOR EACH ROW EXECUTE FUNCTION public.skip_update_" ^ name ^ "()");
  expect_error Error.Conflict (run spec ["fresh",(true,None); "one",(true,None)]);
  assert (current () = expected);
  let swallowed = P.use pool (fun session -> P.transaction session (fun () ->
    ignore (get (P.find session insert ("provisional",(false,None))));
    expect_error Error.Conflict (P.upsert_batch session spec ["one",(true,None)]);
    Ok ())) in
  expect_error Error.Rollback_only swallowed;
  assert (current () = expected);
  admin env ("ALTER TABLE public." ^ name ^ " DROP CONSTRAINT " ^ name ^
    "_body_key, ADD CONSTRAINT " ^ name ^ "_body_key UNIQUE(body) DEFERRABLE");
  expect_error Error.Invalid_config (run spec ["one",(true,None)]);
  assert (current () = expected);
  Ok ())

let batch_mutations () = with_case (fun env pool insert _ list _ _ ->
  let name = "test_notes_" ^ string_of_int !counter in
  let table = Query.table name in
  let identity = Query.column table "id" Sql_type.int64 in
  let active = Query.column table "active" Sql_type.bool in
  let body = Query.column table "body" text in
  let key = Query.Key.identity identity in
  let params = Sql_type.scalar Sql_type.bool in
  let updates = [Query.set active (Query.param Sql_type.bool)] in
  let update = Query.update_batch key ~params updates in
  let delete = Query.delete_batch key in
  let write batch keys value = P.use pool (fun session -> P.update_batch session batch keys value) in
  let remove batch keys = P.use pool (fun session -> P.delete_batch session batch keys) in
  let current () = get (P.use pool (fun session -> P.collect session list ())) in
  let add key = fst (get (P.use pool (fun session -> P.find session insert (key,(true,None))))) in
  let first = add "one" and second = add "two" in
  let third = add "three" in
  assert (write update [] true = Ok 0);
  assert (remove delete [] = Ok 0);
  assert (write update [second;first] false = Ok 2);
  let expected = current () in
  assert (List.length expected = 3);
  assert (List.for_all (fun (id,(_, (active,_))) -> active=(id=third)) expected);
  expect_error Error.Invalid_data (write update [first;first] true);
  expect_error Error.Invalid_data (remove delete [first;first]);
  expect_error Error.Invalid_data (write update (List.init 64 Int64.of_int) true);
  expect_error Error.Conflict (write update [first;Int64.max_int] true);
  expect_error Error.Conflict (remove delete [first;Int64.max_int]);
  assert (current () = expected);
  let throws f = match f () with _ -> false | exception Invalid_argument _ -> true in
  assert (throws (fun () -> Query.update_batch key ~params:(Sql_type.scalar Sql_type.int64)
    [Query.set identity (Query.param Sql_type.int64)]));
  let phantom = Query.delete_batch (Query.Key.unique active) in
  expect_error Error.Conflict (remove phantom [true]);
  assert (current () = expected);
  admin env ("CREATE FUNCTION public.skip_mutation_" ^ name ^ "() RETURNS trigger LANGUAGE plpgsql AS " ^
    "'BEGIN IF OLD.body = ''two'' THEN RETURN NULL; END IF; " ^
    "IF TG_OP = ''DELETE'' THEN RETURN OLD; END IF; RETURN NEW; END'; " ^
    "CREATE TRIGGER skip_mutation BEFORE UPDATE OR DELETE ON public." ^ name ^
    " FOR EACH ROW EXECUTE FUNCTION public.skip_mutation_" ^ name ^ "()");
  expect_error Error.Conflict (write update [first;second] true);
  expect_error Error.Conflict (remove delete [first;second]);
  assert (current () = expected);
  let swallowed = P.use pool (fun session -> P.transaction session (fun () ->
    ignore (get (P.find session insert ("provisional",(false,None))));
    expect_error Error.Conflict (P.delete_batch session delete [first;second]);
    Ok ())) in
  expect_error Error.Rollback_only swallowed;
  assert (current () = expected);
  admin env ("DROP TRIGGER skip_mutation ON public." ^ name ^ "; " ^
    "CREATE FUNCTION public.move_mutation_" ^ name ^ "() RETURNS trigger LANGUAGE plpgsql AS " ^
    "'BEGIN IF NEW.body = ''one'' THEN NEW.body := ''moved''; END IF; RETURN NEW; END'; " ^
    "CREATE TRIGGER move_mutation BEFORE UPDATE ON public." ^ name ^
    " FOR EACH ROW EXECUTE FUNCTION public.move_mutation_" ^ name ^ "()");
  let by_body = Query.update_batch (Query.Key.unique body) ~params updates in
  expect_error Error.Conflict (write by_body ["one";"two"] true);
  assert (current () = expected);
  admin env ("REVOKE UPDATE ON public." ^ name ^ " FROM framework_app");
  assert (remove delete [first;third] = Ok 2);
  assert (List.map fst (current ()) = [second]);
  Ok ())

let ordinary_batch_ignores_inheritance () = with_case (fun env pool insert _ _ _ _ ->
  let name = "test_notes_" ^ string_of_int !counter in
  let child = name ^ "_child" in
  let table = Query.table name in
  let stable = Query.Key.identity (Query.column table "id" Sql_type.int64) in
  let active = Query.column table "active" Sql_type.bool in
  let update = Query.update_batch stable ~params:(Sql_type.scalar Sql_type.bool)
    [Query.set active (Query.param Sql_type.bool)] in
  let delete = Query.delete_batch stable in
  let wrong_target = Query.delete_batch ~target:`Partitioned_parent stable in
  let id,_ = get (P.use pool (fun session -> P.find session insert ("parent",(true,None)))) in
  admin env (Printf.sprintf
    "CREATE TABLE public.%s () INHERITS (public.%s); GRANT SELECT,UPDATE,DELETE ON public.%s TO framework_app; INSERT INTO public.%s(id,body,active) VALUES (%Ld,'child-same-key',true),(991,'child-only',true)"
    child name child child id);
  let observe sql =
    Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line (admin_command sql) in
  assert (P.use pool (fun session -> P.update_batch session update [id] false) = Ok 1);
  assert (P.use pool (fun session -> P.delete_batch session wrong_target [id]) = Error Error.Conflict);
  assert (P.use pool (fun session -> P.delete_batch session delete [991L]) = Error Error.Conflict);
  assert (observe ("SELECT active::text FROM ONLY public." ^ name) = "false");
  assert (observe ("SELECT bool_and(active)::text FROM ONLY public." ^ child) = "true");
  assert (P.use pool (fun session -> P.delete_batch session delete [id]) = Ok 1);
  assert (observe ("SELECT count(*) FROM ONLY public." ^ name) = "0");
  assert (observe ("SELECT count(*) FROM ONLY public." ^ child) = "2");
  Ok ())

let partitioned_batch_requires_parent_arbiter () = with_case (fun env pool _ _ _ _ _ ->
  let name = "partitioned_batch_" ^ string_of_int !counter in
  let table = Query.table name in
  let key = Query.Key.identity (Query.column table "id" Sql_type.int64) in
  let active = Query.column table "active" Sql_type.bool in
  let update = Query.update_batch ~target:`Partitioned_parent key ~params:(Sql_type.scalar Sql_type.bool)
    [Query.set active (Query.param Sql_type.bool)] in
  let delete = Query.delete_batch ~target:`Partitioned_parent key in
  let ordinary = Query.delete_batch key in
  let write () = P.use pool (fun session -> P.update_batch session update [1L;101L] false) in
  let read sql = Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line (admin_command sql) in
  let observe () = read ("SELECT coalesce(string_agg(id::text || ':' || active::text, ',' ORDER BY id),'empty') FROM public." ^ name) in
  admin env (Printf.sprintf
    "CREATE TABLE public.%s(id bigint NOT NULL, active boolean NOT NULL) PARTITION BY RANGE (id); CREATE TABLE public.%s_lo PARTITION OF public.%s FOR VALUES FROM (0) TO (100); CREATE TABLE public.%s_hi PARTITION OF public.%s FOR VALUES FROM (100) TO (200); CREATE UNIQUE INDEX %s_lo_key ON public.%s_lo(id); CREATE UNIQUE INDEX %s_hi_key ON public.%s_hi(id); GRANT SELECT,UPDATE,DELETE ON public.%s TO framework_app; INSERT INTO public.%s VALUES (1,true),(101,true)"
    name name name name name name name name name name name);
  assert (write () = Error Error.Conflict);
  assert (observe () = "1:true,101:true");
  admin env ("CREATE UNIQUE INDEX " ^ name ^ "_key ON ONLY public." ^ name ^ "(id); " ^
    "ALTER INDEX public." ^ name ^ "_key ATTACH PARTITION public." ^ name ^ "_lo_key");
  let valid () = read ("SELECT indisvalid FROM pg_index WHERE indexrelid='public." ^ name ^ "_key'::regclass") in
  assert (valid () = "f");
  assert (write () = Error Error.Conflict);
  assert (observe () = "1:true,101:true");
  admin env ("ALTER INDEX public." ^ name ^ "_key ATTACH PARTITION public." ^ name ^ "_hi_key");
  assert (valid () = "t");
  assert (P.use pool (fun session -> P.delete_batch session ordinary [1L]) = Error Error.Conflict);
  assert (write () = Ok 2);
  assert (observe () = "1:false,101:false");
  assert (P.use pool (fun session -> P.delete_batch session delete [1L;102L]) = Error Error.Conflict);
  assert (observe () = "1:false,101:false");
  admin env ("REVOKE UPDATE ON public." ^ name ^ " FROM framework_app");
  assert (P.use pool (fun session -> P.delete_batch session delete [101L;1L]) = Ok 2);
  assert (observe () = "empty");
  Ok ())

let aggregates () = with_case (fun _ pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let nickname = Query.column table "nickname" (Sql_type.option text) in
  let param_type = Sql_type.option text in
  let predicate = Query.equal nickname (Query.param param_type) in
  let count = Query.count table ~params:(Sql_type.scalar param_type) ~where:predicate in
  let exists = Query.exists table ~params:(Sql_type.scalar param_type) ~where:predicate in
  P.use pool (fun session ->
    let check label value expected =
      Alcotest.(check int64) label expected (get (P.find session count value));
      Alcotest.(check bool) label (expected > 0L) (get (P.find session exists value)) in
    let check_column_counts filter params value expected =
      let run distinct =
        let query = Query.count_column table ~params ~column:nickname ~distinct ~where:filter in
        get (P.find session query value) in
      Alcotest.(check (pair int64 int64)) "present and distinct values" expected (run false, run true) in
    let id = Query.column table "id" Sql_type.int64 in
    let extrema which col =
      let query = Query.extreme table ~params:Sql_type.unit ~column:col ~which ~where:Query.all in
      get (P.find session query ()) in
    let nickname_extreme which nick =
      let query = Query.extreme_optional table ~params:(Sql_type.scalar param_type)
        ~column:nickname ~which ~where:predicate in
      get (P.find session query nick) in
    assert (extrema Query.Minimum id = None);
    check_column_counts Query.all Sql_type.unit () (0L,0L);
    check "empty table" None 0L;
    let quoted = Some "Sam's 50%_share" in
    List.iter (fun (body, nick) -> ignore (get (P.find session insert (body, (true, nick)))))
      ["one", quoted; "two", None; "three", quoted];
    assert (extrema Query.Minimum id = Some 1L && extrema Query.Maximum id = Some 3L);
    assert (nickname_extreme Query.Maximum None = None);
    assert (nickname_extreme Query.Minimum quoted = quoted);
    List.iter (fun which ->
      let stmt = Query.extreme_optional table ~params:Sql_type.unit ~column:nickname ~which ~where:Query.all in
      assert (get (P.find session stmt ()) = quoted)) [Query.Minimum; Query.Maximum];
    check_column_counts Query.all Sql_type.unit () (2L,1L);
    check_column_counts predicate (Sql_type.scalar param_type) None (0L,0L);
    check_column_counts predicate (Sql_type.scalar param_type) quoted (2L,1L);
    check "literal text" quoted 2L;
    check "nullable filter" None 1L;
    ignore (get (P.find session insert ("four", (true, Some "another value"))));
    check_column_counts Query.all Sql_type.unit () (3L,2L);
    check "no matching rows" (Some "Sam") 0L;
    Ok ()))

let integer_aggregates () = with_case (fun env pool _ _ _ _ _ ->
  let name = "test_notes_" ^ string_of_int !counter in
  let table = Query.table name in
  let column name scalar = Query.column table name scalar in
  let module I = Query.Integer in
  let whole name kind scalar = I.required kind (column name scalar) in
  let optional name kind scalar = I.optional kind (column name (Sql_type.option scalar)) in
  let whole_int = whole "whole_int" I.Int Sql_type.int in
  let whole_int32 = whole "whole_int32" I.Int32 Sql_type.int32 in
  let whole_int64 = whole "whole_int64" I.Int64 Sql_type.int64 in
  let optional_int = optional "optional_int" I.Int Sql_type.int in
  let optional_int32 = optional "optional_int32" I.Int32 Sql_type.int32 in
  let optional_int64 = optional "optional_int64" I.Int64 Sql_type.int64 in
  let params = Sql_type.scalar text in
  let where = Query.equal (column "body" text) (Query.param text) in
  let filter = Query.equal (column "active" Sql_type.bool) (Query.param Sql_type.bool) in
  admin env ("ALTER TABLE public." ^ name ^
    " ADD whole_int bigint NOT NULL, ADD whole_int32 integer NOT NULL, ADD whole_int64 bigint NOT NULL,"
    ^ " ADD optional_int bigint, ADD optional_int32 integer, ADD optional_int64 bigint");
  let show = Option.map Query.Decimal.to_string in
  P.use pool (fun session ->
    let result construct column where params input =
      let query = construct table ~params ~column ~where in
      show (get (P.find session query input)) in
    let sum column = result Query.sum column filter (Sql_type.scalar Sql_type.bool) in
    let avg column = result Query.avg column filter (Sql_type.scalar Sql_type.bool) in
    let by_name construct column = result construct column where params in
    let check = Alcotest.(check (option string)) in
    check "empty sum" None (sum whole_int true);
    check "empty average" None (avg whole_int32 true);
    admin env ("INSERT INTO public." ^ name ^ {|
      (body, active, whole_int, whole_int32, whole_int64, optional_int, optional_int32, optional_int64)
      VALUES ('first', true, 2, 2147483647, 9223372036854775807, 2, 2147483647, 9223372036854775807),
             ('second', true, 0, 2147483647, 9223372036854775806, 0, 2147483647, 9223372036854775806),
             ('third', true, 0, 0, 0, NULL, NULL, NULL),
             ('fourth', false, -2, -2147483648, -9223372036854775808, NULL, NULL, NULL),
             ('fifth', false, 2, -2147483648, -9223372036854775808, NULL, NULL, NULL)|});
    check "zero is present" (Some "0") (sum whole_int false);
    check "integer average is rounded in decimal" (Some "0.66666666666666666667") (avg whole_int true);
    check "integer32 sum widens" (Some "4294967294") (sum whole_int32 true);
    check "negative integer32 average" (Some "-2147483648") (avg whole_int32 false);
    check "integer64 sum exceeds the native range" (Some "18446744073709551613") (sum whole_int64 true);
    check "negative integer64 sum exceeds the native range" (Some "-18446744073709551616") (sum whole_int64 false);
    check "nullable int sum ignores NULL" (Some "2") (sum optional_int true);
    check "nullable int avg ignores NULL" (Some "1") (avg optional_int true);
    check "nullable int32 sum ignores NULL" (Some "4294967294") (sum optional_int32 true);
    check "nullable int32 avg ignores NULL" (Some "2147483647") (avg optional_int32 true);
    check "nullable int64 sum ignores NULL" (Some "18446744073709551613") (sum optional_int64 true);
    check "a wide average keeps its fractional digit" (Some "9223372036854775806.5") (avg optional_int64 true);
    List.iter (fun column ->
      check "all NULL sum" None (sum column false);
      check "all NULL average" None (avg column false)) [optional_int;optional_int32;optional_int64];
    check "bound text chooses exactly one row" (Some "9223372036854775806") (by_name Query.sum whole_int64 "second");
    check "unmatched bound text remains data" None (by_name Query.avg whole_int64 "second' OR TRUE --");
    Ok ()))

let integer_aggregate_wire_bound () = with_case (fun env pool _ _ _ _ _ ->
  (* The artificial view supplies a wider result than an integer source.
     This isolates the wire bound and decoder's refusal to truncate. *)
  admin env {|
    CREATE VIEW public.overwide_aggregate AS SELECT CAST(repeat('9', 80) AS numeric) AS amount;
    GRANT SELECT ON public.overwide_aggregate TO framework_app|};
  let table = Query.table "overwide_aggregate" in
  let column = Query.Integer.required Int64 (Query.column table "amount" Sql_type.int64) in
  let sum = Query.sum table ~params:Sql_type.unit ~column ~where:Query.all in
  P.use pool (fun session ->
    expect_error Error.Invalid_data (P.find session sum ());
    Ok ()))

let ordered_filters () = with_case (fun env pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let scalar = Sql_type.option text in
  let column = Query.column table "nickname" scalar in
  let param = Query.param scalar and codec = Sql_type.scalar scalar in
  let different = Query.count table ~params:codec ~where:(Query.not_equal column param) in
  let required = Query.column table "active" Sql_type.bool in
  let other_active = Query.count table ~params:(Sql_type.scalar Sql_type.bool)
      ~where:(Query.not_equal required (Query.param Sql_type.bool)) in
  let other = Query.column table "other" scalar in
  admin env ("ALTER TABLE public.test_notes_" ^ string_of_int !counter ^ " ADD COLUMN other TEXT DEFAULT 'b', ADD COLUMN ceiling TEXT DEFAULT 'c'");
  let ceiling = Query.column table "ceiling" scalar in
  let row_range lower upper = Query.between_columns column ~lower ~upper in
  let matching predicate = Query.count table ~params:Sql_type.unit ~where:predicate in
  let outside = Query.not_ (Query.or_ (Query.compare_value column Lt param)
      (Query.compare_columns column `Eq other)) in
  let excluded = Query.count table ~params:codec ~where:outside in
  let columns op = Query.count table ~params:Sql_type.unit ~where:(Query.compare_columns column op other) in
  let compare op = Query.count table ~params:codec ~where:(Query.compare_value column op param) in
  let range = Query.count table ~params:(Sql_type.pair codec codec)
      ~where:(Query.between column ~lower:(Query.left param) ~upper:(Query.right codec param)) in
  P.use pool (fun session ->
    let a = Some "a'50%" and b = Some "b" and c = Some "c" in
    List.iteri (fun i nick -> ignore (get (P.find session insert (string_of_int i,(true,nick))))) [a;b;c;None];
    List.iter (fun (value,n) -> assert (get (P.find session different value) = n))
      [None,3L; a,3L; Some "absent",4L];
    let rows predicate = get (P.find session (matching predicate) ()) in
    assert (rows (row_range other ceiling) = 2L);
    assert (rows (Query.not_ (row_range other ceiling)) = 1L);
    assert (rows (row_range ceiling other) = 0L);
    assert (rows (row_range other other) = 1L);
    assert (get (P.find session excluded b) = 1L);
    assert (get (P.find session excluded None) = 0L);
    assert (get (P.find session other_active true) = 0L);
    assert (get (P.find session other_active false) = 4L);
    List.iter (fun (op,n) -> assert (get (P.find session (columns op) ()) = n))
      [`Eq,1L; `Ne,2L; `Lt,1L; `Le,2L; `Gt,1L; `Ge,2L];
    List.iter (fun (op,n) -> assert (get (P.find session (compare op) b) = n))
      [Query.Lt,1L; Le,2L; Gt,1L; Ge,2L];
    List.iter (fun (bounds,n) -> assert (get (P.find session range bounds) = n))
      [(a,b),2L; (b,b),1L; (c,a),0L; (None,c),0L; (a,None),0L];
    admin env ("UPDATE public.test_notes_" ^ string_of_int !counter ^ " SET ceiling = NULL");
    assert (rows (row_range other ceiling) = 0L);
    assert (rows (Query.not_ (row_range other ceiling)) = 1L);
    Ok ()))

let literal_text_filters () = with_case (fun _ pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let body = Query.Text.required (Query.column table "body" text) in
  let nick = Query.Text.optional (Query.column table "nickname" (Sql_type.option text)) in
  let term = Sql_type.text ~max_bytes:32 () in
  let count source mode = Query.count table ~params:(Sql_type.scalar term)
      ~where:(Query.Text.matches source ~mode (Query.param term)) in
  P.use pool (fun session ->
    List.iter (fun (value, nickname) ->
      ignore (get (P.find session insert (value,(true,nickname)))))
      ["λ_%'x",Some "abra"; "λAB",None; "xλ_%'x",Some "abracadabra"];
    let check source mode query expected =
      assert (get (P.find session (count source mode) query) = expected) in
    check body Prefix "λ_%" 1L;
    check body Substring "λ_%'" 2L;
    check body Substring "Λ" 0L;
    check nick Prefix "" 2L;
    check nick Substring "cad" 1L;
    check nick Substring "%" 0L;
    expect_error Error.Invalid_data (P.find session (count body Prefix) (String.make 33 'x'));
    Ok ()))

let wildcard_text_filters () = with_case (fun _ pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let nick = Query.Text.optional (Query.column table "nickname" (Sql_type.option text)) in
  let term = Sql_type.text ~max_bytes:32 () in
  let codec = Sql_type.scalar term in
  let arg = Query.param term in
  let open Query.Text in
  let count params where = Query.count table ~params ~where in
  let word = like nick [Literal arg; Any_char; Literal arg] in
  let exact = like ~case_sensitive:true nick [Literal arg] in
  let prefix_suffix = like nick [Literal (Query.left arg); Any_string;
                                 Literal (Query.right codec arg)] in
  let invalid f = match f () with
    | _ -> failwith "expected invalid wildcard pattern"
    | exception Invalid_argument _ -> () in
  invalid (fun () -> like nick (List.init 17 (fun _ -> Any_char)));
  invalid (fun () -> like nick [Literal (Query.param (Sql_type.text ~max_bytes:4097 ()))]);
  let doubled max_bytes =
    let literal = Literal (Query.param (Sql_type.text ~max_bytes ())) in
    like nick [literal; literal] in
  ignore (doubled 2048);
  invalid (fun () -> doubled 2049);
  let longest = like nick (List.init 16 (fun _ -> Any_char)) in
  let twice = Query.and_ longest longest in
  invalid (fun () -> Query.not_ (Query.or_ twice twice));
  P.use pool (fun session ->
    List.iteri (fun idx nickname ->
      ignore (get (P.find session insert (string_of_int idx, (true, nickname)))))
      [Some "AaλAa"; Some "aaλaa"; Some "!_%'"; Some "ab"; Some "aλb"; Some "x\\y"; Some ""; None];
    let one predicate value = get (P.find session (count codec predicate) value) in
    assert (one word "aa" = 2L);
    assert (one exact "AAλAA" = 0L);
    assert (one exact "AaλAa" = 1L);
    assert (one exact "x\\y" = 1L);
    assert (one exact "!_%'" = 1L);
    assert (one (like nick [Any_string; Literal arg]) "%" = 0L);
    assert (one (like nick [Any_string; Literal arg; Any_string]) "_%" = 1L);
    assert (get (P.find session (count (Sql_type.pair codec codec) prefix_suffix) ("a","b")) = 2L);
    assert (get (P.find session (count Sql_type.unit (like nick [])) ()) = 1L);
    assert (get (P.find session (count Sql_type.unit (like nick [Any_string])) ()) = 7L);
    assert (one (Query.not_ exact) "aaλaa" = 6L);
    expect_error Error.Invalid_data (P.find session (count codec word) (String.make 33 'z'));
    Ok ()))

let grouped_counts () = with_case (fun _ pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let nickname = Query.column table "nickname" (Sql_type.option text) in
  let active = Query.column table "active" Sql_type.bool in
  let grouped = Query.group_count table ~params:Sql_type.unit
      ~by:(Query.pair (Query.field active) (Query.field nickname)) ~where:Query.all ~limit:4 in
  let filtered limit = Query.group_count table ~params:(Sql_type.scalar Sql_type.bool)
      ~by:(Query.field nickname) ~where:(Query.equal active (Query.param Sql_type.bool)) ~limit in
  let bool_row = Sql_type.scalar Sql_type.bool in
  let qualified comparison =
    Query.group_count_having table ~params:(Sql_type.pair bool_row (Sql_type.scalar Sql_type.int64))
      ~by:(Query.field nickname) ~where:(Query.equal active (Query.left (Query.param Sql_type.bool)))
      ~comparison ~threshold:(Query.right bool_row (Query.param Sql_type.int64)) ~limit:1 in
  P.use pool (fun session ->
    assert (get (P.collect session grouped ()) = []);
    let label = Some "O'Brien 50%" in
    List.iter (fun (name, flags) -> ignore (get (P.find session insert (name, flags))))
      ["one",(true,label); "two",(true,None); "three",(true,label); "four",(false,label)];
    assert (get (P.collect session grouped ()) =
      [((false,label),1L); ((true,label),2L); ((true,None),1L)]);
    assert (get (P.collect session (filtered 1) true) = [label,2L]);
    assert (get (P.collect session (filtered 2) true) = [label,2L; None,1L]);
    assert (get (P.collect session (qualified `Eq) (true,1L)) = [None,1L]);
    assert (get (P.collect session (qualified `Ge) (true,2L)) = [label,2L]);
    assert (get (P.collect session (qualified `Gt) (false,1L)) = []);
    Ok ()))

let grouped_filters () = with_case (fun _ pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let nickname = Query.column table "nickname" (Sql_type.option text) in
  let enabled = Query.column table "active" Sql_type.bool in
  let body = Query.column table "body" text in
  let params = Sql_type.pair (Sql_type.scalar Sql_type.bool) (Sql_type.scalar text) in
  let filter = Query.and_ (Query.equal enabled (Query.left (Query.param Sql_type.bool)))
      (Query.or_ (Query.is_null nickname)
         (Query.equal body (Query.right (Sql_type.scalar Sql_type.bool) (Query.param text)))) in
  let count = Query.count table ~params ~where:filter in
  let named = Query.count table ~params:Sql_type.unit ~where:(Query.is_not_null nickname) in
  P.use pool (fun session ->
    let name = "O'Brien_50%" in
    List.iter (fun (label, flags) -> ignore (get (P.find session insert (label, flags))))
      [name, (false, Some "x"); "unlisted", (true, None); "listed", (true, Some "");
       "inactive", (false, None)];
    Alcotest.(check int64) "active and (null or exact name)" 1L (get (P.find session count (true, name)));
    Alcotest.(check int64) "inactive and (null or exact name)" 2L (get (P.find session count (false, name)));
    Alcotest.(check int64) "empty text counts as present" 2L (get (P.find session named ()));
    Ok ()))

let equality () = with_case (fun _ pool insert _ _ _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let id = Query.field (Query.column table "id" Sql_type.int64) in
  let lookup name scalar = Query.find table ~params:(Sql_type.scalar scalar) id
      ~where:(Query.equal (Query.column table name scalar) (Query.param scalar)) in
  let by_name = lookup "nickname" (Sql_type.option text) and by_body = lookup "body" text in
  ignore (get (P.use pool (fun session ->
    let absent, _ = get (P.find session insert ("first", (false, None))) in
    let present, _ = get (P.find session insert ("second", (true, Some "nick"))) in
    let check = Alcotest.(check (option int64)) in
    check "null equals null" (Some absent) (get (P.find_opt session by_name None));
    check "some equals some" (Some present) (get (P.find_opt session by_name (Some "nick")));
    check "some missing" None (get (P.find_opt session by_name (Some "other")));
    check "required hit" (Some present) (get (P.find_opt session by_body "second"));
    check "required miss" None (get (P.find_opt session by_body "other"));
    expect_error Error.Invalid_data (P.find_opt session by_body (String.make 257 'x'));
    expect_error Error.Closed (P.find_opt session by_body "second");
    Ok ())));
  P.use pool (fun session ->
    expect_error Error.Invalid_data (P.find_opt session by_name (Some (String.make 257 'x')));
    Ok ()))

let privileges () = Eio_main.run (fun env ->
  let config = get (P.Config.runtime ~uri:(migration_uri ()) ()) in
  expect_error Error.Unsafe_role (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config (fun _ -> Ok ())))

let rollback () = with_case (fun _ pool insert _ list _ _ ->
  let result = P.use pool (fun session -> P.transaction session (fun () ->
    ignore (get (P.find session insert ("rolled back", (false, None)))); Error Error.Conflict)) in
  expect_error Error.Conflict result;
  let result = P.use pool (fun session -> P.transaction session (fun () ->
    ignore (get (P.find session insert ("duplicate", (false, None))));
    expect_error Error.Conflict (P.find session insert ("duplicate", (false, None)));
    Ok ())) in
  expect_error Error.Rollback_only result;
  P.use pool (fun session -> Alcotest.(check int) "no partial writes" 0 (List.length (get (P.collect session list ()))); Ok ()))

let exceptions_and_cancellation () = with_case (fun env pool insert _ list _ _ ->
  (try ignore (P.use pool (fun session -> P.transaction session (fun () ->
      ignore (get (P.find session insert ("exception", (false, None)))); failwith "callback")))
   with Failure message when message = "callback" -> ());
  let cancelled = try
    Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) 0.03) (fun () ->
      ignore (P.use pool (fun session -> P.transaction session (fun () ->
        ignore (get (P.find session insert ("cancelled", (false, None))));
        Eio.Time.sleep (Eio.Stdenv.clock env) 10.; Ok ())))); false
    with Eio.Time.Timeout -> true in
  Alcotest.(check bool) "cancellation propagates" true cancelled;
  P.use pool (fun session -> Alcotest.(check int) "rollback and pool recovery" 0 (List.length (get (P.collect session list ()))); Ok ()))

let scope_and_work () = with_case (fun env pool insert _ list _ _ ->
  let escaped = ref None in
  ignore (get (P.use pool (fun session -> escaped := Some session; Ok ())));
  expect_error Error.Closed (P.collect (Option.get !escaped) list ());
  let manager = P.unit_of_work pool in
  ignore (get (P.Unit_of_work.run manager (fun work ->
    let config = get (P.Config.runtime ~uri:(app_uri ()) ()) in
    P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun other ->
      expect_error Error.Closed (P.in_work ~pool:other work (fun _ -> Ok ()));
      Ok ()))));
  let result = P.Unit_of_work.run manager (fun work -> P.in_work ~pool work (fun session ->
    ignore (get (P.find session insert ("atomic", (false, None))));
    expect_error Error.Nested_transaction (P.transaction session (fun () -> Ok ()));
    Ok ())) in
  ignore (get result);
  P.use pool (fun session -> Alcotest.(check int) "unit of work commits" 1 (List.length (get (P.collect session list ()))); Ok ()))

(* Join while the owner is at a known point in its scope. The foreign domain
   deliberately has no Eio scheduler or fiber-local bindings. *)
let on_foreign_domain f = Domain.join (Domain.spawn f)

let foreign_work ~already_entered () = with_case (fun _ pool insert _ list _ _ ->
  let callbacks = Atomic.make 0 in
  let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let attempt () = on_foreign_domain (fun () ->
      P.in_work ~pool work (fun _ -> Atomic.incr callbacks; Ok ())) in
    if not already_entered then expect_error Error.Closed (attempt ());
    P.in_work ~pool work (fun session ->
      if already_entered then expect_error Error.Closed (attempt ());
      ignore (get (P.find session insert ("owner", (true, None))));
      Ok ())) in
  Alcotest.(check int) "foreign callbacks" 0 (Atomic.get callbacks);
  ignore (get result);
  P.use pool (fun session ->
    Alcotest.(check int) "owner write committed" 1 (List.length (get (P.collect session list ())));
    Ok ()))

let foreign_manager () = with_case (fun _ pool _ _ _ _ _ ->
  let manager = P.unit_of_work pool and callbacks = Atomic.make 0 in
  let callback _ = Atomic.incr callbacks; Ok () in
  expect_error Error.Closed (on_foreign_domain (fun () -> P.use pool callback));
  P.Unit_of_work.run manager (fun _ ->
    expect_error Error.Closed (on_foreign_domain (fun () -> P.Unit_of_work.run manager callback));
    Alcotest.(check int) "foreign pool and manager callbacks" 0 (Atomic.get callbacks);
    Ok ()))

let foreign_session () = with_case (fun _ pool _ _ list _ _ ->
  P.use pool (fun session -> P.transaction session (fun () ->
    let callbacks = Atomic.make 0 in
    expect_error Error.Closed (on_foreign_domain (fun () -> P.collect session list ()));
    expect_error Error.Closed (on_foreign_domain (fun () ->
      P.transaction session (fun () -> Atomic.incr callbacks; Ok ())));
    Alcotest.(check int) "foreign transaction callbacks" 0 (Atomic.get callbacks);
    Ok ())))

let admission () = with_case ~max_connections:1 ~max_waiting:0 (fun _ pool _ _ _ _ _ ->
  P.use pool (fun _ -> expect_error Error.Busy (P.use pool (fun _ -> Ok ()) ); Ok ()))

let oversized_input () = with_case (fun _ pool insert _ _ _ _ ->
  ignore (get (P.use pool (fun session -> expect_error Error.Invalid_data (P.find session insert (String.make 257 'x', (false, None))); Ok ())));
  P.use pool (fun session -> expect_error Error.Invalid_data (P.find session insert ("nul\000value", (false, None))); Ok ()))

let await_blocked_statement ?(timeout = 1.5) env statement =
  let sql = "SELECT EXISTS (SELECT 1 FROM pg_catalog.pg_stat_activity " ^
    "WHERE application_name = 'framework_runtime' AND state = 'active' AND " ^ statement ^
    " AND wait_event_type = 'Lock' AND cardinality(pg_catalog.pg_blocking_pids(pid)) > 0)" in
  let rec poll () =
    match Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line (admin_command sql) with
    | "t" -> ()
    | "f" -> Eio.Fiber.yield (); poll ()
    | _ -> Alcotest.fail "unexpected lock observer response" in
  Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) timeout) poll

let await_blocked ?timeout env ~commit =
  await_blocked_statement ?timeout env (if commit then "upper(query) = 'COMMIT'" else "upper(query) LIKE 'UPDATE %'")

let concurrent_upsert () = with_case ~lock_timeout_ms:1900 (fun env pool _ _ list _ _ ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let body = Query.column table "body" text in
  let spec = notes_upsert table ~conflict:[Query.Upsert.Field body] in
  let ready, signal_ready = Eio.Promise.create () in
  let release, signal_release = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () -> get (P.use pool (fun session -> P.transaction session (fun () ->
      assert (get (P.upsert_batch session spec ["shared",(true,None); "first",(true,None)]) = 2);
      Eio.Promise.resolve signal_ready ();
      Eio.Promise.await release;
      Ok ()))))
    (fun () ->
      Eio.Promise.await ready;
      Eio.Fiber.both
        (fun () -> assert (get (P.use pool (fun session ->
          P.upsert_batch session spec ["shared",(false,Some "winner"); "second",(true,None)])) = 2))
        (fun () -> await_blocked_statement env "upper(query) LIKE 'INSERT INTO %ON CONFLICT%'";
          Eio.Promise.resolve signal_release ()));
  let rows = get (P.use pool (fun session -> P.collect session list ())) in
  let values = List.sort compare (List.map snd rows) in
  assert (values = ["first",(true,None); "second",(true,None); "shared",(false,Some "winner")]);
  Ok ())

let concurrent_missing_batch_key () = with_case ~lock_timeout_ms:1900 (fun env pool insert _ list _ delete ->
  let table = Query.table ("test_notes_" ^ string_of_int !counter) in
  let id = Query.column table "id" Sql_type.int64 in
  let active = Query.column table "active" Sql_type.bool in
  let batch = Query.update_batch (Query.Key.identity id) ~params:(Sql_type.scalar Sql_type.bool)
    [Query.set active (Query.param Sql_type.bool)] in
  let first,second = get (P.use pool (fun session ->
    let first,_ = get (P.find session insert ("first",(true,None))) in
    let second,_ = get (P.find session insert ("second",(true,None))) in
    Ok (first,second))) in
  let ready, signal_ready = Eio.Promise.create () in
  let release, signal_release = Eio.Promise.create () in
  Eio.Fiber.both
    (fun () -> get (P.use pool (fun session -> P.transaction session (fun () ->
      assert (get (P.exec session delete second) = 1);
      Eio.Promise.resolve signal_ready ();
      Eio.Promise.await release;
      Ok ()))))
    (fun () -> Eio.Promise.await ready; Eio.Fiber.both
      (fun () -> expect_error Error.Conflict (P.use pool (fun session ->
        P.update_batch session batch [first;second] false)))
      (fun () -> await_blocked_statement env "upper(query) LIKE 'WITH FW_CANDIDATES%'";
        Eio.Promise.resolve signal_release ()));
  assert (get (P.use pool (fun session -> P.collect session list ())) = [first,("first",(true,None))]);
  Ok ())

let lost_commit () = with_case (fun env pool insert _ list _ _ ->
  let result = P.use pool (fun session -> P.transaction session (fun () ->
    ignore (get (P.find session insert ("uncertain", (true, None))));
    admin env "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name='framework_runtime'";
    Ok ())) in
  expect_error Error.Commit_unknown result;
  P.use pool (fun session -> Alcotest.(check int) "terminated transaction rolled back" 0
    (List.length (get (P.collect session list ()))); Ok ()))

let blocked_query () = with_case ~lock_timeout_ms:100 (fun env pool insert find _ update _ ->
  let id, _ = get (P.use pool (fun s -> P.find s insert ("locked", (true, None)))) in
  P.use pool (fun holder -> P.transaction holder (fun () ->
    ignore (get (P.exec holder update ("holding", id)));
    expect_error Error.Timeout (P.use pool (fun contender -> P.exec contender update ("timeout", id)));
    let cancelled = try
      Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) 0.02) (fun () ->
        ignore (P.use pool (fun contender -> P.transaction contender (fun () ->
          P.exec contender update ("cancelled during query", id))))); false
      with Eio.Time.Timeout -> true in
    Alcotest.(check bool) "in-flight cancellation propagates" true cancelled;
    (* The same session cannot accept a second overlapping request. *)
    ignore (get (P.use pool (fun contender ->
      let result = ref None in
      Eio.Fiber.both
        (fun () -> result := Some (P.exec contender update ("overlap", id)))
        (fun () -> Eio.Time.sleep (Eio.Stdenv.clock env) 0.02;
          expect_error Error.Concurrent_use (P.find_opt contender find id));
      expect_error Error.Timeout (Option.get !result); Ok ())));
    Ok ())))

let waiter_timeout () = with_case ~max_connections:1 ~max_waiting:1 (fun _ pool _ _ list _ _ ->
  ignore (get (P.use pool (fun _ -> expect_error Error.Timeout (P.use pool (fun _ -> Ok ())); Ok ())));
  P.use pool (fun s -> ignore (get (P.collect s list ())); Ok ()))

let result_and_role_bounds () = with_case (fun env pool insert _ list _ _ ->
  ignore (get (P.use pool (fun s -> P.find s insert ("before", (false, None)))));
  let table = "test_notes_" ^ string_of_int !counter in
  admin env ("ALTER TABLE public." ^ table ^ " DROP CONSTRAINT " ^ table ^ "_body_check; UPDATE public." ^ table ^ " SET body=repeat('x', 100000)");
  expect_error Error.Invalid_data (P.use pool (fun s -> P.collect s list ()));
  admin env ("ALTER TABLE public." ^ table ^ " OWNER TO framework_app");
  let cfg = get (P.Config.runtime ~uri:(app_uri ()) ()) in
  expect_error Error.Unsafe_role (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun _ -> Ok ()));
  admin env ("ALTER TABLE public." ^ table ^ " OWNER TO framework_migrator");
  Ok ())

let nested_work () = with_case ~max_connections:1 ~max_waiting:0 (fun _ pool _ _ _ _ _ ->
  let manager = P.unit_of_work pool in
  P.Unit_of_work.run manager (fun _ ->
    expect_error Error.Nested_transaction (P.Unit_of_work.run manager (fun _ -> Ok ()));
    Ok ()))

let swallowed_work_overlap () = with_case (fun _ pool insert _ list _ _ ->
  let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    P.in_work ~pool work (fun session ->
      ignore (get (P.find session insert ("must rollback", (true, None))));
      expect_error Error.Concurrent_use (P.in_work ~pool work (fun _ -> Ok ()));
      Ok ())) in
  expect_error Error.Rollback_only result;
  P.use pool (fun session -> Alcotest.(check int) "overlap cannot commit" 0
    (List.length (get (P.collect session list ()))); Ok ()))

let escaped_transaction () = with_case ~max_connections:1 (fun _ pool insert _ list _ _ ->
  Eio.Switch.run (fun outer ->
    let started, start = Eio.Promise.create () and release, resume = Eio.Promise.create () in
    let finished, finish = Eio.Promise.create () in
    let result = P.use pool (fun session ->
      Eio.Fiber.fork ~sw:outer (fun () ->
        let result = P.transaction session (fun () ->
          ignore (get (P.find session insert ("escaped transaction", (true, None))));
          Eio.Promise.resolve start (); Eio.Promise.await release; Ok ()) in
        Eio.Promise.resolve finish result);
      Eio.Promise.await started; Ok ()) in
    Eio.Promise.resolve resume ();
    ignore (Eio.Promise.await finished);
    expect_error Error.Concurrent_use result;
    P.use pool (fun session -> Alcotest.(check int) "unfinished transaction discarded" 0
      (List.length (get (P.collect session list ()))); Ok ())))

let escaped_borrower () = Eio_main.run (fun env -> Eio.Switch.run (fun outer ->
  let started, start = Eio.Promise.create () and release, resume = Eio.Promise.create () in
  let finished, finish = Eio.Promise.create () in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = get (P.Config.runtime ~max_connections:1 ~uri:(app_uri ()) ()) in
  ignore (get (P.with_pool ~stdenv config (fun pool ->
    Eio.Fiber.fork ~sw:outer (fun () ->
      let result = P.use pool (fun session ->
        Eio.Promise.resolve start (); Eio.Promise.await release;
        expect_error Error.Closed (P.transaction session (fun () -> Ok ()));
        Ok ()) in
      Eio.Promise.resolve finish result);
    Eio.Promise.await started; Ok ())));
  Eio.Promise.resolve resume ();
  expect_error Error.Closed (Eio.Promise.await finished)))

let escaped_query () = with_case ~lock_timeout_ms:100 (fun _ pool insert _ _ update _ ->
  let id, _ = get (P.use pool (fun session -> P.find session insert ("held", (true, None)))) in
  P.use pool (fun holder -> P.transaction holder (fun () ->
    ignore (get (P.exec holder update ("locked", id)));
    Eio.Switch.run (fun outer ->
      let started, start = Eio.Promise.create () and finished, finish = Eio.Promise.create () in
      let result = P.use pool (fun contender ->
        Eio.Fiber.fork ~sw:outer (fun () ->
          Eio.Promise.resolve start ();
          Eio.Promise.resolve finish (P.exec contender update ("escaped", id)));
        Eio.Promise.await started; Ok ()) in
      let query_result = Eio.Promise.await finished in
      expect_error Error.Concurrent_use result;
      expect_error Error.Closed query_result;
      Ok ()))))

let queued_pool_shutdown () = Eio_main.run (fun env -> Eio.Switch.run (fun outer ->
  let started, start = Eio.Promise.create () and release, resume = Eio.Promise.create () in
  let first_done, first_finish = Eio.Promise.create () and queued, queue = Eio.Promise.create () in
  let second_done, second_finish = Eio.Promise.create () in
  let config = get (P.Config.runtime ~max_connections:1 ~checkout_timeout:0.1 ~uri:(app_uri ()) ()) in
  ignore (get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    Eio.Fiber.fork ~sw:outer (fun () -> Eio.Promise.resolve first_finish (P.use pool (fun _ ->
      Eio.Promise.resolve start (); Eio.Promise.await release; Ok ())));
    Eio.Promise.await started;
    Eio.Fiber.fork ~sw:outer (fun () ->
      Eio.Promise.resolve queue ();
      Eio.Promise.resolve second_finish (P.use pool (fun _ -> Alcotest.fail "queued callback entered")));
    Eio.Promise.await queued; Ok ())));
  (* Pool shutdown must release the queued waiter without waiting for user code. *)
  let result = Eio.Promise.await second_done in
  Eio.Promise.resolve resume ();
  ignore (Eio.Promise.await first_done);
  expect_error Error.Closed result))

let connecting_pool_shutdown () = Eio_main.run (fun env -> Eio.Switch.run (fun outer ->
  let accepted, accept = Eio.Promise.create () and release, resume = Eio.Promise.create () in
  let finished, finish = Eio.Promise.create () in
  (* An owned Unix peer accepts the startup packet but never authenticates. This
     isolates cancellation during native connect without any external service. *)
  let path = Sys.getenv "FRAMEWORK_TEST_SOCKET" ^ "/.s.PGSQL.6543" in
  let listener = Eio.Net.listen ~sw:outer ~backlog:1 (Eio.Stdenv.net env) (`Unix path) in
  Eio.Fiber.fork ~sw:outer (fun () ->
    let socket, _ = Eio.Net.accept ~sw:outer listener in
    Eio.Promise.resolve accept (); Eio.Promise.await release; Eio.Flow.close socket);
  let uri = Uri.of_string (app_uri ()) in
  let uri = Uri.with_query uri (("port", ["6543"]) :: List.remove_assoc "port" (Uri.query uri)) |> Uri.to_string in
  let config = get (P.Config.runtime ~uri ()) in
  ignore (get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    Eio.Fiber.fork ~sw:outer (fun () -> Eio.Promise.resolve finish (P.use pool (fun _ -> Alcotest.fail "unauthenticated peer entered")));
    Eio.Promise.await accepted; Ok ())));
  let result = try Some (Eio.Time.Timeout.run_exn
      (Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) 0.2) (fun () -> Eio.Promise.await finished))
    with Eio.Time.Timeout -> None in
  Eio.Promise.resolve resume ();
  ignore (Eio.Promise.await finished);
  match result with None -> Alcotest.fail "shutdown left native connect pending"
  | Some result -> expect_error Error.Closed result))

let warm_role_change () = with_case ~max_connections:1 (fun env pool _ _ list _ _ ->
  let reader_pid () =
    Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line
      (admin_command "SELECT pid FROM pg_stat_activity WHERE usename='framework_app'")
    |> int_of_string in
  let read () = P.use pool (fun session -> ignore (get (P.collect session list ())); Ok ()) in
  for _ = 1 to 8 do get (read ()) done;
  let warmed = reader_pid () in
  admin env "GRANT CREATE ON SCHEMA public TO framework_app";
  Fun.protect ~finally:(fun () -> admin env "REVOKE CREATE ON SCHEMA public FROM framework_app") (fun () ->
    Alcotest.(check int) "same warmed physical backend" warmed (reader_pid ());
    expect_error Error.Unsafe_role
      (P.use pool (fun _ -> Alcotest.fail "the warmed connection admitted privilege drift")));
  let rec drain () =
    let rows = Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line
        (admin_command (Printf.sprintf "SELECT count(*) FROM pg_stat_activity WHERE pid=%d" warmed)) in
    if rows <> "0" then (Eio.Time.sleep (Eio.Stdenv.clock env) 0.02; drain ()) in
  Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds (Eio.Stdenv.mono_clock env) 3.) drain;
  get (read ());
  assert (reader_pid () <> warmed);
  Ok ())

(* The runtime checkout refuses each role attribute and database CREATE on
   the login itself, warm (pooled) and cold. *)
let runtime_role_attributes () = with_case ~max_connections:1 (fun env pool _ _ list _ _ ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let runtime = get (P.Config.runtime ~uri:(app_uri ()) ()) in
  let read () = P.use pool (fun session -> ignore (get (P.collect session list ())); Ok ()) in
  get (read ());
  List.iter (fun (grant, revoke) ->
      admin env grant;
      Fun.protect ~finally:(fun () -> admin env revoke) (fun () ->
        expect_error Error.Unsafe_role (P.use pool (fun _ -> Alcotest.fail ("warm checkout admitted " ^ grant)));
        expect_error Error.Unsafe_role
          (P.with_connection ~stdenv runtime (fun _ -> Alcotest.fail ("connection admitted " ^ grant))));
      get (read ()))
    ["ALTER ROLE framework_app CREATEROLE", "ALTER ROLE framework_app NOCREATEROLE";
     "ALTER ROLE framework_app CREATEDB", "ALTER ROLE framework_app NOCREATEDB";
     "ALTER ROLE framework_app REPLICATION", "ALTER ROLE framework_app NOREPLICATION";
     "ALTER ROLE framework_app BYPASSRLS", "ALTER ROLE framework_app NOBYPASSRLS";
     "ALTER ROLE framework_app SUPERUSER", "ALTER ROLE framework_app NOSUPERUSER";
     "GRANT CREATE ON DATABASE framework_test TO framework_app",
     "REVOKE CREATE ON DATABASE framework_test FROM framework_app"];
  Ok ())

let runtime_role_membership () = with_case ~max_connections:1 (fun env pool _ _ _ _ _ ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let admin_value sql =
    Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line (admin_command sql) in
  let version = int_of_string (admin_value "SHOW server_version_num") in
  let mode = if version >= 160000 then "SET" else "MEMBER" in
  let table = Query.table "role_read_fixture" in
  let visible = Query.column table "visible" Sql_type.int64 in
  let read = Query.Read.select table ~params:Sql_type.unit (Query.field visible)
    ~where:Query.all ~order_by:[Query.asc visible] ~limit:1 in
  let read session =
    Alcotest.(check (list int64)) "inherited read grant remains available" [1L]
      (get (P.collect session (Query.Adapter.read_statement read) ()));
    Ok () in
  let runtime = get (P.Config.runtime ~uri:(app_uri ()) ()) in
  let assert_refused connect =
    expect_error Error.Unsafe_role (connect (fun _ -> Alcotest.fail "unsafe role reached the runtime callback")) in
  admin env {|
    CREATE ROLE runtime_reader NOLOGIN;
    CREATE ROLE runtime_owner NOLOGIN;
    CREATE ROLE runtime_elevated NOLOGIN BYPASSRLS;
    CREATE TABLE public.role_read_fixture (visible bigint);
    INSERT INTO public.role_read_fixture VALUES (1);
    ALTER TABLE public.role_read_fixture OWNER TO runtime_owner;
    GRANT SELECT ON public.role_read_fixture TO runtime_reader;
    GRANT runtime_reader TO framework_app;
  |};
  get (P.use pool read);
  let grant_without_inheritance role =
    if version >= 160000 then
      admin env ("GRANT " ^ role ^ " TO framework_app WITH SET TRUE, INHERIT FALSE")
    else admin env ("ALTER ROLE framework_app NOINHERIT; GRANT " ^ role ^ " TO framework_app") in
  let controls role =
    grant_without_inheritance role;
    Fun.protect ~finally:(fun () ->
        admin env ("REVOKE " ^ role ^ " FROM framework_app; ALTER ROLE framework_app INHERIT")) (fun () ->
      let observed = admin_value ("SELECT pg_has_role('framework_app','" ^ role ^
        "','USAGE')::text || '|' || pg_has_role('framework_app','" ^ role ^ "','" ^ mode ^ "')::text") in
      Alcotest.(check string) "membership is assumable but not inherited" "false|true" observed;
      assert_refused (P.use pool);
      assert_refused (P.with_connection ~stdenv runtime));
    get (P.use pool read) in
  controls "runtime_owner";
  controls "runtime_elevated";
  if version >= 160000 then (
    admin env "GRANT runtime_elevated TO framework_app WITH SET FALSE, INHERIT TRUE";
    let observed = admin_value "SELECT pg_has_role('framework_app','runtime_elevated','USAGE')::text || '|' ||
      pg_has_role('framework_app','runtime_elevated','SET')::text" in
    Alcotest.(check string) "inherit-only grant cannot assume a role attribute" "true|false" observed;
    get (P.use pool read);
    admin env "REVOKE runtime_elevated FROM framework_app";
    admin env "GRANT runtime_elevated TO framework_app WITH ADMIN TRUE, SET FALSE, INHERIT FALSE";
    Fun.protect ~finally:(fun () -> admin env "REVOKE runtime_elevated FROM framework_app") (fun () ->
      assert_refused (P.use pool)));
  admin env "CREATE ROLE runtime_intermediary NOLOGIN";
  if version >= 160000 then
    admin env "GRANT runtime_elevated TO runtime_intermediary WITH SET TRUE, INHERIT FALSE;
      GRANT runtime_intermediary TO framework_app WITH ADMIN TRUE, SET FALSE, INHERIT FALSE"
  else admin env "GRANT runtime_intermediary TO framework_app WITH ADMIN OPTION";
  Fun.protect ~finally:(fun () -> admin env "REVOKE runtime_intermediary FROM framework_app") (fun () ->
    let administration = admin_value
      "SELECT pg_has_role('framework_app','runtime_intermediary','MEMBER WITH ADMIN OPTION')::text" in
    Alcotest.(check string) "runtime administers its intermediary membership" "true" administration;
    if version >= 160000 then (
      let observed = admin_value "SELECT pg_has_role('framework_app','runtime_elevated','SET')::text || '|' ||
        pg_has_role('runtime_intermediary','runtime_elevated','SET')::text" in
      Alcotest.(check string) "only intermediary can currently assume the elevated role" "false|true" observed);
    assert_refused (P.use pool);
    assert_refused (P.with_connection ~stdenv runtime));
  get (P.use pool read);
  admin env "ALTER ROLE framework_app SET role TO runtime_reader";
  Fun.protect ~finally:(fun () -> admin env "ALTER ROLE framework_app RESET role") (fun () ->
    assert_refused (P.with_connection ~stdenv runtime));
  get (P.use pool read);
  let migration = get (P.Config.migration ~uri:(migration_uri ()) ()) in
  P.with_connection ~stdenv migration (fun session ->
    P.schema session (Schema.create_table (Query.table "runtime_role_migration_control") [Schema.id "id"])))

let mutation_decode_rollback () = with_case (fun env pool insert _ list _ _ ->
  let table = "test_notes_" ^ string_of_int !counter in
  admin env ("ALTER TABLE public." ^ table ^ " DROP CONSTRAINT " ^ table ^ "_body_check; " ^
    "CREATE FUNCTION public." ^ table ^ "_rewrite() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN NEW.body := repeat('x', 500); RETURN NEW; END $$; " ^
    "CREATE TRIGGER rewrite BEFORE INSERT ON public." ^ table ^ " FOR EACH ROW EXECUTE FUNCTION public." ^ table ^ "_rewrite()");
  expect_error Error.Invalid_data (P.use pool (fun session -> P.find session insert ("valid input", (true, None))));
  P.use pool (fun session -> Alcotest.(check int) "decode error rolls back mutation" 0
    (List.length (get (P.collect session list ()))); Ok ()))

let lexical_joins () = with_case (fun _ pool _ _ _ _ _ ->
  P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    let first = get (P.in_work ~pool work (fun session -> Ok session)) in
    P.in_work ~pool work (fun current ->
      let unexpected () = Alcotest.fail "nested transaction callback entered" in
      expect_error Error.Nested_transaction (P.transaction current unexpected);
      expect_error Error.Closed (P.transaction first unexpected);
      Ok ())))

let service_isolation () = with_case (fun env pool insert find _ update _ ->
  (* with_case creates the table on a migration connection. The runtime pool
     connects lazily, after this disposable role's default has changed. *)
  admin env "ALTER ROLE framework_app SET default_transaction_isolation TO 'repeatable read'";
  Fun.protect ~finally:(fun () -> admin env "ALTER ROLE framework_app RESET default_transaction_isolation") (fun () ->
    let id, _ = get (P.use pool (fun session -> P.find session insert ("initial", (true, None)))) in
    let read session =
      let _, (body, _) = Option.get (get (P.find_opt session find id)) in body in
    let change body = Alcotest.(check int) "independent writer" 1
      (get (P.use pool (fun writer -> P.exec writer update (body, id)))) in
    ignore (get (P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
      P.in_work ~pool work (fun session ->
        Alcotest.(check string) "initial snapshot" "initial" (read session);
        change "service";
        Alcotest.(check string) "fresh service snapshot" "service" (read session);
        Ok ()))));
    P.use pool (fun session -> P.transaction session (fun () ->
      Alcotest.(check string) "legacy first read" "service" (read session);
      change "legacy";
      Alcotest.(check string) "legacy repeatable snapshot" "service" (read session);
      Ok ()))))

let runtime_isolation () = with_case (fun _ pool insert find _ update _ ->
  let verify isolation initial updated expected =
    let id, _ = get (P.use pool (fun writer -> P.find writer insert (initial, (true, None)))) in
    let read session =
      let _, (body, _) = Option.get (get (P.find_opt session find id)) in body in
    P.use pool (fun session -> P.transaction_at isolation session (fun () ->
      Alcotest.(check string) "initial snapshot" initial (read session);
      let changed = get (P.use pool (fun writer -> P.exec writer update (updated, id))) in
      Alcotest.(check int) "independent commit" 1 changed;
      Alcotest.(check string) "second read" expected (read session);
      Ok ())) in
  get (verify P.Read_committed "first" "second" "second");
  get (verify P.Repeatable_read "third" "fourth" "third");
  verify P.Serializable "fifth" "sixth" "fifth")

let concurrent_update_conflict () = with_case (fun _ pool insert find _ update _ ->
  let id, _ = get (P.use pool (fun session -> P.find session insert ("original", (true, None)))) in
  let calls = ref 0 in
  let result = P.use pool (fun session -> P.transaction_at P.Serializable session (fun () ->
    incr calls;
    ignore (get (P.find_opt session find id));
    ignore (get (P.use pool (fun writer -> P.exec writer update ("committed", id))));
    P.exec session update ("overwritten", id))) in
  expect_error Error.Conflict result;
  Alcotest.(check int) "callback ran once" 1 !calls;
  P.use pool (fun session ->
    let _, (body, _) = Option.get (get (P.find_opt session find id)) in
    Alcotest.(check string) "committed writer retained" "committed" body;
    Ok ()))

let commit_conflict () = with_case (fun _ pool insert _ list update _ ->
  let add body = fst (get (P.use pool (fun session -> P.find session insert (body, (true, None))))) in
  let left = add "left" in
  let right = add "right" in
  let result = P.use pool (fun outer -> P.transaction_at P.Serializable outer (fun () ->
    ignore (get (P.collect outer list ()));
    let inner_result = P.use pool (fun inner -> P.transaction_at P.Serializable inner (fun () ->
      ignore (get (P.collect inner list ()));
      ignore (get (P.exec outer update ("outer write", left)));
      ignore (get (P.exec inner update ("inner write", right)));
      Ok ())) in
    get inner_result;
    Ok ())) in
  expect_error Error.Conflict result;
  P.use pool (fun session ->
    let rows = get (P.collect session list ()) in
    Alcotest.(check (list string)) "only the inner transaction committed"
      ["left"; "inner write"] (List.map (fun (_, (body, _)) -> body) rows);
    Ok ()))

let suspended_join () = with_case ~max_connections:1 (fun _ pool insert _ list _ _ ->
  Eio.Switch.run (fun outer ->
    let started, start = Eio.Promise.create () and release, resume = Eio.Promise.create () in
    let finished, finish = Eio.Promise.create () in
    let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
      Eio.Fiber.fork ~sw:outer (fun () ->
        let result = P.in_work ~pool work (fun session ->
          ignore (get (P.find session insert ("suspended", (true, None))));
          Eio.Promise.resolve start (); Eio.Promise.await release; Ok ()) in
        Eio.Promise.resolve finish result);
      Eio.Promise.await started; Ok ()) in
    Eio.Promise.resolve resume ();
    expect_error Error.Closed (Eio.Promise.await finished);
    expect_error Error.Rollback_only result;
    P.use pool (fun session -> Alcotest.(check int) "suspended join rolled back" 0
      (List.length (get (P.collect session list ()))); Ok ())))

let joined_statements ~opaque () = with_case ~max_connections:1 (fun env pool insert find list update _ ->
  let table = "test_notes_" ^ string_of_int !counter in
  let witness = table ^ "_updates" in
  admin env ("SET ROLE framework_migrator; " ^
    "CREATE TABLE public." ^ witness ^ " (statements bigint NOT NULL); " ^
    "INSERT INTO public." ^ witness ^ " VALUES (0); " ^
    "GRANT SELECT, UPDATE ON public." ^ witness ^ " TO framework_app; " ^
    "CREATE FUNCTION public." ^ witness ^ "_record() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " ^
    "UPDATE public." ^ witness ^ " SET statements = statements + 1; RETURN NULL; END $$; " ^
    "CREATE TRIGGER record_update AFTER UPDATE ON public." ^ table ^
    " FOR EACH STATEMENT EXECUTE FUNCTION public." ^ witness ^ "_record()");
  let witness_table = Query.table witness in
  let count = Query.find witness_table ~params:Sql_type.unit
    (Query.field (Query.column witness_table "statements" Sql_type.int64)) ~where:Query.all in
  let check_count session label expected =
    Alcotest.(check (option int64)) label (Some expected) (get (P.find_opt session count ())) in
  ignore (get (P.use pool (fun session ->
    check_count session "initial statement count" 0L;
    Alcotest.(check int) "legitimate UPDATE matches no rows" 0
      (get (P.exec session update ("control", 0L)));
    check_count session "statement trigger recorded the zero-row UPDATE" 1L;
    Ok ())));
  let expired = ref None and expired_access = ref None in
  let check_closed () =
    let session = Option.get !expired and access = Option.get !expired_access in
    (* Identity values start at one. These probes have an empty result set
       even if a guard regresses. *)
    expect_error Error.Closed (P.find_opt session find 0L);
    expect_error Error.Closed (P.exec session update ("unused", 0L));
    expect_error Error.Closed (P.transaction session (fun () -> Alcotest.fail "expired callback entered"));
    expect_error Error.Closed (P.Work.find_opt access find 0L);
    expect_error Error.Closed (P.Work.exec access update ("unused", 0L)) in
  ignore (get (P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    expired := Some (get (P.in_work ~pool work (fun session -> Ok session)));
    expired_access := Some (get (P.Work.with_access ~pool work (fun access -> Ok access)));
    let writes put =
      ignore (get (put ("first", (true, None))));
      check_closed ();
      ignore (get (put ("second", (true, None)))); Ok () in
    if opaque then P.Work.with_access ~pool work (fun a -> writes (P.Work.find a insert))
    else P.in_work ~pool work (fun s -> writes (P.find s insert)))));
  P.use pool (fun session ->
    check_closed ();
    let bodies = List.map (fun (_, (body, _)) -> body) (get (P.collect session list ())) in
    Alcotest.(check (list string)) "live writes committed" ["first"; "second"] bodies;
    check_count session "only the legitimate UPDATE reached PostgreSQL" 1L;
    Ok ()))

let access_errors () = with_case ~max_connections:1 (fun env pool insert _ list _ _ ->
  let run = P.Unit_of_work.run (P.unit_of_work pool) in
  let rejected _ = Alcotest.fail "unexpected join" in
  let config = get (P.Config.runtime ~uri:(app_uri ()) ()) in
  ignore (get (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun other ->
    run (fun work -> P.Work.with_access ~pool work (fun a ->
      expect_error Error.Closed (P.Work.with_access ~pool:other work rejected);
      expect_error Error.Closed (on_foreign_domain (fun () -> P.Work.with_access ~pool work rejected));
      expect_error Error.Closed (on_foreign_domain (fun () -> P.Work.collect a list ()));
      Alcotest.(check int) "owner retained access" 0 (List.length (get (P.Work.collect a list ())));
      Ok ())))));
  let rollback callback =
    expect_error Error.Rollback_only (run (fun work ->
      ignore (get (P.Work.with_access ~pool work (fun a -> P.Work.find a insert ("partial", (true, None)))));
      callback work; Ok ())) in
  rollback (fun work ->
    expect_error Error.Conflict (P.Work.with_access ~pool work (fun _ -> Error Error.Conflict)));
  rollback (fun work ->
    let exception Callback in
    try ignore (P.Work.with_access ~pool work (fun _ -> raise Callback)); Alcotest.fail "exception lost"
    with Callback -> ());
  rollback (fun work ->
    let entered, enter = Eio.Promise.create () in
    Eio.Fiber.first
      (fun () -> ignore (P.Work.with_access ~pool work (fun a ->
        Eio.Promise.resolve enter a; Eio.Fiber.await_cancel ())))
      (fun () -> ignore (Eio.Promise.await entered));
    expect_error Error.Closed (P.Work.collect (Eio.Promise.await entered) list ());
    ignore (get (P.in_work ~pool work (fun _ -> Ok ()))));
  rollback (fun work ->
    ignore (get (P.Work.with_access ~pool work (fun _ ->
      expect_error Error.Concurrent_use (P.in_work ~pool work rejected); Ok ()))));
  rollback (fun work ->
    ignore (get (P.in_work ~pool work (fun _ ->
      expect_error Error.Concurrent_use (P.Work.with_access ~pool work rejected); Ok ()))));
  rollback (fun work ->
    ignore (get (P.Work.with_access ~pool work (fun a ->
      expect_error Error.Conflict (P.Work.find a insert ("partial", (true, None))); Ok ()))));
  P.use pool (fun s -> Alcotest.(check int) "partial writes rolled back" 0 (List.length (get (P.collect s list ()))); Ok ()))

let work_during_commit () = with_case ~statement_timeout_ms:10000 ~lock_timeout_ms:9000 (fun env pool insert find list update _ ->
  let id, _ = get (P.use pool (fun s -> P.find s insert ("gate", (true, None)))) in
  let table = "public.test_notes_" ^ string_of_int !counter in
  admin env ("CREATE FUNCTION " ^ table ^ "_gate() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN " ^
    "PERFORM id FROM " ^ table ^ " WHERE id = " ^ Int64.to_string id ^ " FOR UPDATE; RETURN NULL; END $$; " ^
    "CREATE CONSTRAINT TRIGGER gate AFTER INSERT ON " ^ table ^
    " DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION " ^ table ^ "_gate()");
  Eio.Switch.run (fun sw ->
    let captured, capture = Eio.Promise.create () and finished, finish = Eio.Promise.create () in
    ignore (get (P.use pool (fun holder -> P.transaction holder (fun () ->
      ignore (get (P.exec holder update ("holding", id)));
      Eio.Fiber.fork ~sw (fun () ->
        let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
          let session = get (P.in_work ~pool work (fun s -> Ok s)) in
          let access = get (P.Work.with_access ~pool work (fun a ->
            ignore (get (P.Work.find a insert ("committed", (true, None)))); Ok a)) in
          Eio.Promise.resolve capture (work, session, access); Ok ()) in
        Eio.Promise.resolve finish result);
      let work, session, access = Eio.Promise.await captured in
      await_blocked ~timeout:7. env ~commit:true;
      let rejected _ = Alcotest.fail "closed work entered while committing" in
      expect_error Error.Closed (P.in_work ~pool work rejected);
      expect_error Error.Closed (P.Work.with_access ~pool work rejected);
      expect_error Error.Closed (P.find_opt session find 0L);
      expect_error Error.Closed (P.Work.find_opt access find 0L);
      Ok ()))));
    ignore (get (Eio.Promise.await finished));
    P.use pool (fun s -> Alcotest.(check int) "held commit completed" 2 (List.length (get (P.collect s list ()))); Ok ())))

let pending_join ~close_outer () = with_case ~lock_timeout_ms:2000 (fun env pool insert find _ update _ ->
  let id, _ = get (P.use pool (fun s -> P.find s insert ("row", (true, None)))) in
  Eio.Switch.run (fun sw ->
    ignore (get (P.use pool (fun holder -> P.transaction holder (fun () ->
      ignore (get (P.exec holder update ("holder", id)));
      let finished, finish = Eio.Promise.create () in
      let result = P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
        let query a = Eio.Promise.resolve finish (P.Work.exec a update ("pending", id)); Ok () in
        if close_outer then begin
          Eio.Fiber.fork ~sw (fun () -> ignore (P.Work.with_access ~pool work query));
          await_blocked env ~commit:false; Ok ()
        end else P.Work.with_access ~pool work (fun a ->
          Eio.Fiber.fork ~sw (fun () -> ignore (query a));
          await_blocked env ~commit:false; Ok ())) in
      expect_error Error.Rollback_only result;
      expect_error Error.Closed (Eio.Promise.await finished);
      Ok ()))));
    P.use pool (fun s ->
      let _, (body, _) = Option.get (get (P.find_opt s find id)) in
      Alcotest.(check string) "blocked write discarded" "holder" body; Ok ())))

let lock_case f () = with_case ~lock_timeout_ms:2000 (fun env pool _ _ _ _ _ ->
  f ~admin:(admin env) ~observe:(fun sql ->
    Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.line (admin_command sql))
    ~blocked:(await_blocked_statement env) pool)

let () = Alcotest.run "PostgreSQL" ["real database", [
  Alcotest.test_case "transaction entry observes lexical join" `Quick lexical_joins;
  Alcotest.test_case "service isolation overrides role default" `Quick service_isolation;
  Alcotest.test_case "work exit closes a suspended join" `Quick suspended_join;
  Alcotest.test_case "fresh legacy join across statements" `Quick (joined_statements ~opaque:false);
  Alcotest.test_case "fresh opaque join across statements" `Quick (joined_statements ~opaque:true);
  Alcotest.test_case "access errors, overlap and ownership" `Quick access_errors;
  Alcotest.test_case "work closes before blocked COMMIT" `Quick work_during_commit;
  Alcotest.test_case "join exit drains a blocked statement" `Quick (pending_join ~close_outer:false);
  Alcotest.test_case "work exit drains a blocked join" `Quick (pending_join ~close_outer:true);
  Alcotest.test_case "unentered work rejects foreign domain" `Quick (foreign_work ~already_entered:false);
  Alcotest.test_case "entered work rejects foreign domain" `Quick (foreign_work ~already_entered:true);
  Alcotest.test_case "manager rejects foreign domain without an Eio scheduler" `Quick foreign_manager;
  Alcotest.test_case "session and transaction reject foreign domain" `Quick foreign_session;
  Alcotest.test_case "nested public unit of work" `Quick nested_work;
  Alcotest.test_case "swallowed work overlap rolls back" `Quick swallowed_work_overlap;
  Alcotest.test_case "escaped transaction cannot return to pool" `Quick escaped_transaction;
  Alcotest.test_case "pool revokes escaped borrowers" `Quick escaped_borrower;
  Alcotest.test_case "borrow exit drains pending query" `Quick escaped_query;
  Alcotest.test_case "pool shutdown cancels queued waiters" `Quick queued_pool_shutdown;
  Alcotest.test_case "pool shutdown cancels connecting borrowers" `Quick connecting_pool_shutdown;
  Alcotest.test_case "warm checkout revalidates role" `Quick warm_role_change;
  Alcotest.test_case "runtime role checks assumption and delegation" `Quick runtime_role_membership;
  Alcotest.test_case "runtime role refuses role attributes and database CREATE" `Quick runtime_role_attributes;
  Alcotest.test_case "mutation result failure rolls back" `Quick mutation_decode_rollback;
  Alcotest.test_case "configuration rejects insecure defaults" `Quick configuration;
  Alcotest.test_case "configuration refuses every TCP form" `Quick tcp_refusal_variants;
  Alcotest.test_case "runtime partitions conserve ordered worker budgets" `Quick partition_budgets;
  Alcotest.test_case "runtime partitions reject invalid and unaffordable counts" `Quick reject_invalid_partitions;
  Alcotest.test_case "runtime partitions preserve endpoint, login policy and session timeouts" `Quick partitions_preserve_connection_settings;
  Alcotest.test_case "runtime partitions preserve private socket checks" `Quick partitions_preserve_private_directory;
  Alcotest.test_case "typed CRUD and hostile bound input" `Quick crud;
  Alcotest.test_case "restrictive foreign keys map to conflict" `Quick restrictive_foreign_key;
  Alcotest.test_case "serializable conflict at commit" `Quick commit_conflict;
  Alcotest.test_case "serializable update conflict does not replay" `Quick concurrent_update_conflict;
  Alcotest.test_case "runtime isolation across concurrent commits" `Quick runtime_isolation;
  Alcotest.test_case "grouped disjunction and optional fields" `Quick grouped_filters;
  Alcotest.test_case "bounded single and composite group counts" `Quick grouped_counts;
  Alcotest.test_case "typed ordered comparisons and inclusive ranges" `Quick ordered_filters;
  Alcotest.test_case "atomic typed multi-row insert" `Quick bulk_insert;
  Alcotest.test_case "atomic typed upsert and conflict targets" `Quick bulk_upsert;
  Alcotest.test_case "overlapping upserts serialize on the arbiter" `Quick concurrent_upsert;
  Alcotest.test_case "bounded update and delete require exact stable keys" `Quick batch_mutations;
  Alcotest.test_case "concurrent key deletion rolls back a guarded batch" `Quick concurrent_missing_batch_key;
  Alcotest.test_case "ordinary batches exclude inherited child rows" `Quick ordinary_batch_ignores_inheritance;
  Alcotest.test_case "partitioned batches require a valid parent arbiter" `Quick partitioned_batch_requires_parent_arbiter;
  Alcotest.test_case "filtered counts and existence" `Quick aggregates;
  Alcotest.test_case "bounded decimal integer sums and averages" `Quick integer_aggregates;
  Alcotest.test_case "integer aggregate result does not truncate to success" `Quick integer_aggregate_wire_bound;
  Alcotest.test_case "bound literal text prefix and substring" `Quick literal_text_filters;
  Alcotest.test_case "wildcard patterns keep bound text literal" `Quick wildcard_text_filters;
  Alcotest.test_case "required and nullable equality" `Quick equality;
  Alcotest.test_case "application role cannot own schema" `Quick privileges;
  Alcotest.test_case "rollback and swallowed failures" `Quick rollback;
  Alcotest.test_case "exceptions and cancellation" `Quick exceptions_and_cancellation;
  Alcotest.test_case "scope lifetime and unit of work" `Quick scope_and_work;
  Alcotest.test_case "bounded admission" `Quick admission;
  Alcotest.test_case "parameter byte bound" `Quick oversized_input;
  Alcotest.test_case "commit acknowledgement lost, no replay" `Quick lost_commit;
  Alcotest.test_case "lock timeout, in-flight cancellation and overlap" `Quick blocked_query;
  Alcotest.test_case "bounded waiting and recovery" `Quick waiter_timeout;
  Alcotest.test_case "oversized stored data and table ownership" `Quick result_and_role_bounds;
  Alcotest.test_case "ordered skip locked across workers" `Quick (lock_case Storage_lock_fixture.available_rows);
  Alcotest.test_case "owner and status after competing commit" `Quick (lock_case Storage_lock_fixture.committed_state);
  Alcotest.test_case "post-wait database time" `Quick (lock_case Storage_lock_fixture.clock_wait);
  Alcotest.test_case "owner-scoped resource updates" `Quick (lock_case Storage_lock_fixture.ownership);
  Alcotest.test_case "expiry during final child lock" `Quick (lock_case (Storage_lock_fixture.final_child_wait ~transfer:false));
  Alcotest.test_case "ownership transfer during final child lock" `Quick (lock_case (Storage_lock_fixture.final_child_wait ~transfer:true));
  Alcotest.test_case "independent key and deletion during wait" `Quick (lock_case Storage_lock_fixture.key_release);
  Alcotest.test_case "inconsistent locked rows roll back" `Quick (lock_case Storage_lock_fixture.inconsistent);
  Alcotest.test_case "targeted competing first-time inserts" `Quick (lock_case Storage_lock_fixture.insert_race);
  Alcotest.test_case "lock cancellation and clock failure recovery" `Quick (lock_case Storage_lock_fixture.access_failures);
  Alcotest.test_case "runtime catalog presence after grant changes" `Quick catalog_presence
]]
