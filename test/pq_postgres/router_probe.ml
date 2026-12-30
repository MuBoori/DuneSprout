open Router_checks
module D = Driver_transport

let config exe root name port =
  get (D.create ~socket_directory:(Filename.concat root (name^"-listener"))
    ~credential_directory:(Filename.concat root (name^"-credentials")) ~port
    ~helper:(Filename.concat root (exe^"-helper")))
(* One authorized in-process observer suppresses the read-only COMMIT result
   only after the authenticated backend also reports idle ReadyForQuery. *)
let lost_ack env root p s =
  let socket name = Filename.concat (Filename.concat root name) ".s.PGSQL.5432" in
  let local dir login = get (P.Config.local_runtime ~user:login
      ~uri:(Uri.make ~scheme:"postgresql" ~path:"/" ~query:["host",[Filename.concat root dir];
        "port",["5432"];"user",[login];"dbname",["postgres"]] () |> Uri.to_string) ()) in
  let supervise config f =
    match D.Qualification.with_endpoint env config (fun _ -> f ()) with
    | value, `Exited 0 -> value
    | _ -> failwith "ack helper cleanup" in
  supervise p @@ fun () -> supervise s @@ fun () ->
  Eio.Switch.run @@ fun sw ->
  let net = Eio.Stdenv.net env in
  let listener = Eio.Net.listen ~sw ~backlog:1 net (`Unix (socket "ack-listener")) in
  let seen, confirm = Eio.Promise.create () in
  Eio.Fiber.fork ~sw (fun () -> Eio.Switch.run @@ fun flow_scope ->
    let client,_ = Eio.Net.accept ~sw:flow_scope listener in
    let backend = Eio.Net.connect ~sw:flow_scope net (`Unix (socket "primary-listener")) in
    Eio.Fiber.first (fun () -> Eio.Flow.copy client backend) (fun () ->
      let header = Cstruct.create 5 in
      let rec observe budget frames held =
        if frames >= 512 || budget < 5 then failwith "ack observer budget";
        Eio.Flow.read_exact backend header;
        let tag = Cstruct.get_char header 0 in
        let n = Int32.to_int (Cstruct.BE.get_uint32 header 1) - 4 in
        if n < 0 || n > 65536 || n+5 > budget then failwith "ack frame budget";
        let body = Cstruct.create n in
        if n>0 then Eio.Flow.read_exact backend body;
        if tag = 'C' && Cstruct.to_string body = "COMMIT\000" then
          (if held then failwith "duplicate read commit"; observe (budget-n-5) (frames+1) true)
        else if held && tag = 'Z' && Cstruct.to_string body = "I" then Eio.Promise.resolve confirm ()
        else begin
          if not held then Eio.Flow.write client [header;body];
          observe (budget-n-5) (frames+1) held
        end in
      observe (1024*1024) 0 false));
  let stdenv = (env :> Caqti_eio.stdenv) in
  get (P.with_pool ~stdenv (local "ack-listener" "fw_primary_reader") (fun pp ->
    P.with_pool ~stdenv (local "standby-listener" "fw_standby_reader") (fun sp ->
      fail_closed "lost read acknowledgement fell back" (primary (R.create ~primary:pp ~standby:sp) guard 1);
      Ok ())));
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. (fun () -> Eio.Promise.await seen);
  print_endline "routed"

let main env root pport sport mode =
  let distinct = mode <> "collapsed" in
  let p = config "primary" root "primary" pport in
  let s = if distinct then config "standby" root "standby" sport else p in
  if mode="lost_ack" then lost_ack env root p s else
  match D.with_read_router env ~primary:(D.primary_reader p) ~standby:(D.standby_reader s)
    (fun router -> run env mode router; Ok ()) with
  | D.Finished (Ok (), Clean) when distinct -> print_endline "routed"
  | D.Unavailable when not distinct -> print_endline "collapsed_refused"
  | _ -> failwith "route scope failed"
