module H = Framework_http.Http
module Pq = Framework_http_pq_bootstrap
module O = Pq.Operator

let required = function Ok value -> value | Error _ -> failwith "invalid operator fixture"

let label = function
  | Ok () -> "OK"
  | Error O.Invalid_generation -> "INVALID_GENERATION"
  | Error O.Invalid_roster -> "INVALID_ROSTER"
  | Error O.Missing_floor -> "MISSING_FLOOR"
  | Error O.Floor_unconfirmed -> "FLOOR_UNCONFIRMED"
  | Error O.Superseded -> "SUPERSEDED"
  | Error O.Unknown_generation -> "UNKNOWN_GENERATION"
  | Error O.No_active_generation -> "NO_ACTIVE_GENERATION"
  | Error O.Busy -> "BUSY"
  | Error O.Closed -> "CLOSED"
  | Error O.Enrollment_mismatch -> "ENROLLMENT_MISMATCH"
  | Error (O.Transport Pq.Cleanup_failed) -> "CLEANUP_FAILED"
  | Error (O.Transport Pq.Credentials_refused) -> "CREDENTIALS_REFUSED"
  | Error (O.Transport Pq.Production_disabled) -> "PRODUCTION_REFUSED"
  | Error (O.Transport _) -> "TRANSPORT_REFUSED"

type reads = { mutable entered : int; mutable pause_next : bool }

let routes ?label_text operator reads =
  let endpoint name = required (H.public_get ~name:("operator." ^ name)
      ~path:(required (Framework_core.Safe_url.of_string ("/" ^ name))) ~reason:"owned PQ fixture") in
  let health = H.route (endpoint "health") (fun () () ->
    H.text (Option.value label_text ~default:"enrolled")) in
  let wait () =
    Printf.printf "ENTER\n%!";
    Fun.protect Eio.Fiber.await_cancel ~finally:(fun () -> Printf.printf "LEFT\n%!") in
  let hold = H.route (endpoint "hold") (fun () () -> wait ()) in
  let reading = required (H.public_numeric_get ~name:"operator.reading"
      ~prefix:(required (Framework_core.Safe_url.of_string "/reading"))
      ~parameter:"number" ~reason:"controlled client cutover fixture") in
  let read = H.route_numeric reading (fun () number ->
    reads.entered <- reads.entered + 1;
    if reads.pause_next then (reads.pause_next <- false; wait ())
    else
      let body = "reading=" ^ Int64.to_string (H.Numeric_id.to_int64 number) in
      H.text (match label_text with None -> body | Some label -> label ^ " " ^ body)) in
  let self_revoke = H.route (endpoint "self-revoke") (fun () () ->
    H.text (label (O.revoke operator ~through:1L))) in
  required (Pq.public_routes (required (H.create [health; hold; self_revoke; read])))

(* One-shot barriers exist only in the probe. The delegated process manager
   still starts the installed executable with its original environment/fds. *)
type barrier = {
  entered : unit Eio.Promise.t;
  passed : unit Eio.Promise.t;
  wait : unit -> unit;
  release : unit -> unit;
}

let barrier () =
  let entered, enter = Eio.Promise.create () and released, release = Eio.Promise.create () in
  let passed, pass = Eio.Promise.create () in
  let wait () =
    Eio.Promise.resolve enter ();
    Eio.Promise.await released;
    Eio.Promise.resolve pass () in
  {entered; passed; wait;
   release = (fun () -> ignore (Eio.Promise.try_resolve release ()))}

type barriers = {
  mutable warmup : barrier option;
  mutable peer_release : barrier option;
  mutable started : int;
  mutable live : int;
  mutable peak : int;
}

exception Cancel_operation

let cancellable ~sw f =
  let context, started = Eio.Promise.create () in
  let result = Eio.Fiber.fork_promise ~sw (fun () ->
    Eio.Cancel.sub (fun ctx -> Eio.Promise.resolve started ctx; f ctx)) in
  let cancel () = Eio.Cancel.cancel (Eio.Promise.await context) Cancel_operation in
  result, cancel

let expect_cancelled result =
  match Eio.Promise.await result with
  | Error (Eio.Cancel.Cancelled Cancel_operation) -> ()
  | Error exn -> raise exn
  | Ok _ -> failwith "expected caller cancellation"

let warmup_race operator barriers ~cancel_candidate =
  Eio.Switch.run @@ fun sw ->
  let gate = barrier () in
  barriers.warmup <- Some gate;
  let result, cancel = cancellable ~sw (fun _ -> O.activate operator ~sequence:2L) in
  Fun.protect ~finally:gate.release (fun () ->
    Eio.Promise.await gate.entered;
    assert (O.activate operator ~sequence:3L = Error O.Busy);
    if cancel_candidate then (
      cancel ();
      expect_cancelled result)
    else (
      required (O.revoke operator ~through:2L);
      gate.release ();
      assert (Eio.Promise.await_exn result = Error O.Superseded)))

