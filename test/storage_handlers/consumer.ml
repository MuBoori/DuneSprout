module Storage = Framework_storage
module Bootstrap = Framework_storage_bootstrap
module Handlers = Framework_storage_handlers
module D = Framework_db
module Pg = D.Postgres
module Http = Framework_http.Http
module Listener = Framework_http_bootstrap
module Queue = Queue_bootstrap
module Producer = Queue_producer
module Worker = Queue_worker

let get = function Ok value -> value | Error _ -> failwith "storage handler fixture setup failed"
exception Handler_failed

let storage name f =
  let path = Filename.concat (Sys.getenv "FRAMEWORK_TEST_STORAGE_ROOT") name in
  get (Bootstrap.with_offload ~path ~max_bytes:32 ~max_inflight:2 f)

let key = get (Storage.Key.of_string "probe")
let close_check escaped =
  Option.iter (fun caller -> assert (Storage.read caller key = Error Storage.Closed)) !escaped

let publish caller index =
  let key = get (Storage.Key.of_string (Printf.sprintf "visit-%d" index)) in
  let data = string_of_int index in
  assert (Storage.create caller key data = Ok ());
  assert (Storage.read caller key = Ok data);
  data

let foreign_fiber caller =
  Eio.Switch.run (fun sw ->
    Eio.Fiber.fork ~sw (fun () -> assert (Storage.read caller key = Error Storage.Closed)))

let hang_after_chunk caller on_wait =
  let key = get (Storage.Key.of_string "interrupted") in
  let first = ref true in
  ignore (Storage.create_stream caller key (fun () ->
    if !first then (first := false; Ok (Some "unpublished"))
    else (on_wait (); Eio.Fiber.await_cancel ())));
  failwith "interrupted writer unexpectedly completed"

let with_pool env f =
  let config = get (Pg.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_STORAGE_HANDLER_URI") ()) in
  get (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> f pool; Ok ()))

let serve env = storage "first" @@ fun first ->
  storage "second" @@ fun second ->
  let clock = Eio.Stdenv.mono_clock env in
  let escaped = ref None in
  let first_count = ref 0 and second_count = ref 0 in
  let endpoint name =
    let path = get (Framework_core.Safe_url.of_string ("/" ^ name)) in
    get (Http.public_get ~name ~path ~reason:"Storage handler qualification") in
  let scope value () = Option.some value in
  let ordinary count cache () () =
    close_check escaped;
    escaped := Some cache;
    foreign_fiber cache;
    incr count;
    Http.text (publish cache !count) in
  let route name select handler = Handlers.route (endpoint name) ~scope:select handler in
  let check = Http.route (endpoint "check") (fun () () -> close_check escaped; Http.text "closed") in
  let refused = route "refused" (fun () -> None) (fun _ () () -> assert false) in
  let fail = route "failure" (scope first) (fun cache () () ->
    escaped := Some cache;
    raise Handler_failed) in
  let blocked = route "timeout" (scope first) (fun caller () () ->
    escaped := Some caller;
    hang_after_chunk caller (fun () -> ())) in
  let app = get (Http.create [route "first" (scope first) (ordinary first_count);
    route "second" (scope second) (ordinary second_count);check;refused;fail;blocked]) in
  let control = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  Eio.Fiber.first (fun () -> Eio.Switch.run (fun sw ->
    get (Listener.run ~sw ~net:(Eio.Stdenv.net env) ~clock ~port:0 ~request_timeout:1.0
      ~on_listening:(fun port -> Printf.printf "%d\n%!" port) app)))
    (fun () -> assert (Eio.Buf_read.line control = "stop"));
  close_check escaped

let codec = get (Queue_declaration.Codec.enum [(),"summary"] ~equal:( = ))
let declare suffix = get (Queue_declaration.declare ~name:("fixture.storage." ^ suffix) ~version:1 ~codec)
let sequence = declare "sequence"
let failure = declare "failure"
let cancellation = declare "cancellation"
let refusal = declare "refusal"
let declarations = [sequence;failure;cancellation;refusal]
let registry bindings = get (Queue.registry (List.map (fun job -> Queue.Declare job) declarations) bindings)

let submit env = with_pool env @@ fun pool ->
  let adapter : Producer.adapter = {
    lookup = (fun _ ~operation_id:_ -> Ok None);
    record = (fun _ ~operation_id:_ ~job_id:_ ~encoded_mode:_ ~delay_ms:_ -> Ok ());
  } in
  let jobs = registry (List.map (fun job -> Queue.bind job (fun _ _ -> assert false)) declarations) in
  List.iteri (fun index job ->
    let producer = get (Producer.bind ~pool jobs job adapter) in
    let operation_id = Printf.sprintf "11%030d" index in
    match Producer.submit producer ~operation_id () ~delay_ms:0L with
    | Producer.Committed _ -> ()
    | _ -> failwith "storage handler job was refused") declarations

let work env = storage "queue" @@ fun provider ->
  with_pool env @@ fun pool ->
  let escaped = ref None and step = ref 0 in
  let waiting, enter = Eio.Promise.create () in
  let action callback cache context () =
    close_check escaped;
    escaped := Some cache;
    foreign_fiber cache;
    incr step;
    assert (publish cache !step = string_of_int !step);
    callback cache context in
  let bind job select callback =
    Handlers.bind_job job ~scope:select (action callback) in
  let scope () = Some provider in
  let first = ref true in
  let jobs = registry [
    bind sequence scope (fun _ context ->
      if !first then (first := false; Queue.Retry)
      else (assert (Queue.record_receipt context); Queue.Done));
    bind failure scope (fun _ _ -> raise Handler_failed);
    bind cancellation scope (fun caller _ -> hang_after_chunk caller (fun () -> Eio.Promise.resolve enter ()));
    bind refusal (fun () -> None) (fun _ _ -> assert false);
  ] in
  let register job = Worker.Register
    (job, (fun _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ -> Ok (fun () -> Ok ()))) in
  let service = get (Worker.create ~pool jobs (List.map register declarations)) in
  let claim job =
    match get (Worker.claim_one service ~name:(Queue_declaration.name job) ~version:1) with
    | Worker.Acquired lease -> lease
    | _ -> failwith "storage handler job not ready" in
  let retry lease = assert (get (Worker.release lease) = Worker.Current) in
  let lease = claim sequence in
  assert (get (Worker.perform lease) = Worker.Handled Queue.Retry);
  close_check escaped;
  retry lease;
  let lease = claim failure in
  (match Worker.perform lease with
   | exception Handler_failed -> ()
   | _ -> failwith "expected worker failure");
  close_check escaped;
  let lease = claim cancellation in
  Eio.Fiber.first
    (fun () -> ignore (Worker.perform lease); assert false)
    (fun () -> Eio.Promise.await waiting);
  close_check escaped;
  retry lease;
  let refused = claim refusal in
  assert (get (Worker.perform refused) = Worker.Handled Queue.Reject);
  assert (get (Worker.settle refused `Rejected) = Worker.Current);
  Eio.Time.sleep (Eio.Stdenv.clock env) 1.1;
  let lease = claim sequence in
  assert (get (Worker.perform lease) = Worker.Handled Queue.Done);
  close_check escaped;
  assert (get (Worker.settle lease `Succeeded) = Worker.Current);
  assert (!step = 4);
  print_endline "Queue storage caller revoked on retry, failure, cancellation and success"

let () =
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned fixture required";
  match Sys.argv.(1) with
  | "serve" -> Eio_main.run serve
  | "submit" -> Eio_main.run submit
  | "work" -> Eio_main.run work
  | _ -> invalid_arg "unknown storage handler fixture mode"
