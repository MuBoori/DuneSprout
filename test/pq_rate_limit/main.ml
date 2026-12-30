module H = Framework_http.Http
module Pq = Framework_http_pq_bootstrap
module Limit = Framework_rate_limit

let required = function Ok value -> value | Error _ -> failwith "fixture configuration refused"

let endpoint store ~rule ~limit ~name ~path =
  let policy = required (Limit.policy ~name:rule ~limit ~window_seconds:3600) in
  let path = required (Framework_core.Safe_url.of_string path) in
  required (Limit.public_get ~store:(Some store) ~policy ~name ~path ~reason:"public test")

let ready = Printf.printf "READY %d\n%!"

let one_shot env config store =
  let entered = ref 0 in
  let limited = endpoint store ~rule:"baseline" ~limit:1 ~name:"limited" ~path:"/limited" in
  let route = H.route limited (fun () () -> incr entered; H.text "limited read") in
  let routes = required (Pq.public_routes (required (H.create [route]))) in
  required (Pq.serve_one env config routes ~on_listening:ready);
  Printf.printf "HANDLERS %d\n%!" !entered

let listener env config store =
  let entered = ref 0 and cancelled = ref 0 in
  let limited = endpoint store ~rule:"baseline" ~limit:2 ~name:"limited" ~path:"/limited" in
  let cancel = endpoint store ~rule:"independent" ~limit:1 ~name:"cancel" ~path:"/cancel" in
  let limited = H.route limited (fun () () -> incr entered; H.text "limited read") in
  let cancel = H.route cancel (fun () () ->
    incr cancelled;
    Printf.printf "CANCEL-ENTERED\n%!";
    Fun.protect Eio.Fiber.await_cancel ~finally:(fun () -> Printf.printf "CANCEL-RELEASED\n%!")) in
  let routes = required (Pq.public_routes (required (H.create [limited; cancel]))) in
  Eio.Switch.run @@ fun sw ->
  let stop, request_stop = Eio.Promise.create () in
  Eio.Fiber.fork_daemon ~sw (fun () ->
    let input = Eio.Buf_read.of_flow ~max_size:16 (Eio.Stdenv.stdin env) in
    (match Eio.Buf_read.line input with
     | "STOP" | exception End_of_file -> Eio.Promise.resolve request_stop ()
     | _ -> failwith "invalid stop command");
    `Stop_daemon);
  required (Pq.serve env config routes ~max_connections:2 ~stop ~on_listening:ready);
  Printf.printf "HANDLERS %d %d\n%!" !entered !cancelled

let () =
  Eio_main.run @@ fun env ->
  let credentials, helper, work_directory, run = match Array.to_list Sys.argv with
    | [_; credentials; helper; directory] -> credentials, helper, directory, one_shot
    | [_; credentials; helper; directory; "--listener"] -> credentials, helper, directory, listener
    | _ -> invalid_arg "fixture arguments" in
  let config = required (Pq.configuration ~credentials ~helper ~work_directory
      ~dns_name:"http.fixture.test" ~port:0) in
  let uri = Sys.getenv "FRAMEWORK_PUBLIC_LIMIT_DATABASE_URL" in
  required (Limit.with_postgres ~stdenv:(env :> Caqti_eio.stdenv) ~uri ~capacity:2 (fun store ->
    run env config store;
    Ok ()))
