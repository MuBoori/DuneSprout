open Framework_http_internal
module Http = Framework_http.Http
module Listener = Framework_http_bootstrap
module Log = Framework_core.Scoped_log

let get = function Ok value -> value | Error _ -> failwith "invalid error fixture"
let path value = get (Framework_core.Safe_url.of_string value)
let prepare _ _ = Ok ((), ())
let secret () = failwith "private-exception-marker<&> synthetic-credential-marker"

let route meth name target prepare handle =
  let declaration = get (Declaration.protected_read ~meth ~name ~path:(path target)
    ~policy:"fixture.diagnostic") in
  Contract.route (Contract.bind declaration ~prepare) handle

let terminal () =
  let declaration = get (Declaration.protected_read ~meth:Get ~name:"terminal" ~path:(path "/terminal")
    ~policy:"fixture.terminal") in
  let prepare scope _ =
    ignore (Reply.stage_browser scope (fun _ -> Error Reply.Denied));
    secret () in
  Contract.route (Contract.bind_browser declaration ~with_frame:(fun _ use -> use ()) ~prepare)
    (fun () () -> assert false)

let print_record record =
  let fields = List.map (fun (name,value) -> name ^ "=" ^ value) (Log.fields record) in
  Printf.printf "LOG %s\n%!" (String.concat " " fields)

let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let mode = Sys.argv.(1) in
  let trace_random = if mode = "untraced" then None else Some (Eio.Stdenv.secure_random env) in
  let sink = if mode = "buffered" then begin
    let buffer = Option.get (Log.Adapter.Buffer.create ~capacity:2) in
    let input = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
    Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec drain () = match Eio.Buf_read.line input with
        | "drain" ->
            let batch = Log.Adapter.Buffer.drain buffer in
            Printf.printf "DROPPED %d\n%!" batch.dropped;
            List.iter print_record batch.records;
            drain ()
        | _ -> failwith "invalid fixture command"
        | exception End_of_file -> `Stop_daemon in
      drain ());
    Log.Adapter.Buffer.sink buffer
  end else Log.Adapter.sink print_record in
  let app = get (Http.create [
    route Get "failure" "/failure" prepare (fun () () -> secret ());
    route Head "failure.head" "/failure" prepare (fun () () -> secret ());
    route Get "prepare.failure" "/prepare" (fun _ _ -> secret ()) (fun () () -> assert false);
    route Get "success" "/success" prepare (fun () () -> Http.text "healthy");
    terminal ();
  ]) in
  let on_listening port = Printf.printf "LISTENING %d\n%!" port in
  match Listener.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env) ~port:0
      ?trace_random ~log_sink:sink ~on_listening app with
  | Ok () -> ()
  | Error Production_listener_disabled -> prerr_endline "Production listener disabled"; exit 3
  | Error Invalid_environment -> prerr_endline "Invalid environment"; exit 2
  | Error Invalid_limits -> prerr_endline "Invalid limits"; exit 2
