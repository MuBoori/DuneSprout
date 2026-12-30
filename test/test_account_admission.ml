open Framework_db

let get = function Ok v -> v | Error e -> failwith (Error.message e)
let code = function
  | Error.Invalid_config -> "CONFIG"
  | Error.Invalid_data -> "DATA"
  | Error.Timeout -> "TIMEOUT"
  | Error.Nested_transaction -> "NESTED"
  | e -> Error.message e

let result = function
  | Ok Admission.Admitted -> "ADMIT"
  | Ok (Admission.Exhausted seconds) -> "DENY " ^ string_of_int seconds
  | Error e -> "ERROR " ^ code e

(* Model the accepted Eio socket address. Only its packed IP enters Admission. *)
let peer address port =
  let ip = Eio.Net.Ipaddr.of_raw address in
  let direct : Eio.Net.Sockaddr.stream = `Tcp (ip, int_of_string port) in
  match direct with
  | `Tcp (ip, _) -> Option.get (Admission.peer_of_ipv4 (ip :> string))
  | `Unix _ -> failwith "IPv4 fixture required"

let worker env pool =
  let a = get (Admission.of_pool pool) in
  let reader = Eio.Buf_read.of_flow (Eio.Stdenv.stdin env) ~max_size:1024 in
  let read () = Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 45. (fun () -> Eio.Buf_read.line reader) in
  let packed final = "\x00\x80\xff" ^ String.make 1 (Char.chr (int_of_string final)) in
  let rec loop () = match String.split_on_char ' ' (read ()) with
    | ["STOP"] -> Ok ()
    | id :: fields ->
        let reply = match fields with
          | ["LOGIN"; host; port; email] ->
              (match Account_model.Email.of_string email with
               | None -> "INVALID EMAIL"
               | Some identifier -> result (Admission.reserve_login a ~peer:(peer (packed host) port) ~identifier))
          | ["FORM"; host; port] -> result (Admission.reserve_form a ~peer:(peer (packed host) port))
          | ["NESTED"] ->
              result (Postgres.Unit_of_work.run (Postgres.unit_of_work pool) (fun _ ->
                Admission.reserve_form a ~peer:(peer (packed "1") "80")))
          | ["ROLLBACK"] ->
              let table = Account_model.form_tables in
              let q = Query.update table.buckets ~params:(Sql_type.scalar Sql_type.int64)
                  [Query.set table.attempts (Query.param Sql_type.int64)] ~where:Query.all in
              (match Postgres.use pool (fun session -> Postgres.transaction session (fun () ->
                 match Postgres.exec session q 11L with
                 | Ok 2 -> Error Error.Conflict | Ok _ -> Error Error.Invalid_data | Error e -> Error e)) with
               | Error Error.Conflict -> "ROLLED BACK" | _ -> failwith "expected business rollback")
          | ["REOPEN"] -> (match Admission.of_pool pool with Ok _ -> "OPEN" | Error e -> "ERROR " ^ code e)
          | _ -> failwith "invalid frame" in
        Printf.printf "%d %s\n%!" (int_of_string id) reply;
        loop ()
    | [] -> failwith "empty frame" in
  print_endline "READY";
  loop ()

let () =
  List.iter (fun raw -> assert (Admission.peer_of_ipv4 raw = None))
    [""; "abc"; "127.0.0.1"; String.make 5 '\000'; String.make 16 '\000'];
  assert (Option.is_some (Admission.peer_of_ipv4 "\000\255\128\001"));
  Eio_main.run @@ fun env ->
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned test environment required";
  let socket = Sys.getenv "FRAMEWORK_TEST_SOCKET" in
  let root = Filename.dirname socket in
  if Filename.basename socket <> "socket" || Filename.dirname root <> "/tmp" ||
     not (String.starts_with ~prefix:"fwpg-" (Filename.basename root))
  then failwith "owned socket required";
  let uri = Uri.make ~scheme:"postgresql" ~host:"" ~path:"/" ~query:[
    "host", [socket]; "user", ["framework_account"]; "dbname", ["framework_test"]] () in
  let config = get (Postgres.Config.runtime ~max_connections:1 ~lock_timeout_ms:1000
      ~statement_timeout_ms:3000 ~uri:(Uri.to_string uri) ()) in
  get (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (worker env))
