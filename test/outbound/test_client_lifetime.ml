(* outbound-01 E9: a call made from a fiber outside the client's switch. When
   that switch finishes (after a failure, once its fibers have ended) with the
   call in flight and nothing sent, the call returns [Cancelled]; it never
   raises and never waits for its own deadlines. No helper runs in those cases:
   the calls are still resolving their host. One case uses a stand-in helper:
   the request write starts in the scheduler turn in which the switch finishes.
   Task 8: a client that closes, or whose switch fails, during an attempt
   starts no further attempt or hop.
   E10: a helper that cannot be spawned is [Helper_broken], never an
   exception, also when the process has no descriptor left. *)
module I = Framework_outbound_internal
module E = I.Endpoint

let endpoint =
  match E.declare ~name:"api" ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8")))
          ~host:"api.fixture.test" ~port:443 ~methods:[E.Get; E.Post] ~path_prefix:"/"
          ~limits:E.{ max_request_body = 0; max_response_head = 4096; max_response_headers = 32; max_response_body = 4096 }
          ~timeouts:E.{ resolve_ms = 5000; connect_ms = 500; handshake_ms = 1000; idle_ms = 500; total_ms = 6000 }
          ~max_concurrent:4 () with
  | Ok e -> e
  | Error _ -> assert false

(* Deadlines that cannot end a call while a test holds the domain. *)
let patient =
  match E.declare ~name:"patient" ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8")))
          ~host:"api.fixture.test" ~port:443 ~methods:[E.Get; E.Post] ~path_prefix:"/"
          ~limits:E.{ max_request_body = 0; max_response_head = 4096; max_response_headers = 32; max_response_body = 4096 }
          ~timeouts:E.{ resolve_ms = 5000; connect_ms = 5000; handshake_ms = 25000; idle_ms = 25000; total_ms = 60000 }
          ~max_concurrent:4 () with
  | Ok e -> e
  | Error _ -> assert false

let registry = match I.Registry.make [endpoint; patient] with Ok r -> r | Error _ -> assert false
let material = I.Material.{ root = "r"; root_sha256 = ""; crl = None; crl_sha256 = None }
let ready = I.Material.Ready material

let client ?(executable = "/nonexistent/helper") env ~sw lookup =
  let resolver = I.Resolver.create ~sw ~max_in_flight:4 lookup in
  I.Client.create ~sw env ~environment:Framework_core.Configuration.Test ~registry ~material:(fun _ -> ready)
    ~executable:(Some executable) ~resolver ~max_helpers:4 ()

let call ?(meth = E.Get) ?idempotency_key ?(target = endpoint) client =
  let request = I.Request.make ~meth ~path:"" ?idempotency_key () in
  match I.Client.call client I.Scope.ambient target request with
  | Ok _ -> "ok"
  | Error e -> I.Error.code e
  | exception e -> "raised " ^ Printexc.to_string e

let timed env f =
  let clock = Eio.Stdenv.clock env in
  let started = Eio.Time.now clock in
  let result = f () in
  result, Eio.Time.now clock -. started

exception Stop

(* The client's switch fails while the first call waits for its lookup; the
   lookup then takes [cleanup] seconds to end, and the switch cannot finish
   before it. A second call starts in that window. *)
let failing_switch env ~cleanup =
  let clock = Eio.Stdenv.clock env in
  let shared, share = Eio.Promise.create () and looking, looked = Eio.Promise.create () in
  let failed, fail = Eio.Promise.create () in
  let lookup ~host:_ ~port:_ =
    ignore (Eio.Promise.try_resolve looked ());
    Fun.protect (fun () -> Eio.Fiber.await_cancel ())
      ~finally:(fun () -> Eio.Cancel.protect (fun () -> Eio.Time.sleep clock cleanup)) in
  let results = ref [] in
  let note name f = let value = timed env f in results := (name, value) :: !results in
  Eio.Fiber.all [
    (fun () ->
      match Eio.Switch.run (fun sw ->
              Eio.Promise.resolve share (client env ~sw lookup);
              Eio.Promise.await looking;
              Eio.Switch.fail sw Stop;
              Eio.Promise.resolve fail ()) with
      | () | exception Stop -> ());
    (fun () -> let c = Eio.Promise.await shared in note "in flight" (fun () -> call c));
    (fun () -> let c = Eio.Promise.await shared in note "unsent POST" (fun () -> call ~meth:E.Post c));
    (fun () ->
      let c = Eio.Promise.await shared in
      Eio.Promise.await failed;
      note "while failing" (fun () -> call c))];
  let late = call (Eio.Promise.await shared) in
  !results, late

