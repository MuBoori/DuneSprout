module Cache = Framework_cache
module C = Framework_cache_scoped
module Handlers = Framework_cache_handlers
module D = Framework_db
module Pg = D.Postgres
module Http = Framework_http.Http
module Listener = Framework_http_bootstrap
module Queue = Queue_bootstrap
module Producer = Queue_producer
module Worker = Queue_worker

let get = function Ok value -> value | Error _ -> failwith "cache handler fixture setup failed"
exception Handler_failed

let limits = get (Cache.limits ~entries:16 ~bytes:2048)
let ttl = get (C.ttl_ms 60_000L)
let key = get (C.Key.counter "visits")

let namespace store name = Cache.scope store (get (Cache.namespace name))
let close_check escaped =
  Option.iter (fun caller -> assert (C.get caller key = Error C.Unavailable)) !escaped
let increment cache = get (C.increment cache key ~initial:0L ~delta:1L ~ttl)
let foreign_fiber cache =
  Eio.Switch.run (fun sw ->
    Eio.Fiber.fork ~sw (fun () -> assert (C.get cache key = Error C.Unavailable)))

let with_pool env f =
  let config = get (Pg.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_CACHE_HANDLER_URI") ()) in
  get (Pg.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> f pool; Ok ()))

let serve env = with_pool env @@ fun pool ->
  let store = get (Cache.Postgres.bind ~pool limits) in
  let clock = Eio.Stdenv.mono_clock env in
  let escaped = ref None in
  let first = namespace store "http-first" and second = namespace store "http-second" in
  let endpoint name =
    let path = get (Framework_core.Safe_url.of_string ("/" ^ name)) in
    get (Http.public_get ~name ~path ~reason:"Cache handler qualification") in
  let scope value () = Option.some value in
  let ordinary cache () () =
    close_check escaped;
    escaped := Some cache;
    foreign_fiber cache;
    Http.text (Int64.to_string (increment cache)) in
  let route name select handler = Handlers.route ~clock (endpoint name) ~scope:select handler in
  let check = Http.route (endpoint "check") (fun () () -> close_check escaped; Http.text "closed") in
  let refused = route "refused" (fun () -> None) (fun _ () () -> assert false) in
  let fail = route "failure" (scope first) (fun cache () () ->
    escaped := Some cache;
    raise Handler_failed) in
  let blocked = route "timeout" (scope first) (fun cache () () ->
    escaped := Some cache;
    Eio.Fiber.await_cancel ()) in
  let app = get (Http.create [route "first" (scope first) ordinary;
    route "second" (scope second) ordinary;check;refused;fail;blocked]) in
  let control = Eio.Buf_read.of_flow ~max_size:32 (Eio.Stdenv.stdin env) in
  Eio.Fiber.first (fun () -> Eio.Switch.run (fun sw ->
    get (Listener.run ~sw ~net:(Eio.Stdenv.net env) ~clock ~port:0 ~request_timeout:1.0
      ~on_listening:(fun port -> Printf.printf "%d\n%!" port) app)))
    (fun () -> assert (Eio.Buf_read.line control = "stop"));
  close_check escaped

let codec = get (Queue_declaration.Codec.enum [(),"summary"] ~equal:( = ))
let declare suffix = get (Queue_declaration.declare ~name:("fixture.cache." ^ suffix) ~version:1 ~codec)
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
    | _ -> failwith "cache handler job was refused") declarations

let work env = with_pool env @@ fun pool ->
  let store = get (Cache.Postgres.bind ~pool limits) in
  let store_scope = namespace store "queue" in
  let escaped = ref None and step = ref 0 in
  let waiting, enter = Eio.Promise.create () in
  let action callback cache context () =
    close_check escaped;
    escaped := Some cache;
    foreign_fiber cache;
    incr step;
    assert (increment cache = Int64.of_int !step);
    callback context in
  let bind job select callback =
    Handlers.bind_job ~clock:(Eio.Stdenv.mono_clock env) job ~scope:select (action callback) in
  let scope () = Some store_scope in
  let first = ref true in
  let jobs = registry [
    bind sequence scope (fun context ->
      if !first then (first := false; Queue.Retry)
      else (assert (Queue.record_receipt context); Queue.Done));
    bind failure scope (fun _ -> raise Handler_failed);
    bind cancellation scope (fun _ -> Eio.Promise.resolve enter (); Eio.Fiber.await_cancel ());
    bind refusal (fun () -> None) (fun _ -> assert false);
  ] in
  let register job = Worker.Register
    (job, (fun _ ~job_id:_ ~operation_id:_ ~encoded_payload:_ -> Ok (fun () -> Ok ()))) in
  let service = get (Worker.create ~pool jobs (List.map register declarations)) in
  let claim job =
    match get (Worker.claim_one service ~name:(Queue_declaration.name job) ~version:1) with
    | Worker.Acquired lease -> lease
    | _ -> failwith "cache handler job not ready" in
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
  print_endline "Queue cache caller revoked on retry, failure, cancellation and success"

let () =
  if Sys.getenv "FRAMEWORK_ENV" <> "test" then failwith "owned fixture required";
  match Sys.argv.(1) with
  | "install" -> List.iter (fun action -> Printf.printf "%s;\n" (D.Schema.sql action))
      (Cache.Postgres.install limits)
  | "serve" -> Eio_main.run serve
  | "submit" -> Eio_main.run submit
  | "work" -> Eio_main.run work
  | _ -> invalid_arg "unknown cache handler fixture mode"
