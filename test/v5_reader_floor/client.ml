module O = Framework_db_pq_operator
module R = O.Standby_reader
module F = R.Floor_store

let ok = function Ok value -> value | Error _ -> failwith "invalid fixture configuration"

let profile variant =
  let declaration : R.declaration = {
    standby_host = String.make 32 '2'; app_host = String.make 32 '3';
    standby_address = "172.30.249.11"; app_address = "172.30.249.12";
    port = (if variant = "endpoint" then 5544 else 5432);
    system_identifier = (if variant = "cluster" then "24" else "23");
    server_dns = "standby-reader.db.test";
    server_ca_spki = String.make 96 (if variant = "trust" then 'd' else 'a');
    reader_role = (if variant = "role" then "other_recovering_reader" else "recovering_reader");
    database = (if variant = "database" then "other_sql_target" else "sql_target");
    reader_cn = "fixture-reader"; reader_ca_spki = String.make 96 'b';
    evidence = String.make 96 'c';
  } in
  ok (R.approve ~expected:(ok (R.fingerprint declaration)) declaration)

let authority () =
  ok (F.authority ~system_identifier:(Sys.getenv "FW_V5_FLOOR_SYSTEM")
    ~database_oid:(Int64.of_string (Sys.getenv "FW_V5_FLOOR_DATABASE_OID")))

let reader () =
  F.reader ~authority:(authority ()) ~login:(Sys.getenv "FW_V5_FLOOR_LOGIN")
    ~uri:(Sys.getenv "FW_V5_FLOOR_URI")

let writer () =
  F.writer ~authority:(authority ()) ~login:(Sys.getenv "FW_V5_FLOOR_LOGIN")
    ~uri:(Sys.getenv "FW_V5_FLOOR_URI")

let write_result = function
  | Ok n -> print_endline (Int64.to_string n)
  | Error F.Commit_unknown -> print_endline "commit_unknown"
  | Error (F.Invalid | F.Unavailable | F.Missing) -> print_endline "refused"

let check reader generation =
  match R.activate reader generation with
  | Error O.Superseded -> print_endline "superseded"
  | Error O.Unavailable -> print_endline "unavailable"
  | Error _ | Ok () -> failwith "unexpected fixture generation admission"

let retained env profile sequence operation =
  let floor_reader = ok (reader ()) in
  let helper = Sys.getenv "FW_V5_HELPER" and socket_parent = Sys.getenv "FW_V5_HELPER_PARENT" in
  let generation = ok (O.generation ~sequence ~bundle:"/fixture/nonexistent-v5.bundle"
      ~sha384:(String.make 96 'd')) in
  let outcome = R.with_retained_reader env ~helper ~socket_parent ~profile ~floor_reader (fun reader ->
    print_endline "opened";
    if operation = "capacity" then (
      if read_line () <> "check" then failwith "missing floor capacity control";
      Eio.Switch.run (fun sw ->
        let busy = ref 0 in
        let probe () =
          match R.activate reader generation with
          | Error O.Busy ->
              incr busy;
              if !busy = 4 then print_endline "saturated"
          | Error O.Superseded -> ()
          | _ -> failwith "unexpected floor capacity result" in
        let running = List.init 8 (fun _ -> Eio.Fiber.fork_promise ~sw probe) in
        List.iter Eio.Promise.await_exn running;
        if !busy <> 4 then failwith "unexpected floor capacity"))
    else (
      if operation = "hold" then begin
      if read_line () <> "check" then failwith "missing initial control";
      check reader generation;
      if read_line () <> "check" then failwith "missing retained control"
      end;
      check reader generation)) in
  match outcome with
  | Ok ((), O.Clean) -> print_endline "clean"
  | Error O.Unavailable -> print_endline "unavailable"
  | Error _ | Ok (_, O.Failed) -> failwith "retained fixture failed to drain"

let () = Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match Array.to_list Sys.argv with
  | [_; "digest"; variant] ->
      print_endline ((R.stage_server (profile variant)).enrollment_sha384)
  | [_; "read"; variant] ->
      write_result (Result.bind (reader ()) (fun reader -> F.read ~stdenv reader ~profile:(profile variant)))
  | [_; "raise"; variant; requested] ->
      write_result (Result.bind (writer ()) (fun writer ->
        F.raise_to ~stdenv writer ~profile:(profile variant) ~requested:(Int64.of_string requested)))
  | [_; ("boot" | "hold" | "capacity" as operation); variant; sequence] ->
      retained env (profile variant) (Int64.of_string sequence) operation
  | _ -> exit 2
