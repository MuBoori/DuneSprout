open Framework_http
module Bootstrap = Framework_http_pq_bootstrap

let gates () = Array.init 3 (fun _ -> Eio.Promise.create ())

let registry gates =
  let endpoint name = Result.get_ok (Http.public_numeric_get ~name:("pq." ^ name)
      ~prefix:(Result.get_ok (Framework_core.Safe_url.of_string ("/" ^ name)))
      ~parameter:"number" ~reason:"public PQ listener fixture") in
  let reading () number = Http.text ("reading=" ^ Int64.to_string (Http.Numeric_id.to_int64 number)) in
  let hold () number =
    let n = Int64.to_int (Http.Numeric_id.to_int64 number) in
    if n < 1 || n > Array.length gates then Http.text ~status:404 "Not found"
    else (
      Printf.printf "ENTER %d\n%!" n;
      Fun.protect ~finally:(fun () -> Printf.printf "LEFT %d\n%!" n) (fun () ->
        Eio.Promise.await (fst gates.(n - 1));
        Http.text ("held=" ^ string_of_int n))) in
  Result.get_ok (Http.create [
    Http.route_numeric (endpoint "reading") reading;
    Http.route_numeric (endpoint "hold") hold;
  ])

let commands input gates stop =
  let input = Eio.Buf_read.of_flow ~max_size:128 input in
  let rec read () =
    match Eio.Buf_read.line input with
    | "STOP" | exception End_of_file ->
        Eio.Promise.resolve stop ();
        `Stop_daemon
    | line ->
        (match String.split_on_char ' ' line with
        | ["RELEASE"; slot] ->
            Eio.Promise.resolve (snd gates.(int_of_string slot - 1)) ()
        | _ -> failwith "invalid listener fixture command");
        read () in
  read ()

let label = function
  | Ok () -> "STOPPED"
  | Error Bootstrap.Invalid_configuration -> "CONFIG_REFUSED"
  | Error Bootstrap.Production_disabled -> "PRODUCTION_REFUSED"
  | Error Bootstrap.Credentials_refused -> "CREDENTIALS_REFUSED"
  | Error Bootstrap.Helper_refused -> "HELPER_REFUSED"
  | Error Bootstrap.Bind_refused -> "BIND_REFUSED"
  | Error _ -> "FAILED"

let run env material helper directory dns_name port max_connections =
  let gates = gates () in
  let app = registry gates in
  match Bootstrap.public_routes app,
        Bootstrap.configuration ~helper ~work_directory:directory ~credentials:material ~dns_name ~port with
  | Ok routes, Ok config ->
      Eio.Switch.run @@ fun sw ->
      let stop, request_stop = Eio.Promise.create () in
      Eio.Fiber.fork_daemon ~sw (fun () -> commands (Eio.Stdenv.stdin env) gates request_stop);
      label (Bootstrap.serve env config routes ~max_connections ~stop
               ~on_listening:(Printf.printf "READY %d\n%!"))
  | Error error, _ | _, Error error -> label (Error error)

let () =
  let outcome = match Array.to_list Sys.argv with
    | [_; material; helper; directory; dns_name; port; maximum] ->
        Eio_main.run (fun env -> run env material helper directory dns_name
          (int_of_string port) (int_of_string maximum))
    | _ -> "CONFIG_REFUSED" in
  Printf.printf "%s\n%!" outcome;
  exit (if outcome = "STOPPED" then 0 else 1)