let test_failing () =
  Eio_main.run @@ fun env ->
  let results, late = failing_switch env ~cleanup:0.5 in
  List.iter (fun name ->
    let code, elapsed = List.assoc name results in
    Alcotest.(check string) name "cancelled" code;
    Alcotest.(check bool) (name ^ " is prompt") true (elapsed < 3.0)) ["in flight"; "unsent POST"; "while failing"];
  Alcotest.(check string) "after the switch finished" "cancelled" late;
  Alcotest.(check int) "no lookup left" 0 (I.Resolver.in_flight ())

(* Control: the caller's own cancellation is never turned into a result. *)
let test_caller () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let looking, looked = Eio.Promise.create () in
  let c = client env ~sw (fun ~host:_ ~port:_ -> Eio.Promise.resolve looked ();
                           Eio.Time.sleep (Eio.Stdenv.clock env) 0.2; Error ()) in
  let returned = ref false in
  Eio.Fiber.first
    (fun () -> match I.Client.call c I.Scope.ambient endpoint (I.Request.make ~meth:E.Get ~path:"" ()) with
               | Ok _ | Error _ -> returned := true)
    (fun () -> Eio.Promise.await looking);
  Alcotest.(check bool) "the call raised, it did not return" false !returned

let localhost ~host:_ ~port:_ = Ok [Option.get (E.parse_address "127.0.0.1")]

let check_unspawned name client =
  List.iter (fun meth ->
    Alcotest.(check string) (name ^ " " ^ E.method_label meth) "helper_broken" (call ~meth client);
    Alcotest.(check int) (name ^ ": no slot held") 0 (I.Client.helpers_running client)) [E.Get; E.Post]

(* Missing, below a file (ENOTDIR) and not executable. *)
let test_unspawnable () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  List.iter (fun executable -> check_unspawned executable (client ~executable env ~sw localhost))
    ["/nonexistent/helper"; "/dev/null/helper"; "/etc/hosts"]

(* Every descriptor is taken except [spare]: the spawn fails at each pipe and
   open in turn. The descriptor limit is lowered first (see the end). *)
let test_no_descriptors () =
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  let c = client env ~sw localhost in
  let rec fill held = match Unix.openfile "/dev/null" [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 with
    | fd -> fill (fd :: held)
    | exception Unix.Unix_error (Unix.EMFILE, _, _) -> held in
  for spare = 0 to 10 do
    let held = fill [] in
    List.iteri (fun i fd -> if i < spare then Unix.close fd) held;
    let codes = List.map (fun meth -> call ~meth c) [E.Get; E.Post] in
    List.iteri (fun i fd -> if i >= spare then Unix.close fd) held;
    Alcotest.(check (list string)) (Printf.sprintf "%d descriptors left" spare) ["helper_broken"; "helper_broken"] codes;
    Alcotest.(check int) "no slot held" 0 (I.Client.helpers_running c)
  done

(* E10: whether the request was sent is read only once the call's fiber has
   ended. The status line is already in the pipe when the client's switch
   finishes, and no fiber ran in between, so the engine sees both in one
   scheduler turn and still starts writing the request. Files order the steps:
   the stand-in has read the frames; then this domain is held until the status
   line has been printed; then the switch finishes. One step is only a delay:
   nothing shows from outside that the engine is already waiting for the status
   line, so [settle_s] gives it time to get there. Too short a delay fails this
   test on a loaded machine (10 ms did, in 2-3% of runs); it cannot make it
   pass wrongly. *)
let settle_s = 0.5

let sent_while_finishing env ?idempotency_key meth =
  let clock = Eio.Stdenv.clock env in
  let directory = Filename.temp_dir "fw-outbound-lifetime-" "" in
  let file name = Filename.concat directory name in
  let write ?(perm = 0o600) name text =
    let out = open_out_gen [Open_wronly; Open_creat; Open_excl] perm (file name) in
    output_string out text;
    close_out out in
  Fun.protect ~finally:(fun () ->
    Array.iter (fun name -> Sys.remove (file name)) (Sys.readdir directory);
    Unix.rmdir directory) @@ fun () ->
  write ~perm:0o700 "helper" (Printf.sprintf {|#!/bin/sh
/bin/dd bs=1 count=%d of=/dev/null
: > '%s'
until [ -e '%s' ]; do /bin/sleep 0.01; done
echo 'PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 5 100 200'
: > '%s'
exec /bin/sleep 60
|} (String.length (I.Material.frame material)) (file "waiting") (file "go") (file "printed"));
  let rec until sleep tries name =
    if not (Sys.file_exists (file name)) then
      if tries = 0 then failwith ("the stand-in helper never reached: " ^ name)
      else (sleep 0.01; until sleep (tries - 1) name) in
  let shared, share = Eio.Promise.create () in
  let (), (code, running) = Eio.Fiber.pair
    (fun () ->
      Eio.Switch.run @@ fun sw ->
      Eio.Promise.resolve share (client ~executable:(file "helper") env ~sw localhost);
      until (Eio.Time.sleep clock) 1500 "waiting";
      Eio.Time.sleep clock settle_s;
      write "go" "";
      until Unix.sleepf 1000 "printed")
    (fun () ->
      let c = Eio.Promise.await shared in
      let code = call ~meth ?idempotency_key ~target:patient c in
      code, I.Client.helpers_running c) in
  Alcotest.(check int) "no helper left" 0 running;
  code

let test_sent_while_finishing () =
  Eio_main.run @@ fun env ->
  let check name expected code = Alcotest.(check string) name expected code in
  check "unkeyed POST" "outcome_unknown" (sent_while_finishing env E.Post);
  check "keyed POST" "cancelled" (sent_while_finishing env ~idempotency_key:"k-1" E.Post);
  check "GET" "cancelled" (sent_while_finishing env E.Get)

(* Task 8. The switch fails, or the client is closed, as the first helper is
   spawned, and the switch cannot finish before the call has ended: only the
   check before each attempt and hop can stop the call. The two scripts lead
   to a retry and to a redirect whose host would need a new lookup. *)
let stops_after_first_helper env ~stop ~meth script =
  let file = Filename.temp_file "fw-outbound-stops-" "" in
  Fun.protect ~finally:(fun () -> Sys.remove file) @@ fun () ->
  Out_channel.with_open_bin file (fun out -> output_string out ("#!/bin/sh\n" ^ script));
  Unix.chmod file 0o700;
  let declare name host =
    match E.declare ~name ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8"))) ~host ~port:443
            ~methods:[E.Get; E.Post] ~path_prefix:"/" ~limits:(E.limits patient) ~timeouts:(E.timeouts patient)
            ~redirects:(E.Follow_declared { max_hops = 1 })
            ~retries:(E.Retry { attempts = 3; base_backoff_ms = 1; max_backoff_ms = 1; retry_statuses = [] })
            ~max_concurrent:1 () with
    | Ok e -> e
    | Error _ -> assert false in
  let first = declare "first" "api.fixture.test" and second = declare "second" "second.fixture.test" in
  let registry = match I.Registry.make [first; second] with Ok r -> r | Error _ -> assert false in
  let shared, share = Eio.Promise.create () and ended, ending = Eio.Promise.create () in
  let spawned = ref 0 and on_spawn = ref ignore in
  let observer = I.Client.{ silent with spawned = (fun _ -> incr spawned; !on_spawn ()) } in
  let (), code = Eio.Fiber.pair
    (fun () ->
      match Eio.Switch.run (fun sw ->
              let client = I.Client.create ~sw env ~environment:Framework_core.Configuration.Test ~registry
                  ~material:(fun _ -> ready) ~executable:(Some file)
                  ~resolver:(I.Resolver.create ~sw ~max_in_flight:4 localhost) ~max_helpers:4 ~observer () in
              on_spawn := (fun () -> stop sw client);
              Eio.Promise.resolve share client;
              Eio.Cancel.protect (fun () -> Eio.Promise.await ended)) with
      | () | exception Stop -> ())
    (fun () ->
      let client = Eio.Promise.await shared in
      let code = call ~meth ~target:first client in
      Eio.Promise.resolve ending ();
      code) in
  Alcotest.(check int) "one helper" 1 !spawned;
  code

let test_no_further_attempt () =
  Eio_main.run @@ fun env ->
  let status = "echo 'PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 5 100 200'\n\
                /bin/cat > /dev/null\n" in
  let refused = "echo 'FAILED connect'; exit 1\n"
  and redirected = status ^ "printf 'HTTP/1.1 303 Other\\r\\nLocation: https://second.fixture.test/\\r\\nContent-Length: 0\\r\\n\\r\\n'\n" in
  List.iter (fun (how, stop) ->
    List.iter (fun (what, meth, script, expected) ->
      Alcotest.(check string) (how ^ ": " ^ what) expected (stops_after_first_helper env ~stop ~meth script))
      ["retry", E.Get, refused, "cancelled"; "hop", E.Get, redirected, "cancelled";
       "hop of a sent POST", E.Post, redirected, "outcome_unknown"])
    ["failing switch", (fun sw _ -> Eio.Switch.fail sw Stop); "closed client", (fun _ client -> I.Client.close client)]

(* E12: the scope is checked again just before the spawn, so a grant that
   expires during the lookup starts no helper. The lookup ends only once the
   grant has expired. [slow] says on which hop: the call's own, or the one
   after a stand-in helper's redirect to another host. *)
let expires_during_lookup env ~slow =
  let file = Filename.temp_file "fw-outbound-expiry-" "" in
  Fun.protect ~finally:(fun () -> Sys.remove file) @@ fun () ->
  Out_channel.with_open_bin file (fun out -> output_string out
    "#!/bin/sh\n\
     echo 'PROFILE_OK tls1.3 TLS_AES_256_GCM_SHA384 MLKEM768 mldsa65 fresh no-early-data chain-mldsa65 5 100 200'\n\
     /bin/cat > /dev/null\n\
     printf 'HTTP/1.1 302 Found\\r\\nLocation: https://second.fixture.test/\\r\\nContent-Length: 0\\r\\n\\r\\n'\n");
  Unix.chmod file 0o700;
  let declare name host =
    match E.declare ~name ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8"))) ~host ~port:443
            ~methods:[E.Get] ~path_prefix:"/" ~limits:(E.limits patient)
            ~timeouts:E.{ (E.timeouts patient) with resolve_ms = 25000 }
            ~redirects:(E.Follow_declared { max_hops = 1 })
            ~retries:(E.Retry { attempts = 3; base_backoff_ms = 1; max_backoff_ms = 1; retry_statuses = [] })
            ~max_concurrent:1 () with
    | Ok e -> e
    | Error _ -> assert false in
  let first = declare "first" "api.fixture.test" and second = declare "second" "second.fixture.test" in
  let registry = match I.Registry.make [first; second] with Ok r -> r | Error _ -> assert false in
  let now () = Eio.Time.now (Eio.Stdenv.clock env) in
  let expires = now () +. 4.0 in
  let looked = ref false and spawned = ref 0 in
  let lookup ~host ~port =
    if host = slow then begin
      looked := true;
      while now () < expires +. 0.05 do Eio.Time.sleep (Eio.Stdenv.clock env) 0.05 done
    end;
    localhost ~host ~port in
  let code = Eio.Switch.run @@ fun sw ->
    let client = I.Client.create ~sw env ~environment:Framework_core.Configuration.Production ~registry
        ~material:(fun _ -> ready) ~executable:(Some file)
        ~resolver:(I.Resolver.create ~sw ~max_in_flight:4 lookup) ~max_helpers:4
        ~observer:I.Client.{ silent with spawned = (fun _ -> incr spawned) } () in
    let scope = I.Scope.Privileged.granted ~endpoints:["first"; "second"]
        ~expires_ms:(Int64.of_float (expires *. 1000.)) in
    match I.Client.call client scope first (I.Request.make ~meth:E.Get ~path:"" ()) with
    | Ok _ -> "ok" | Error e -> I.Error.code e in
  Alcotest.(check bool) "the grant was still valid when the lookup began" true !looked;
  code, !spawned

let test_expires_during_lookup () =
  Eio_main.run @@ fun env ->
  List.iter (fun (slow, helpers) ->
    Alcotest.(check (pair string int)) slow ("grant_refused", helpers) (expires_during_lookup env ~slow))
    ["api.fixture.test", 0; "second.fixture.test", 1]

let limited = "FW_TEST_DESCRIPTOR_LIMIT"

let () =
  (* OCaml has no setrlimit: run again under a shell that lowers the limit. *)
  if Sys.getenv_opt limited = None then begin
    Unix.putenv limited "128";
    Unix.execv "/bin/sh" (Array.append [| "sh"; "-c"; "ulimit -n 128 && exec \"$0\" \"$@\""; Sys.executable_name |]
                            (Array.sub Sys.argv 1 (Array.length Sys.argv - 1)))
  end;
  Alcotest.run "outbound client lifetime"
    ["switch", [Alcotest.test_case "failing and finished client switch" `Quick test_failing;
                Alcotest.test_case "request write starts as the client switch finishes" `Quick test_sent_while_finishing;
                Alcotest.test_case "no further attempt or hop once the client stops" `Quick test_no_further_attempt;
                Alcotest.test_case "a grant that expires during the lookup" `Quick test_expires_during_lookup;
                Alcotest.test_case "caller cancellation propagates" `Quick test_caller];
     "spawn", [Alcotest.test_case "a helper that cannot be spawned" `Quick test_unspawnable;
               Alcotest.test_case "no descriptors left" `Quick test_no_descriptors]]
