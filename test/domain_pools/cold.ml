open Framework_db
module P = Postgres

let get = function Ok value -> value | Error error -> failwith (Error.message error)
let socket_dir () = Sys.getenv "FRAMEWORK_TEST_SOCKET"

let app_connections env =
  let args = [Sys.getenv "FRAMEWORK_TEST_PSQL"; "-XqAtw"; "-h"; socket_dir ();
    "-U"; "framework_admin"; "-d"; "framework_test"; "-c";
    "SELECT count(*) FROM pg_catalog.pg_stat_activity WHERE usename='framework_app'"] in
  Eio.Process.parse_out env#process_mgr Eio.Buf_read.line args |> int_of_string

let await_no_connections env =
  Eio.Time.with_timeout_exn env#clock 5. (fun () ->
    let rec wait () =
      if app_connections env <> 0 then (Eio.Time.sleep env#clock 0.01; wait ()) in
    wait ())

let race env stdenv config =
  let ready1, start1 = Eio.Promise.create () and ready2, start2 = Eio.Promise.create () in
  let live1, opened1 = Eio.Promise.create () and live2, opened2 = Eio.Promise.create () in
  let go, begin_dials = Eio.Promise.create () and stop, finish = Eio.Promise.create () in
  let connect ready opened () =
    Eio.Domain_manager.run env#domain_mgr (fun () ->
      Eio.Promise.resolve ready ();
      Eio.Promise.await go;
      get (P.with_connection ~stdenv config (fun _ ->
        Eio.Promise.resolve opened ();
        Eio.Promise.await stop;
        Ok ()))) in
  Eio.Fiber.all [
    connect start1 opened1;
    connect start2 opened2;
    (fun () ->
      Eio.Promise.await ready1;
      Eio.Promise.await ready2;
      Eio.Promise.resolve begin_dials ();
      Eio.Promise.await live1;
      Eio.Promise.await live2;
      assert (app_connections env = 2);
      Eio.Promise.resolve finish ());
  ];
  await_no_connections env;
  print_endline "Fresh process raced two approved domain connections and drained both backends."

exception Cancel_first_connect

let cancel env stdenv config =
  let port = 6543 in
  let fake_uri = Printf.sprintf "postgresql:///?host=%s&port=%d&dbname=framework_test&user=framework_app"
      (socket_dir ()) port in
  let fake_config = get (P.Config.runtime ~uri:fake_uri ()) in
  let path = Printf.sprintf "%s/.s.PGSQL.%d" (socket_dir ()) port in
  Eio.Switch.run @@ fun sw ->
  let listener = Eio.Net.listen ~sw ~backlog:1 env#net (`Unix path) in
  let stalled, notify_stalled = Eio.Promise.create () in
  let context, publish_context = Eio.Promise.create () in
  let closed, notify_closed = Eio.Promise.create () in
  let competing, notify_competing = Eio.Promise.create () in
  let live, notify_live = Eio.Promise.create () in
  let stop, finish = Eio.Promise.create () in
  Eio.Fiber.all [
    (fun () ->
      let socket, _ = Eio.Net.accept ~sw listener in
      let input = Eio.Buf_read.of_flow ~max_size:8192 socket in
      ignore (Eio.Buf_read.any_char input);
      Eio.Promise.resolve notify_stalled ();
      ignore (Eio.Buf_read.take_all input);
      Eio.Promise.resolve notify_closed ());
    (fun () ->
      match Eio.Cancel.sub (fun context ->
        Eio.Promise.resolve publish_context context;
        P.with_connection ~stdenv fake_config (fun _ -> failwith "fake peer authenticated")) with
      | exception Eio.Cancel.Cancelled Cancel_first_connect -> ()
      | _ -> failwith "first cold connection did not observe caller cancellation");
    (fun () ->
      Eio.Promise.await stalled;
      Eio.Domain_manager.run env#domain_mgr (fun () ->
        Eio.Switch.run (fun sw ->
          (* The child enters the connector before the parent fiber resumes. *)
          Eio.Fiber.fork ~sw (fun () ->
            get (P.with_connection ~stdenv config (fun _ ->
              Eio.Promise.resolve notify_live ();
              Eio.Promise.await stop;
              Ok ())));
          Eio.Promise.resolve notify_competing ())));
    (fun () ->
      Eio.Promise.await competing;
      assert (app_connections env = 0);
      Eio.Cancel.cancel (Eio.Promise.await context) Cancel_first_connect;
      Eio.Promise.await closed;
      Eio.Promise.await live;
      assert (app_connections env = 1);
      Eio.Promise.resolve finish ());
  ];
  await_no_connections env;
  print_endline "Cancelled stalled cold dial closed its Unix peer and unblocked the competing domain."

let () = Eio_main.run @@ fun env ->
  Eio.Time.with_timeout_exn env#clock 20. @@ fun () ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = get (P.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
  assert (app_connections env = 0);
  match Sys.argv.(1) with
  | "race" -> race env stdenv config
  | "cancel" -> cancel env stdenv config
  | _ -> failwith "expected race or cancel mode"