let cancel_during_drain operator gate =
  Eio.Switch.run @@ fun sw ->
  let result, cancel = cancellable ~sw (fun ctx ->
    Fun.protect ~finally:(fun () -> assert (Eio.Promise.is_resolved gate.passed)) (fun () ->
      required (O.activate operator ~sequence:2L);
      (* The caller may observe cancellation at its next check after the
         published activation finishes its protected drain. *)
      Eio.Cancel.check ctx)) in
  Fun.protect ~finally:gate.release (fun () ->
    Eio.Promise.await gate.entered;
    cancel ();
    Eio.Fiber.yield ();
    assert (not (Eio.Promise.is_resolved result));
    assert (O.activate operator ~sequence:3L = Error O.Busy);
    gate.release ();
    expect_cancelled result)

let commands env operator request_stop barriers (reads : reads) =
  let drain_gate = ref None in
  let input = Eio.Buf_read.of_flow ~max_size:64 (Eio.Stdenv.stdin env) in
  let report operation outcome = Printf.printf "%s %s\n%!" operation (label outcome) in
  let rec read () =
    match Eio.Buf_read.line input with
    | "STOP" | exception End_of_file -> Eio.Promise.resolve request_stop (); `Stop_daemon
    | command ->
        (match String.split_on_char ' ' command with
         | ["READS"] -> Printf.printf "READS %d\n%!" reads.entered
         | ["PEERS"] -> Printf.printf "PEERS %d %d %d\n%!"
             barriers.started barriers.live barriers.peak
         | ["PAUSE_NEXT"] when not reads.pause_next ->
             reads.pause_next <- true;
             report command (Ok ())
         | ["ACTIVATE"; value] -> report "ACTIVATE" (O.activate operator ~sequence:(Int64.of_string value))
         | ["REVOKE"; value] -> report "REVOKE" (O.revoke operator ~through:(Int64.of_string value))
         | ["RACE_FLOOR"] | ["CANCEL_WARMUP"] ->
             warmup_race operator barriers ~cancel_candidate:(command = "CANCEL_WARMUP");
             report command (Ok ())
         | ["ARM_DRAIN"] ->
             let gate = barrier () in
             barriers.peer_release <- Some gate;
             drain_gate := Some gate;
             report command (Ok ())
         | ["CANCEL_DRAIN"] ->
             cancel_during_drain operator (Option.get !drain_gate);
             drain_gate := None;
             report command (Ok ())
         | _ -> failwith "invalid operator command");
        read () in
  read ()

let rec approvals = function
  | [] -> []
  | sequence :: credential_directory :: certificate_sha256 :: client_key_sha256 :: tail ->
      required (O.generation ~sequence:(Int64.of_string sequence) ~credential_directory
        ~certificate_sha256 ~client_key_sha256) :: approvals tail
  | _ -> invalid_arg "incomplete fixture roster"

let with_fixture_process_manager env barriers ~release_fault =
  let injected = ref false in
  let module Manager = Eio_unix.Process.Make_mgr (struct
    type t = Eio_unix.Process.mgr_ty Eio.Resource.t
    let spawn_unix mgr ~sw ?cwd ?pgid ?uid ?gid ?login_tty ~env ~fds ~executable args =
      let peer = List.exists (fun (index, _, _) -> index = 3) fds in
      (* Register before spawn so the process manager's own release hook
         runs first. Exclude enrollment checks, which have no peer fd. *)
      let spawned = ref None in
      if peer then
        Eio.Switch.on_release sw (fun () ->
          Option.iter (fun child ->
            ignore (Eio.Process.await child);
            barriers.live <- barriers.live - 1) !spawned);
      let child = Eio_unix.Process.spawn_unix ~sw mgr ?cwd ?pgid ?uid ?gid ?login_tty
          ~env ~fds ~executable args in
      if peer then (
        spawned := Some child;
        barriers.started <- barriers.started + 1;
        barriers.live <- barriers.live + 1;
        barriers.peak <- max barriers.peak barriers.live);
      if List.mem "--check-enrollment" args then
        Option.iter (fun gate ->
          barriers.warmup <- None;
          Eio.Process.await_exn child;
          gate.wait ()) barriers.warmup;
      if peer then
        Option.iter (fun gate ->
          barriers.peer_release <- None;
          Eio.Switch.on_release sw gate.wait) barriers.peer_release;
      if release_fault && not !injected && peer then (
        injected := true;
        Eio.Switch.on_release sw (fun () -> failwith "owned peer release fault"));
      child
  end) in
  let process_mgr = Eio.Resource.T (Eio.Stdenv.process_mgr env,
      Eio_unix.Process.Pi.mgr_unix (module Manager)) in
  Eio_unix.Stdenv.override env ~process_mgr

let main (env : Eio_unix.Stdenv.base) helper work_directory floor initial generations =
  let barriers = {warmup=None; peer_release=None; started=0; live=0; peak=0} in
  let release_fault = Sys.getenv_opt "FRAMEWORK_TEST_PQ_RELEASE_FAULT" = Some "1" in
  let env = with_fixture_process_manager env barriers ~release_fault in
  let revoked_through = if floor = "missing" then None else Some (Int64.of_string floor) in
  let approved = approvals generations in
  let escaped = ref None in
  let dns_name = "http.fixture.test" in
  let scope run =
    match Sys.getenv_opt "FRAMEWORK_TEST_PQ_FLOOR_DIRECTORY" with
    | None -> O.with_operator env ~helper ~work_directory ~dns_name ~port:0 ~revoked_through ~approved run
    | Some directory ->
        let floor = required (O.retained_floor ~directory ~authority:(String.make 64 'a')
            ~minimum:(Option.get revoked_through)) in
        if initial = "record" then (
          print_string (required (O.initial_floor_record floor ~dns_name ~approved));
          exit 0);
        O.with_retained_operator env ~helper ~work_directory ~dns_name ~port:0 ~floor ~approved run in
  let result = scope (fun operator ->
        escaped := Some operator;
        if Option.is_some (Sys.getenv_opt "FRAMEWORK_TEST_PQ_FLOOR_DIRECTORY") then
          assert (scope (fun _ -> ()) = Error O.Busy);
        let foreign = Domain.spawn (fun () -> O.revoke operator ~through:100L) in
        assert (Domain.join foreign = Error O.Closed);
        let offload = Eio_unix.run_in_systhread (fun () -> O.revoke operator ~through:100L) in
        assert (offload = Error O.Closed);
        match O.activate operator ~sequence:(Int64.of_string initial) with
        | Error _ as refused -> refused
        | Ok () ->
            Eio.Switch.run @@ fun sw ->
            let stop, request_stop = Eio.Promise.create () in
            let reads = {entered=0; pause_next=false} in
            let ready port =
              Printf.printf "READY %d\n%!" port;
              Eio.Fiber.fork_daemon ~sw (fun () -> commands env operator request_stop barriers reads) in
            if Sys.getenv_opt "FRAMEWORK_TEST_PQ_ENROLLED_ROUTES" <> Some "1" then
              O.serve operator (routes operator reads) ~max_connections:2 ~stop ~on_listening:ready
            else (
              let bindings = List.mapi (fun i generation ->
                let label_text = "enrolled-" ^ string_of_int (i + 1) in
                generation, routes ~label_text operator reads) approved in
              let serve bindings on_listening =
                O.serve_enrolled operator bindings ~max_connections:2 ~stop ~on_listening in
              let refuse invalid =
                assert (serve invalid (fun _ -> failwith "invalid roster bound a listener") =
                        Error O.Invalid_roster) in
              match bindings, generations with
              | ((_, app) as first) :: ((_ :: tail) as rest),
                sequence :: directory :: certificate :: key :: _ ->
                  let changed certificate_sha256 client_key_sha256 =
                    let other = required (O.generation ~sequence:(Int64.of_string sequence)
                        ~credential_directory:directory ~certificate_sha256 ~client_key_sha256) in
                    refuse ((other, app) :: rest) in
                  refuse [];
                  refuse rest;
                  refuse (first :: bindings);
                  refuse (first :: first :: tail);
                  changed certificate (String.make 64 '0');
                  changed (String.make 64 '0') key;
                  serve (List.rev bindings) ready
              | _ -> failwith "missing route fixtures")) in
  let outcome = match result with Ok result -> result | Error _ as error -> error in
  if barriers.live <> 0 || barriers.peak > 2 then failwith "peer helper scope mismatch";
  (match !escaped with
   | None -> ()
   | Some operator -> assert (O.revoke operator ~through:100L = Error O.Closed));
  Printf.printf "RESULT %s\n%!" (label outcome);
  if outcome = Ok () then 0 else 1

let () =
  match Array.to_list Sys.argv with
  | _ :: helper :: work_directory :: floor :: initial :: generations ->
      exit (Eio_main.run (fun env -> main env helper work_directory floor initial generations))
  | _ -> invalid_arg "fixture arguments"
