type config = {dir:string; credentials:string; port:int; helper:string}
type shutdown = Clean | Failed
type 'a outcome = Unavailable | Finished of ('a, Framework_db.Error.t) result * shutdown
exception Startup

let create ~socket_directory:dir ~credential_directory:credentials ~port ~helper =
  let canonical path =
    match String.split_on_char '/' path with
    | "" :: (_ :: _ as rest) -> List.for_all (fun s -> s<>"" && s<>"." && s<>"..") rest
    | _ -> false in
  if port < 1 || port > 65535 || not (List.for_all canonical [dir;credentials;helper]) then Error Framework_db.Error.Invalid_config
  else Ok {dir;credentials;port;helper}

let with_endpoint env config f =
  Eio.Switch.run @@ fun sw ->
  let trusted_binary =
    try let st = Unix.lstat config.helper in
      st.Unix.st_kind = Unix.S_REG && st.st_uid = Unix.geteuid () && st.st_nlink = 1
      && st.st_perm land 0o022 = 0 && st.st_perm land 0o100 <> 0
    with Unix.Unix_error _ -> false in
  if not trusted_binary then raise Startup;
  let mgr = Eio.Stdenv.process_mgr env in
  let control, release = Eio.Process.pipe ~sw mgr and ready, announce = Eio.Process.pipe ~sw mgr in
  let proc =
    try Eio.Process.spawn ~sw mgr ~stdin:control ~stdout:announce ~env:[|"LC_ALL=C"; "OPENSSL_CONF=/dev/null"|]
        [config.helper; config.dir; config.credentials; string_of_int config.port]
    with Eio.Io _ -> raise Startup in
  Eio.Flow.close control; Eio.Flow.close announce;
  let socket = Filename.concat config.dir ".s.PGSQL.5432" in
  let await_child () =
    match Eio.Time.with_timeout (Eio.Stdenv.clock env) 3. (fun () -> Ok (Eio.Process.await proc)) with
    | Ok status -> status
    | Error `Timeout -> Eio.Process.signal proc Sys.sigkill; Eio.Process.await proc in
  let await_ready () =
    let b = Cstruct.create 1 in
    (try Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 3. (fun () -> Eio.Flow.read_exact ready b)
     with End_of_file | Eio.Time.Timeout -> raise Startup);
    if Cstruct.get_char b 0 <> 'R' then raise Startup;
    let bound = try Unix.lstat socket with Unix.Unix_error _ -> raise Startup in
    if bound.Unix.st_kind <> Unix.S_SOCK then raise Startup;
    bound in
  let bound = match await_ready () with
    | bound -> bound
    | exception exn ->
        let bt = Printexc.get_raw_backtrace () in
        Eio.Cancel.protect (fun () -> Eio.Flow.close ready; Eio.Flow.close release;
          try ignore (await_child ()) with Eio.Io _ -> ());
        Printexc.raise_with_backtrace exn bt in
  let stop () = Eio.Cancel.protect (fun () ->
    Eio.Flow.close release;
    let status = await_child () in
    (match Unix.lstat socket with
     | st when st.Unix.st_kind=Unix.S_SOCK && st.st_dev=bound.st_dev && st.st_ino=bound.st_ino ->
         Unix.unlink socket
     | _ -> ()
     | exception Unix.Unix_error (Unix.ENOENT,_,_) -> ());
    status) in
  match f (Eio.Process.pid proc) with
  | result ->
      let status = try Some (stop ()) with Unix.Unix_error _ | Eio.Io _ -> None in
      result, status
  | exception exn ->
      let bt = Printexc.get_raw_backtrace () in
      (try ignore (stop ()) with _ -> ());
      Printexc.raise_with_backtrace exn bt

module Qualification = struct
  let with_endpoint env config f = match with_endpoint env config f with
    | value, Some status -> value, status
    | _, None -> failwith "private transport cleanup failed"
end

let local_config dir login =
  let module P = Framework_db.Postgres in
  let uri = Uri.(make ~scheme:"postgresql" ~path:"/" ~query:["host",[dir];"port",["5432"];
    "user",[login];"dbname",["postgres"]] () |> to_string) in
  P.Config.runtime ~max_connections:2 ~max_waiting:2 ~checkout_timeout:1. ~uri ()

let with_pool env config callback =
  let module P = Framework_db.Postgres in
  match local_config config.dir "fw_driver" with
  | Error _ -> Unavailable
  | Ok local ->
      match with_endpoint env config (fun _ -> P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) local callback) with
      | result, Some (`Exited 0) -> Finished (result, Clean)
      | result, _ -> Finished (result, Failed)
      | exception Startup -> Unavailable

type primary
type standby
type 'role reader = {endpoint:config; login:string}
let primary_reader endpoint = {endpoint;login="fw_primary_reader"}
let standby_reader endpoint = {endpoint;login="fw_standby_reader"}

let with_read_router env ~primary ~standby callback =
  let module P = Framework_db.Postgres in
  let p = primary.endpoint and s = standby.endpoint in
  if p.dir = s.dir || p.credentials = s.credentials || p.port = s.port || p.helper = s.helper then Unavailable
  else match local_config p.dir primary.login, local_config s.dir standby.login with
  | Ok pc, Ok sc ->
      let stdenv = (env :> Caqti_eio.stdenv) in
      (match with_endpoint env p (fun _ -> with_endpoint env s (fun _ ->
         P.with_pool ~stdenv pc (fun pp -> P.with_pool ~stdenv sc (fun sp ->
           callback (P.Read_router.create ~primary:pp ~standby:sp))))) with
       | (result, Some (`Exited 0)), Some (`Exited 0) -> Finished (result, Clean)
       | (result, _), _ -> Finished (result, Failed)
       | exception Startup -> Unavailable)
  | _ -> Unavailable
