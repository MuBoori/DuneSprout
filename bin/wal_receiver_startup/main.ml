module S = Framework_wal_receiver_startup

external seal_ambient_descriptors : unit -> bool = "fw_wal_owner_seal_ambient" [@@noalloc]

let relay_path () =
  let executable = Unix.realpath Sys.executable_name in
  Filename.concat (Filename.dirname (Filename.dirname executable))
    "lib/framework-db-pq-wal/framework-pq-physical-relay"

let session_code = function
  | S.Finished -> "finished", 0
  | S.Admission_refused reason -> S.error_code reason, 1
  | S.Identity_refused -> "identity_refused", 1
  | S.Socket_refused -> "socket_refused", 1
  | S.Relay_unavailable -> "relay_unavailable", 1
  | S.Relay_refused -> "relay_refused", 1
  | S.Transport_refused -> "transport_refused", 4
  | S.Relay_lost -> "relay_lost", 1
  | S.Deadline -> "deadline", 3
  | S.Cleanup_failed -> "cleanup_failed", 5
  | S.Stopped -> "stopped", 0
  | S.Observer_unavailable -> "observer_unavailable", 1
  | S.Observer_binding_missing -> "observer_binding_missing", 1
  | S.Observer_required -> "observer_required", 1

let with_stop action =
  let stopping = Atomic.make false in
  let notify _ = Atomic.set stopping true in
  let term = Sys.signal Sys.sigterm (Sys.Signal_handle notify)
  and interrupt = Sys.signal Sys.sigint (Sys.Signal_handle notify) in
  Fun.protect ~finally:(fun () ->
    Sys.set_signal Sys.sigterm term;
    Sys.set_signal Sys.sigint interrupt) (fun () ->
    Eio_main.run (fun env -> action env (fun () -> Atomic.get stopping)))

let serve serve_connection =
  let decision, status = match S.read_private Unix.stdin with
    | Error reason -> S.error_code reason, 1
    | Ok config -> with_stop (fun env stop_requested ->
        session_code (serve_connection ~env ~stop_requested
                        ~relay_path:(relay_path ()) ~socket:Unix.stdout config)) in
  Printf.eprintf "wal_session %s\n" decision;
  status

let listener_code = function
  | S.Session result -> session_code result
  | S.Socket_occupied -> "socket_occupied", 1
  | S.Listener_unavailable -> "listener_unavailable", 1
  | S.Listener_cleanup_failed -> "listener_cleanup_failed", 5
  | S.Retry_exhausted -> "retry_exhausted", 4

let listen listener =
  let decision, status = match S.read_private Unix.stdin with
    | Error reason -> S.error_code reason, 1
    | Ok config -> with_stop (fun env stop_requested ->
        listener ~env ~stop_requested ~relay_path:(relay_path ()) config) in
  Printf.eprintf "wal_listener %s\n" decision;
  status

let run () =
  match Array.to_list Sys.argv with
  | [_; "--help"] ->
      print_endline "Verify startup or own a private physical WAL socket.";
      print_endline "Usage: framework-pq-wal-receiver --verify < PRIVATE_CONFIG";
      print_endline "       framework-pq-wal-receiver --check-seed < PRIVATE_V2_CONFIG";
      print_endline "       trusted listener passes its connected Unix socket on descriptor 1";
      print_endline "       framework-pq-wal-receiver --serve-one RECEIVER_PID < PRIVATE_CONFIG";
      print_endline "       framework-pq-wal-receiver --serve-observed < PRIVATE_V2_CONFIG";
      print_endline "       framework-pq-wal-receiver --listen-observed < PRIVATE_V2_CONFIG";
      print_endline "       framework-pq-wal-receiver --listen-rotating COUNT < PRIVATE_V2_CONFIG";
      0
  | [_; "--verify"] ->
      let decision =
        Eio_main.run (fun env ->
          Result.bind (S.read_private Unix.stdin)
            (S.approve ~stdenv:(env :> Caqti_eio.stdenv))) in
      (match decision with
       | Ok _ -> print_endline "verified_startup"; 0
       | Error reason -> Printf.eprintf "wal_startup_refused %s\n" (S.error_code reason); 1)
  | [_; "--check-seed"] when not (seal_ambient_descriptors ()) ->
      prerr_endline "wal_seed inherited_descriptors"; 1
  | [_; "--check-seed"] ->
      let decision, status =
        match S.read_private Unix.stdin with
        | Error reason -> S.error_code reason, 1
        | Ok config ->
            Eio_main.run (fun env -> match S.check_seed ~env config with
              | Ok () -> "ready", 0
              | Error reason -> session_code reason) in
      Printf.eprintf "wal_seed %s\n" decision;
      status
  | ([_; "--serve-one"; _] | [_; "--serve-observed"]) when not (seal_ambient_descriptors ()) ->
      prerr_endline "wal_session inherited_descriptors"; 1
  | [_; "--serve-one"; pid] ->
      (match int_of_string_opt pid with
       | Some value when value >= 2 && value <= 2147483647 && string_of_int value = pid ->
           (try serve (S.serve_one ~peer_pid:value)
            with _ -> prerr_endline "wal_session unavailable"; 1)
       | _ -> prerr_endline "wal_session peer_pid"; 2)
  | [_; "--listen-observed"] ->
      if not (seal_ambient_descriptors ()) then (prerr_endline "wal_listener inherited_descriptors"; 1)
      else (try listen (fun ~env ~stop_requested ~relay_path config ->
            listener_code (S.listen_observed ~env ~stop_requested ~relay_path config)) with _ -> prerr_endline "wal_listener unavailable"; 1)
  | [_; "--listen-rotating"; count] ->
      (match int_of_string_opt count with
       | Some value when string_of_int value = count ->
           (match S.rotation_budget value with
            | None -> prerr_endline "wal_listener rotation_count"; 2
            | Some budget ->
                if not (seal_ambient_descriptors ()) then
                  (prerr_endline "wal_listener inherited_descriptors"; 1)
                else (try listen (fun ~env ~stop_requested ~relay_path config ->
                    match S.listen_rotating budget ~env ~stop_requested ~relay_path config with
                    | S.Listener_result result -> listener_code result
                    | S.Rotation_exhausted -> "rotation_exhausted", 4)
                      with _ -> prerr_endline "wal_listener unavailable"; 1))
       | _ -> prerr_endline "wal_listener rotation_count"; 2)
  | [_; "--serve-observed"] ->
      (try serve S.serve_observed with _ -> prerr_endline "wal_session unavailable"; 1)
  | _ -> prerr_endline "wal_startup_refused arguments"; 2

let () = exit (try run () with _ -> prerr_endline "wal_startup_refused unavailable"; 1)
