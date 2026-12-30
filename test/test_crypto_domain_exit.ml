module Internal = Framework_crypto_internal

external create_probe : unit -> bool = "framework_test_crypto_domain_probe_create"
external arm_probe : unit -> bool = "framework_test_crypto_domain_probe_arm"
external add_handler : unit -> bool = "framework_test_crypto_domain_probe_add_handler"
external stops : unit -> int = "framework_test_crypto_domain_probe_stops"
external stop_thread : unit -> unit = "framework_test_crypto_domain_probe_stop_thread"
external destroy_probe : unit -> unit = "framework_test_crypto_domain_probe_destroy"

let observe_domains (Eio.Resource.T (manager, ops)) completed early late =
  let module Backend = (val Eio.Resource.get ops Eio.Domain_manager.Pi.Mgr) in
  let module Observed = struct
    type t = unit

    let run () fn =
      Backend.run manager (fun ~cancelled ->
        if not (arm_probe ()) then failwith "register worker thread-stop observer";
        Domain.at_exit (fun () ->
          let stopped = stops () in
          stop_thread ();
          if stopped = 3 then Atomic.incr completed else Atomic.incr late);
        Fun.protect (fun () -> fn ~cancelled) ~finally:(fun () ->
          if stops () <> 0 then Atomic.incr early;
          if not (add_handler ()) then failwith "register provider epilogue observer";
          Domain.at_exit (fun () ->
            if not (add_handler ()) then Atomic.incr late)))

    let run_raw () fn = Backend.run_raw manager fn
  end in
  Eio.Resource.T ((), Eio.Domain_manager.Pi.mgr (module Observed))

let get = function
  | Ok value -> value
  | Error error -> Alcotest.fail (Internal.Error.code error)

let with_observer workers exercise () = Eio_main.run @@ fun env ->
  Fun.protect ~finally:destroy_probe @@ fun () ->
  Alcotest.(check bool) "load observer provider" true (create_probe ());
  Alcotest.(check bool) "register caller's OpenSSL observer" true (arm_probe ());
  let completed = Atomic.make 0 and early = Atomic.make 0 and late = Atomic.make 0 in
  let domain_mgr = observe_domains (Eio.Stdenv.domain_mgr env) completed early late in
  exercise env (fun f -> Internal.Runtime.with_runtime ~domain_mgr ~workers f);
  Alcotest.(check int) "provider epilogue keeps independent OpenSSL state" 0 (Atomic.get early);
  Alcotest.(check int) "all workers clear all three OpenSSL handlers before domain exit" workers
    (Atomic.get completed);
  Alcotest.(check int) "workers with pending OpenSSL cleanup at domain exit" 0 (Atomic.get late);
  Alcotest.(check int) "caller keeps independent OpenSSL state" 0 (stops ())

let normal_exit = with_observer 2 @@ fun env with_runtime ->
  get (with_runtime (fun runtime ->
    let worker = Internal.Runtime.worker runtime in
    let first, mark_first = Eio.Promise.create () in
    let second, mark_second = Eio.Promise.create () in
    let occupy mark_ready other_ready () =
      get (Internal.Worker.run worker ~dispose:ignore (fun () ->
        Eio.Promise.resolve mark_ready ();
        Eio.Promise.await other_ready;
        Domain.self (), stops ()))
    in
    Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 5. @@ fun () ->
    (* Report through Alcotest's shared formatters only on the caller domain. *)
    let (first_domain, first_stops), (second_domain, second_stops) =
      Eio.Fiber.pair (occupy mark_first second) (occupy mark_second first) in
    let caller = Domain.self () in
    Alcotest.(check bool) "independent worker domains" true
      (first_domain <> second_domain && first_domain <> caller && second_domain <> caller);
    Alcotest.(check (pair int int)) "OpenSSL state remains live in both workers" (0, 0)
      (first_stops, second_stops);
    Ok ()))

let exceptional_exit = with_observer 1 @@ fun _ with_runtime ->
  match with_runtime (fun _ -> raise Exit) with
  | exception Exit -> ()
  | _ -> Alcotest.fail "expected runtime callback exception"

let () = Alcotest.run "Crypto worker domain exit" [
  "OpenSSL thread lifecycle", [
    Alcotest.test_case "all live workers on normal return" `Quick normal_exit;
    Alcotest.test_case "worker on exceptional callback" `Quick exceptional_exit;
  ];
]
