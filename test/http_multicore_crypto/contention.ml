open Framework_crypto
module Bootstrap = Framework_crypto_bootstrap
module Worker = Framework_crypto_internal.Worker
module Runtime = Framework_crypto_internal.Runtime

let get = function Ok x -> x | Error e -> failwith (Error.code e)
let check message ok = if not ok then failwith message

(* All owners submit one job before the coordinator opens the execution gate.
   Running jobs cannot finish prematurely and mask over-admission. *)
let round env =
  let domain_mgr = Eio.Stdenv.domain_mgr env in
  let admission = get (Bootstrap.Admission.create ~workers:2 ~max_waiting:1) in
  let ready = Array.init 4 (fun _ -> Eio.Promise.create ()) in
  let submitted = Array.init 4 (fun _ -> Eio.Promise.create ()) in
  let start, starting = Eio.Promise.create () in
  let release, releasing = Eio.Promise.create () in
  let active = Atomic.make 0 in
  let peak = Atomic.make 0 in
  let work () =
    let now = Atomic.fetch_and_add active 1 + 1 in
    let rec note () =
      let old = Atomic.get peak in
      if old < now && not (Atomic.compare_and_set peak old now) then note () in
    note ();
    Fun.protect ~finally:(fun () -> Atomic.decr active) (fun () -> Eio.Promise.await release)
  in
  Eio.Switch.run @@ fun sw ->
  Fun.protect ~finally:(fun () -> ignore (Eio.Promise.try_resolve releasing ())) @@ fun () ->
  let jobs = Array.init 4 (fun i ->
    let job = Eio.Fiber.fork_promise ~sw (fun () ->
      Eio.Domain_manager.run domain_mgr (fun () ->
        get (Bootstrap.with_shared_runtime ~domain_mgr ~admission (fun rt ->
          Eio.Promise.resolve (snd ready.(i)) ();
          Eio.Promise.await start;
          Eio.Switch.run @@ fun local ->
          let job = Eio.Fiber.fork_promise ~sw:local (fun () ->
            Worker.run (Runtime.worker rt) work ~dispose:ignore) in
          Eio.Promise.resolve (snd submitted.(i)) ();
          Ok (Eio.Promise.await_exn job))))) in
    Eio.Promise.await (fst ready.(i));
    job) in
  Eio.Promise.resolve starting ();
  Array.iter (fun (p, _) -> Eio.Promise.await p) submitted;
  while Atomic.get active < 2 do Eio.Fiber.yield () done;
  Eio.Promise.resolve releasing ();
  let busy = Array.fold_left (fun count p ->
    match Eio.Promise.await_exn p with
    | Ok () -> count | Error Error.Busy -> count + 1 | Error e -> failwith (Error.code e)) 0 jobs in
  check "four owners admitted more or fewer than three jobs" (busy = 1);
  check "shared active concurrency differed from two" (Atomic.get peak = 2)

let legacy_acquire domain_mgr =
  let ( let@ ) acquire use = get (acquire (fun runtime -> Ok (use runtime))) in
  let@ _runtime = Bootstrap.with_runtime ~domain_mgr ~workers:1 ~max_waiting:0 in
  ()

let () = Eio_main.run @@ fun env ->
  legacy_acquire (Eio.Stdenv.domain_mgr env);
  Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 30. @@ fun () ->
  for _ = 1 to 12 do round env done;
  print_endline "PASS four-owner shared active and admitted limits (12 rounds)"
