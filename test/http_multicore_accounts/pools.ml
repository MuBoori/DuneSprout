open Framework_db
module P = Postgres

let get = function Ok x -> x | Error e -> failwith (Error.code e)
let check label condition = if not condition then failwith label
let expect expected = function
  | Error actual when actual = expected -> ()
  | _ -> failwith ("expected " ^ Error.code expected)
let reject _ = failwith "refused checkout entered its callback"

let table = Query.table "multicore_rows"
let owner = Query.column table "owner" Sql_type.int64
let insert = Query.insert table ~params:(Sql_type.scalar Sql_type.int64)
    [Query.set owner (Query.param Sql_type.int64)] ~returning:(Query.field owner)
let rows = Query.select table ~params:Sql_type.unit (Query.field owner) ~where:Query.all
    ~order_by:[Query.asc owner] ~limit:3

let admin env sql =
  let argv = [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-XqwAt"; "-v"; "ON_ERROR_STOP=1";
              "-h"; Sys.getenv "FRAMEWORK_TEST_SOCKET"; "-U"; "framework_admin"; "-d"; "framework_test"; "-c"; sql] in
  Eio.Process.parse_out (Eio.Stdenv.process_mgr env) Eio.Buf_read.take_all argv

let backend_count env =
  let query = "SELECT count(*) FROM pg_stat_activity WHERE usename='framework_app' AND datname=current_database()" in
  int_of_string (String.trim (admin env query))

let () = Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 20. @@ fun () ->
  let stdenv = (env :> Caqti_eio.stdenv) and mgr = Eio.Stdenv.domain_mgr env in
  let migration = get (P.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  get (P.with_connection ~stdenv migration (fun conn -> P.schema conn
      (Schema.create_table table [Schema.column ~unique:true "owner" Sql_type.int64])));
  ignore (admin env "GRANT SELECT, INSERT ON public.multicore_rows TO framework_app");
  let config = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI")
      ~max_connections:4 ~max_waiting:1 ~checkout_timeout:0.3 ()) in
  let configs = Result.get_ok (Account_bootstrap.partition_primary ~parts:2 config) in
  let a_open, open_a = Eio.Promise.create () and b_done, commit_b = Eio.Promise.create () in
  let one_peer_lease, peer_ready = Eio.Promise.create () in
  let checked_spare, finish_spare = Eio.Promise.create () in
  let held = Array.init 2 (fun _ -> Eio.Promise.create ()) in
  let check_queues, inspect = Eio.Promise.create () in
  let run i cfg = Eio.Domain_manager.run mgr @@ fun () ->
    Eio.Switch.run @@ fun outer ->
    let release, wake = Eio.Promise.create () in
    let pool, session, queued = get (P.with_pool ~stdenv cfg (fun pool ->
      get (P.use pool (fun session -> P.transaction_at P.Repeatable_read session (fun () ->
        if i = 0 then (
          ignore (get (P.find session insert 0L));
          Eio.Promise.resolve open_a ();
          Eio.Promise.await b_done;
          check "worker A lost its transaction snapshot" (get (P.collect session rows ()) = [0L]))
        else (
          Eio.Promise.await a_open;
          check "worker B saw uncommitted data" (get (P.collect session rows ()) = []);
          ignore (get (P.find session insert 1L)));
        Ok ())));
      if i = 1 then Eio.Promise.resolve commit_b ();
      (* Lease both local connections. The first worker has one queue slot;
         the second has zero. No user callback begins on a queued lease. *)
      let lease () =
        let ready, enter = Eio.Promise.create () in
        Eio.Fiber.fork ~sw:outer (fun () -> ignore (P.use pool (fun session ->
          Eio.Promise.resolve enter session;
          Eio.Promise.await release; Ok ())));
        Eio.Promise.await ready in
      let session = lease () in
      if i = 1 then (
        Eio.Promise.resolve peer_ready ();
        Eio.Promise.await checked_spare);
      ignore (lease ());
      if i = 0 then (
        Eio.Promise.await one_peer_lease;
        check "spare partition opened an extra backend" (backend_count env = 3);
        expect Error.Timeout (P.use pool reject);
        Eio.Promise.resolve finish_spare ());
      Eio.Promise.resolve (snd held.(i)) (pool, session);
      Eio.Promise.await check_queues;
      let queue () = Eio.Fiber.fork_promise ~sw:outer (fun () -> P.use pool reject) in
      let pending = if i = 1 then (
        expect Error.Busy (P.use pool reject); None)
      else (
        let timed = queue () in
        expect Error.Busy (P.use pool reject);
        expect Error.Timeout (Eio.Promise.await_exn timed);
        let cancelled = Eio.Fiber.first
            (fun () -> ignore (P.use pool reject); false)
            (fun () -> Eio.Fiber.yield (); true) in
        check "queued cancellation failed" cancelled;
        let pending = queue () in
        expect Error.Busy (P.use pool reject);
        Some pending) in
      Ok (pool, session, pending))) in
    Eio.Promise.resolve wake ();
    Option.iter (fun p -> expect Error.Closed (Eio.Promise.await_exn p)) queued;
    expect Error.Closed (P.use pool reject);
    expect Error.Closed (P.collect session rows ()) in
  Eio.Switch.run (fun sw ->
    let workers = List.mapi (fun i cfg -> Eio.Fiber.fork_promise ~sw (fun () -> run i cfg)) configs in
    (* Observe the live foreign handles on the coordinating domain. *)
    Array.iter (fun (ready, _) ->
      let pool, session = Eio.Promise.await ready in
      expect Error.Closed (P.use pool reject);
      expect Error.Closed (P.collect session rows ())) held;
    check "partitioned pool total differed from four backends" (backend_count env = 4);
    Eio.Promise.resolve inspect ();
    List.iter Eio.Promise.await_exn workers);
  check "closed pools retained a backend" (backend_count env = 0);
  check "both committed rows visible after join"
    (String.trim (admin env "SELECT array_agg(owner ORDER BY owner) FROM public.multicore_rows") = "{0,1}");
  print_endline "PASS two owned pools: four backends, one total waiter, transaction isolation, timeout/cancel, queued shutdown and revoked handles"
