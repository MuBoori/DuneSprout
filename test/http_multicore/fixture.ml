module H = Framework_http.Http
module B = Framework_http_bootstrap
module M = B.Multicore
module L = B.Lifecycle
module Log = Framework_core.Scoped_log

let get = function Ok value -> value | Error _ -> failwith "fixture rejected"
let resolve = Eio.Promise.resolve

let () =
  Eio_main.run @@ fun env ->
  let mode = Sys.argv.(1) in
  let stop, seal = Eio.Promise.create () in
  let released, release = Eio.Promise.create () in
  let first_ready, ready = Eio.Promise.create () in
  let entered, enter = Eio.Promise.create () in
  let acquired = Atomic.make 0 and released_count = Atomic.make 0 in
  let held = Atomic.make 0 and handled = Atomic.make 0 and logs = Atomic.make 0 in
  let domain_first = Atomic.make None and domain_second = Atomic.make None in
  let first_hold, first_held = Eio.Promise.create () in
  let second_hold, second_held = Eio.Promise.create () in
  let validation = B.validate ~clock:(Eio.Stdenv.mono_clock env)
      ~port:0 ~max_connections:(if mode = "budget" then 1 else 2) ~keep_alive:true () in
  if mode = "environment" then (
    assert (validation = Error B.Production_listener_disabled);
    print_endline "production-refused"
  ) else
  let validated = get validation in
  let refuse ?(env=env) ?(stop=stop) expected =
    let result = M.run ~env ~stop validated
        ~on_listening:(fun _ -> failwith "unexpected bind")
        ~with_app:(fun _ _ -> failwith "unexpected factory") in
    assert (result = expected);
    print_endline "refused" in
  if mode = "environment-changed" then (
    Unix.putenv "FRAMEWORK_ENV" "production";
    refuse (Error M.Invalid_environment)
  ) else if mode = "backend" then
    refuse ~env:(Eio_unix.Stdenv.override env ~backend_id:"unreviewed") (Error M.Unsupported_backend)
  else if mode = "budget" then refuse (Error M.Invalid_domain_budget)
  else if mode = "sealed" then refuse ~stop:(Eio.Promise.create_resolved ()) (Ok ())
  else
  let endpoint () = get (H.public_get ~name:"hold" ~path:(get (Framework_core.Safe_url.of_string "/hold"))
      ~reason:"Check real domain-local requests") in
  let parent_endpoint = endpoint () in
  let parent_registry = get (H.create [H.route parent_endpoint (fun () () -> H.text "parent")]) in
  let parent_callback = Log.Adapter.sink (fun _ -> failwith "foreign sink invoked") in
  let shared_buffer = Option.get (Log.Adapter.Buffer.create ~capacity:8) in
  let shared_sink = Log.Adapter.Buffer.sink shared_buffer in
  let with_app context serve =
    let owner = Domain.self () in
    let label, owner_seen = match M.worker context with
      | M.First -> "first", domain_first
      | M.Second -> "second", domain_second in
    let provider = L.resource ~name:"fixture" ~acquire:(fun ~sw:_ ->
      Atomic.incr acquired;
      Atomic.set owner_seen (Some owner);
      if label = "first" then resolve ready ();
      Ok ())
      ~release:(fun () -> assert (owner = Domain.self ()); Atomic.incr released_count) in
    match L.run provider (fun () ->
      if label = "second" && String.starts_with ~prefix:"foreign-" mode then Eio.Promise.await first_ready;
      if label = "second" && (mode = "reject" || mode = "early-stop" || mode = "cancel") then (
        Eio.Promise.await first_ready;
        resolve enter ();
        if mode = "reject" then Error () else Eio.Fiber.await_cancel ()
      ) else (
        let route = if mode = "foreign-endpoint" && label = "second" then parent_endpoint else endpoint () in
        let hold () () =
          assert (Domain.self () = owner);
          assert (Option.is_some (H.current_trace ()));
          Atomic.incr handled;
          if mode = "normal" || mode = "active-cancel" then (
            match Atomic.fetch_and_add held 1 with
            | 0 -> resolve first_held (); Eio.Promise.await released
            | 1 -> resolve second_held (); Eio.Promise.await released
            | _ -> ());
          H.text label in
        let expected = fun () -> assert (owner = Domain.self ()) in
        let log_sink = Log.Adapter.sink (fun _ -> expected (); Atomic.incr logs) in
        let registry =
          if mode = "foreign-registry" && label = "second" then parent_registry else
          let route = if mode = "foreign-route" && label = "second" then
              Eio.Domain_manager.run (M.domain_manager context) (fun () -> H.route route hold)
            else H.route route hold in
          get (H.create [route]) in
        let log_sink = if mode = "foreign-sink" && label = "second" then parent_callback
          else if mode = "shared-buffer" then shared_sink else log_sink in
        let app = M.application ~log_sink registry in
        if label = "first" then (
          let rejected =
            Eio.Domain_manager.run (M.domain_manager context) (fun () ->
              match serve app with
              | () -> false
              | exception _ -> true) in
          assert rejected;
          let wrong_fiber = Eio.Fiber.first (fun () ->
            match serve app with () -> false | exception _ -> true) Eio.Fiber.await_cancel in
          assert wrong_fiber);
        serve app;
        if mode = "duplicate" && label = "first" then serve app;
        Ok ())) with
    | Ok outcome -> outcome
    | Error _ -> Error () in
  let listen () =
    match M.run ~env ~stop ~on_listening:(fun port -> Printf.printf "READY %d\n%!" port)
        validated ~with_app with
    | Ok () -> print_endline "stopped"
    | Error M.Application_unavailable -> print_endline "unavailable"
    | Error _ -> failwith "unexpected listener error" in
  let instructions () =
    let stdin = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
    if mode = "early-stop" || mode = "cancel" then (
      Eio.Promise.await entered;
      assert (Atomic.get acquired = 2);
      print_endline "STARTING";
      assert (Eio.Buf_read.line stdin = "stop");
      if mode = "early-stop" then (resolve seal (); Eio.Fiber.await_cancel ())
    ) else if mode = "idle" || mode = "duplicate" || mode = "spread" || mode = "shared-buffer" then (
      assert (Eio.Buf_read.line stdin = "stop");
      resolve seal ();
      Eio.Fiber.await_cancel ()
    ) else if mode = "normal" || mode = "active-cancel" then (
      Eio.Promise.await first_hold;
      Eio.Promise.await second_hold;
      print_endline "HOLDING";
      assert (Eio.Buf_read.line stdin = "stop");
      if mode = "normal" then (
        resolve seal ();
        print_endline "SEALED";
        assert (Eio.Buf_read.line stdin = "release");
        resolve release ();
        Eio.Fiber.await_cancel ())
    ) else Eio.Fiber.await_cancel () in
  Eio.Fiber.first listen instructions;
  assert (Atomic.get acquired = 2 && Atomic.get released_count = 2);
  assert (Atomic.get domain_first <> Atomic.get domain_second);
  if mode = "normal" || mode = "active-cancel" then (
    assert (Atomic.get handled = 2);
    assert (Atomic.get logs >= 4));
  if mode = "shared-buffer" then (
    let batch = Log.Adapter.Buffer.drain shared_buffer in
    let fields = List.map Log.fields batch.records in
    assert (batch.dropped = 0 && List.map (List.assoc "event") fields = ["started"; "returned"]);
    assert (List.for_all (List.mem_assoc "trace_id") fields));
  print_endline "released"
