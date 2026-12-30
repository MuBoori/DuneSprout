open Framework_db
module P = Postgres
module Pools = P.Domain_pools

let get = function Ok value -> value | Error e -> failwith (Error.message e)
let expect expected = function
  | Error e when e = expected -> ()
  | Error e -> failwith (Error.message e)
  | Ok _ -> failwith "unexpected success"

let () = Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn env#clock 25. @@ fun () ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config max_connections max_waiting =
    get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI")
      ~max_connections ~max_waiting ~checkout_timeout:45. ()) in
  expect Error.Invalid_config (Pools.prepare ~stdenv (config 1 0));
  let session_count () =
    let args = [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-XqAtw"; "-h"; Sys.getenv "FRAMEWORK_TEST_SOCKET";
      "-U"; "framework_admin"; "-d"; "framework_test"; "-c";
      "SELECT count(*) FROM pg_stat_activity WHERE usename='framework_app'"] in
    Eio.Process.parse_out env#process_mgr Eio.Buf_read.line args |> int_of_string in
  let rec await_drain () =
    if session_count () <> 0 then (
      Eio.Time.sleep env#clock 0.02; await_drain ()) in
  let first, second = get (Pools.prepare ~stdenv (config 3 1)) in
  await_drain ();
  let ready1, publish1 = Eio.Promise.create () and ready2, publish2 = Eio.Promise.create () in
  let drain, finish = Eio.Promise.create () in
  let wait held release =
    Eio.Promise.resolve release held; Eio.Promise.await drain; Ok () in
  let run slot f () = Eio.Domain_manager.run env#domain_mgr (fun () ->
    get (Pools.with_pool ~stdenv slot f)) in
  Eio.Fiber.all [
    run first (fun pool -> try P.use pool (fun _ -> P.use pool (fun _ ->
      Eio.Switch.run (fun sw ->
        Eio.Fiber.fork ~sw (fun () -> ignore (get (P.use pool (fun _ -> Ok ()))));
        expect Error.Busy (P.use pool (fun _ -> Ok ()));
        ignore (wait pool publish1);
        (* Both outer leases still own the connections. Cancel this waiter. *)
        raise Exit))) with Exit -> Ok ());
    run second (fun pool -> P.use pool (fun _ ->
      expect Error.Busy (P.use pool (fun _ -> Ok ()));
      wait pool publish2));
    (fun () ->
      let a = Eio.Promise.await ready1 and b = Eio.Promise.await ready2 in
      expect Error.Closed (P.use a (fun _ -> Ok ()));
      expect Error.Closed (P.use b (fun _ -> Ok ()));
      expect Error.Closed (Pools.with_pool ~stdenv first (fun _ -> Ok ()));
      assert (session_count () = 3);
      Eio.Promise.resolve finish ())
  ];
  expect Error.Closed (Pools.with_pool ~stdenv second (fun _ -> Ok ()));
  await_drain ();
  let invalid_role = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_ADMIN_URI") ()) in
  expect Error.Unsafe_role (Pools.prepare ~stdenv invalid_role);
  let failed, cancelled = get (Pools.prepare ~stdenv (config 2 0)) in
  let alter sql =
    Eio.Process.run env#process_mgr [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-Xqw"; "-v"; "ON_ERROR_STOP=1";
      "-h"; Sys.getenv "FRAMEWORK_TEST_SOCKET"; "-U"; "framework_admin"; "-d"; "framework_test"; "-c"; sql] in
  (* Checkouts revalidate the role after preparation and before user code. *)
  alter "ALTER ROLE framework_app CREATEDB";
  Fun.protect ~finally:(fun () -> alter "ALTER ROLE framework_app NOCREATEDB") (fun () ->
    expect Error.Unsafe_role (Pools.with_pool ~stdenv failed (fun _ -> failwith "unsafe role admitted")));
  expect Error.Closed (Pools.with_pool ~stdenv failed (fun _ -> Ok ()));
  let entered, publish = Eio.Promise.create () in
  Eio.Fiber.first
    (run cancelled (fun pool -> P.use pool (fun _ ->
       Eio.Promise.resolve publish (); Eio.Fiber.await_cancel ())))
    (fun () -> Eio.Promise.await entered);
  expect Error.Closed (Pools.with_pool ~stdenv cancelled (fun _ -> Ok ()));
  await_drain ();
  print_endline "Two domain pools held three backend sessions and one pending checkout; all sessions drained."
