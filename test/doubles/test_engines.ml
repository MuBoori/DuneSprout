(* outbound-03 Task 2: the virtual clock and the scripted process manager under
   the real engines, through the seams of Task 1. The steps here are only as
   large as these tests need; the doubles have their own. The limits are 20 s and
   more, and no test waits for one in real time. *)
module Clock = Framework_scripted.Clock
module Process = Framework_scripted.Process
module Fiber = Eio.Fiber
module Promise = Eio.Promise

let times = 50

let case bound name run = Alcotest.test_case name `Quick (fun () ->
  Bound.run bound name (fun () -> Eio_main.run (fun env -> run (env :> Eio_unix.Stdenv.base))))

let open_descriptors = Descriptors.count
let strings = Alcotest.(check (list string))

(* The same result each time, and no descriptor left. *)
let each name expected run =
  let before = open_descriptors () in
  for n = 1 to times do strings (Printf.sprintf "%s, time %d" name n) expected (run ()) done;
  Alcotest.(check int) (name ^ ": descriptors") before (open_descriptors ())

let start = Clock.now (Clock.create () : unit Clock.t)
let moved clock = Printf.sprintf "at %g s" (Mtime.Span.to_float_ns (Mtime.span start (Clock.now clock)) /. 1e9)

(* Eio rounds a length down to nanoseconds, so [first] and then [second] can end
   1 ns before their sum or after it. A sweep with some of each kind, with the
   total limit at their sum: it is always the total limit that ends it. Twice the
   same length is never more than its double. *)
let sweep ?(kinds = [-1; 0; 1]) run ~first =
  let span ms = Int64.of_float (float_of_int ms /. 1000. *. 1e9) in
  let kind (first, second) = Int64.compare (span (first + second)) (Int64.add (span first) (span second)) in
  let lengths = List.init 4000 (fun n -> let second = 5001 + 3 * n in first second, second) in
  List.iter (fun wanted ->
    let some = List.filteri (fun n _ -> n < 40) (List.filter (fun pair -> kind pair = wanted) lengths) in
    Alcotest.(check int) (Printf.sprintf "lengths of kind %d" wanted) 40 (List.length some);
    strings (Printf.sprintf "not ended by the total limit, kind %d" wanted) [] (List.filter_map (fun (first, second) ->
      match List.hd (run first second) with
      | "timeout:total" -> None
      | other -> Some (Printf.sprintf "%d and %d ms: %s" first second other)) some)) kinds

let io_error = Eio.Fs.err (Eio.Fs.Not_found (Eio_unix.Unix_error (Unix.ENOENT, "", "")))
let unix_error = Unix.Unix_error (Unix.EIO, "", "")

module Outbound = struct
  module I = Framework_outbound_internal
  module E = I.Endpoint
  module C = I.Client

  (* Each plays the helper of one connection. *)
  type step = Refuses | Connect_times_out | Answers of string | Silent of string

  let endpoint ?(name = "api") ?(resolve = 10_000) ?(connect = 10_000) ?(idle = 20_000) ?(total = 60_000)
      ?(attempts = 1) ?(backoff = 20_000) () =
    Result.get_ok (E.declare ~name ~endpoint_class:(E.Internal (Option.to_list (E.range "127.0.0.0/8")))
      ~host:"api.double.test" ~port:443 ~methods:[E.Get; E.Post] ~path_prefix:"/"
      ~limits:{ max_request_body = 64; max_response_head = 4096; max_response_headers = 32; max_response_body = 40_000 }
      ~timeouts:{ resolve_ms = resolve; connect_ms = connect; handshake_ms = 10_000; idle_ms = idle; total_ms = total }
      ~redirects:E.Refuse_redirects ~max_concurrent:8
      ~retries:(if attempts = 1 then E.No_retries
                else E.Retry { attempts; base_backoff_ms = backoff; max_backoff_ms = backoff; retry_statuses = [] }) ())

  let play clock ~connect step t =
    let frame () = ignore (Process.read_exactly t 0 (Int32.to_int (String.get_int32_be (Process.read_exactly t 0 4) 0))) in
    frame (); frame ();
    match step with
    | None -> `Exited 9
    | Some Refuses -> Process.write t 1 "FAILED connect\n"; `Exited 1
    | Some Connect_times_out ->
        Clock.advance clock (float_of_int connect /. 1000.); Process.write t 1 "TIMEOUT connect\n"; `Exited 1
    | Some (Answers text | Silent text as step) ->
        Process.write t 1 (I.Status_record.profile_line { handshake_ms = 0; wire_out = 0; wire_in = 0 } ^ "\n");
        Process.drain t 0;
        Process.write t 1 text;
        match step with
        | Silent _ -> Clock.silence clock ~within:C.Total C.Idle
        | _ -> `Exited 0

  type client = { client : C.t; steps : step list ref; clocks : C.limit Clock.t list ref }

  let localhost = Ok [Option.get (E.parse_address "127.0.0.1")]

  let with_client env ?lookup ?(limiting = fun clock limit _ -> Clock.mono ~limit clock) endpoints steps use =
    Eio.Switch.run @@ fun sw ->
    let steps = ref steps and clocks = ref [] in
    let world () =
      let clock = Clock.create () in
      clocks := clock :: !clocks;
      let connect = ref 0 in
      let helper t =
        let step = match !steps with [] -> None | step :: rest -> steps := rest; Some step in
        play clock ~connect:!connect step t in
      let lookup ~host:_ ~port:_ = match lookup with Some lookup -> lookup clock | None -> localhost in
      C.{ env = Eio_unix.Stdenv.override env ~process_mgr:(Process.manager helper) ~mono_clock:(Clock.mono clock);
          resolver = I.Resolver.create ~sw ~max_in_flight:32 lookup; backoff = Clock.advance clock;
          draw = (fun bound -> bound - 1); limiting = limiting clock;
          connecting = (fun endpoint _ -> connect := (E.timeouts endpoint).connect_ms) } in
    let client = C.create ~sw env ~environment:Framework_core.Configuration.Test
        ~registry:(Result.get_ok (I.Registry.make endpoints))
        ~material:(fun _ -> I.Material.Ready { root = "root"; root_sha256 = ""; crl = None; crl_sha256 = None })
        ~executable:(Some "/nonexistent/helper") ~resolver:(I.Resolver.create ~sw ~max_in_flight:32 (fun ~host:_ ~port:_ -> Error ()))
        ~max_helpers:64 ~world () in
    let result = use { client; steps; clocks } in
    (* Not a check of Alcotest, whose output is for one domain. *)
    if C.slots_held client <> 0 then failwith "a slot is still held";
    result

  let call ?(meth = E.Get) { client; _ } endpoint =
    match C.call client I.Scope.ambient endpoint (I.Request.make ~meth ~path:"" ()) with
    | Ok r -> Printf.sprintf "ok %S after %d" r.body r.attempts
    | Error e -> I.Error.code e

  let ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
  let part = "HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\npart"

  (* The result, the time on the clock of the call and the steps left. *)
  let one env ?meth ?lookup endpoint steps () =
    with_client env ?lookup [endpoint] steps @@ fun made ->
    let result = call ?meth made endpoint in
    [result; moved (List.hd !(made.clocks)); string_of_int (List.length !(made.steps))]

  let hangs clock = ignore (Clock.pass clock ~within:C.Total C.Resolve : [ `Passed | `Within ]); Error ()

  let test_retry env =
    each "one retry" ["ok \"ok\" after 2"; "at 20 s"; "0"] (one env (endpoint ~attempts:2 ()) [Refuses; Answers ok]);
    each "two" ["ok \"ok\" after 3"; "at 20 s"; "0"]
      (one env (endpoint ~attempts:3 ~backoff:10_000 ()) [Refuses; Refuses; Answers ok]);
    (* The total limit ends the call in the backoff, and no further step is taken. *)
    each "total during a backoff" ["timeout:total"; "at 20 s"; "1"]
      (one env (endpoint ~total:15_000 ~idle:10_000 ~attempts:2 ()) [Refuses; Answers ok]);
    each "at its end" ["timeout:total"; "at 20 s"; "1"] (one env (endpoint ~total:20_000 ~attempts:2 ()) [Refuses; Answers ok]);
    let connect = [Connect_times_out; Connect_times_out; Connect_times_out] in
    each "three connect limits" ["retry_exhausted:timeout:connect"; "at 30.02 s"; "0"]
      (one env (endpoint ~connect:10_000 ~total:31_000 ~attempts:3 ~backoff:10 ()) connect);
    each "beyond the total limit" ["timeout:total"; "at 30.02 s"; "0"]
      (one env (endpoint ~connect:10_000 ~total:25_000 ~attempts:3 ~backoff:10 ()) connect)

  let test_silence env =
    let whole = "HTTP/1.1 200 OK\r\nContent-Length: 40000\r\n\r\n" ^ String.make 40_000 'b' in
    List.iter (fun (what, text) ->
      let each name expected endpoint = each (name ^ ", after " ^ what) expected endpoint in
      each "idle below total" ["timeout:idle"; "at 20 s"; "0"] (one env (endpoint ()) [Silent text]);
      each "with a request that is not repeated" ["outcome_unknown"; "at 20 s"; "0"] (one env ~meth:E.Post (endpoint ()) [Silent text]);
      each "total below idle" ["timeout:total"; "at 10 s"; "0"] (one env (endpoint ~total:10_000 ()) [Silent text]);
      each "equal" ["timeout:total"; "at 20 s"; "0"] (one env (endpoint ~total:20_000 ()) [Silent text]))
      ["nothing", ""; "a part", part; "a response", ok; "many reads", whole];
    (* The engine sees everything that was written before a limit passes. *)
    each "a byte too many" ["malformed_response"; "at 0 s"; "0"] (one env (endpoint ()) [Silent (whole ^ "b")]);
    each "after a retry" ["retry_exhausted:timeout:idle"; "at 40 s"; "0"] (one env (endpoint ~attempts:2 ()) [Refuses; Silent part])

  let test_rounding env =
    let retried first idle = one env (endpoint ~attempts:2 ~backoff:first ~idle ~total:(first + idle) ()) [Refuses; Silent part] () in
    each "backoff and idle limit of 8152 ms" ["timeout:total"; "at 16.304 s"; "0"] (fun () -> retried 8152 8152);
    sweep retried ~kinds:[0; 1] ~first:Fun.id;
    sweep retried ~first:(fun _ -> 10_000);
    sweep ~first:(fun _ -> 10_000) (fun first resolve ->
      one env ~lookup:(fun clock -> Clock.advance clock (float_of_int first /. 1000.); hangs clock)
        (endpoint ~resolve ~total:(first + resolve) ()) [] ())

  (* What the interface says of a [limiting] that raises all the same. *)
  let test_limiting env =
    let api = endpoint () in
    let raises name raised wanted expected =
      let limiting clock limit _ = if limit = wanted then raise raised else Clock.mono ~limit clock in
      each name [expected] (fun () -> with_client env ~limiting [api] [Silent part] @@ fun made ->
        [match call made api with result -> result | exception e when e == raised -> "it left the call"]) in
    List.iter (fun (kind, raised, for_idle) ->
      raises (kind ^ ", total") raised C.Total "it left the call";
      raises (kind ^ ", resolve") raised C.Resolve "it left the call";
      raises (kind ^ ", idle") raised C.Idle for_idle)
      ["an exception", Exit, "it left the call"; "Unix_error", unix_error, "it left the call"; "Eio.Io", io_error, "helper_broken"]

  let test_beside env =
    let api = endpoint () in
    let answers = "ok \"ok\" after 1" in
    each "a silent call among others" [answers; answers; answers; "timeout:idle"; "at 0 s"; "at 0 s"; "at 0 s"; "at 20 s"] (fun () ->
      with_client env [api] [Answers ok; Silent part; Answers ok; Answers ok] @@ fun made ->
      let results = Fiber.List.map (fun () -> call made api) [(); (); (); ()] in
      List.sort compare results @ List.sort compare (List.map moved !(made.clocks)));
    (* A client belongs to one domain, its calls' clocks too. *)
    let domains = Fiber.List.map (fun steps ->
      Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
        List.init times (fun _ -> List.hd (one env api steps ())))) [[Silent part]; [Answers ok]; [Silent ""]] in
    Alcotest.(check (list (list string))) "in three domains"
      (List.map (fun result -> List.init times (fun _ -> result)) ["timeout:idle"; answers; "timeout:idle"]) domains

  let test_lookup env =
    each "resolve" ["timeout:resolve"; "at 10 s"; "0"] (one env ~lookup:hangs (endpoint ()) []);
    each "equal" ["timeout:total"; "at 10 s"; "0"] (one env ~lookup:hangs (endpoint ~total:10_000 ()) []);
    (* The resolve limit then begins five seconds after the total limit. *)
    each "total earlier" ["timeout:total"; "at 10 s"; "0"]
      (one env ~lookup:(fun clock -> Clock.advance clock 5.; hangs clock) (endpoint ~total:10_000 ()) []);
    Alcotest.(check int) "lookups in flight" 0 (I.Resolver.in_flight ())

  (* The engine ends a silent step with its call. *)
  let test_cancelled env =
    let api = endpoint () in
    each "a caller that gives up" ["gave up"; "ok \"ok\" after 1"] (fun () ->
      with_client env [api] [Silent part; Answers ok] @@ fun made ->
      let first = Fiber.first (fun () -> call made api) (fun () ->
        while !(made.steps) <> [Answers ok] do Fiber.yield () done; "gave up") in
      let second = call made api in
      [first; second]);
    (* At every moment from the start of the call to its end by the idle limit. *)
    let before = open_descriptors () in
    let results = List.init 300 (fun n ->
      with_client env [api] [Silent part] @@ fun made ->
      let first = Fiber.first (fun () -> call made api) (fun () -> for _ = 1 to n do Fiber.yield () done; "gave up") in
      made.steps := [Answers ok];
      Alcotest.(check string) "then a good call" "ok \"ok\" after 1" (call made api);
      first) in
    strings "no other end" [] (List.filter (fun result -> not (List.mem result ["gave up"; "timeout:idle"])) results);
    Alcotest.(check int) "descriptors" before (open_descriptors ())
end

module Runs = struct
  module I = Framework_process_internal
  module P = I.Program
  module R = I.Runner

  type step = Finishes | Silent of string | Late_then_silent | Deaf of unit Promise.u | Blocks

  let declare ?(effect_kind = P.Read_only) ?(idle = 30_000) ?(total = 60_000) () =
    Result.get_ok (P.declare ~name:"tool" ~args:I.Args.empty ~argv0:"tool" ~effect_kind ~max_concurrent:8
      ~limits:{ max_stdin = 200_000; max_stdout = 70_000; max_stderr = 0; cpu_seconds = 1; file_bytes = 0; open_files = 8;
                address_space = 64 * 1024 * 1024 }
      ~timeouts:{ idle_ms = idle; total_ms = total } ())

  let play clock step t =
    Process.write t 4 "R";
    let head = Process.read_exactly t 3 12 in
    ignore (Process.read_exactly t 3 (Int32.to_int (String.get_int32_be head 8) - 12));
    let record text = Process.write t 4 ("v1 " ^ text ^ " group_clean\n"); `Exited 0 in
    let silence () = Clock.silence clock ~within:R.Total_limit R.Idle_limit in
    match step with
    | Deaf begun -> prerr_endline "deaf"; Promise.resolve begun (); Fiber.await_cancel ()
    | Blocks -> prerr_endline "blocks"; ignore (Unix.read (fst (Unix.pipe ())) (Bytes.create 1) 0 1 : int); assert false
    | Finishes -> Process.drain t 0; Process.write t 1 "out"; record "exited 0 alone ended"
    | Silent _ | Late_then_silent ->
        (* The answer to a stop, at any time. *)
        Fiber.first (fun () -> ignore (Process.read_exactly t 3 1)) (fun () ->
          (match step with
           | Late_then_silent -> Clock.advance clock 10.; Process.write t 1 "late"
           | Silent text -> Process.drain t 0; Process.write t 1 text
           | Finishes | Deaf _ | Blocks -> ());
          silence ());
        record "signaled 9 alone stopped"

  type runner = { runner : R.t; steps : step list ref; clocks : R.limit Clock.t list ref; ends : string list ref }

  let with_files use =
    let directory = Filename.temp_dir "fw-doubles-" "" in
    let file name = Filename.concat directory name in
    Fun.protect ~finally:(fun () -> Unix.rmdir (file "work"); Sys.remove (file "guard"); Sys.remove (file "tool"); Unix.rmdir directory)
    @@ fun () ->
    Unix.mkdir (file "work") 0o700; Unix.chmod (file "work") 0o500;
    List.iter (fun name -> Out_channel.with_open_bin (file name) ignore) ["guard"; "tool"];
    Unix.chmod (file "guard") 0o500;
    use file

  let with_runner env ?(limiting = fun clock limit _ -> Clock.mono ~limit clock) file program steps use =
    let descriptor = Unix.openfile (file "tool") [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
    Fun.protect ~finally:(fun () -> Unix.close descriptor) @@ fun () ->
    let steps = ref steps and clocks = ref [] and ends = ref [] and lock = Mutex.create () in
    let world () =
      let clock = Clock.create () in
      Mutex.protect lock (fun () -> clocks := clock :: !clocks);
      let guard t =
        match Mutex.protect lock (fun () -> match !steps with [] -> None | step :: rest -> steps := rest; Some step) with
        | Some step -> play clock step t
        | None -> `Exited 14 in
      R.{ env = Eio_unix.Stdenv.override env ~process_mgr:(Process.manager guard) ~mono_clock:(Clock.mono clock);
          limiting = limiting clock; starting = (fun _ _ -> ()); refused = ignore } in
    let installation = I.Installation.make ~guard:(Option.get (I.Installation.guard (file "guard")))
        (Option.get (I.Installation.directory (file "work"))) I.Installation.Group
        ["tool", Ok (I.Installation.program ~path:(file "tool") ~descriptor (Unix.fstat descriptor))] in
    let on_end (ended : R.run_end) =
      Mutex.protect lock (fun () -> ends := (ended.outcome ^ if ended.cleanup = Some R.Group_clean then "" else " unconfirmed") :: !ends) in
    R.with_runner env ~environment:Framework_core.Configuration.Test ~registry:(Result.get_ok (I.Registry.make [P.Program program]))
      ~installation ~on_end ~world ~process_slots:(Atomic.make 0) (fun runner -> use { runner; steps; clocks; ends })

  let run ?(input = "") { runner; _ } program =
    match R.run runner I.Scope.ambient (P.invoke ~stdin:input program) with
    | Ok r -> Printf.sprintf "ok %d %S" r.exit_status r.stdout
    | Error e -> I.Error.code e

  let one env file ?input program step () =
    with_runner env file program [step] @@ fun made ->
    let result = run ?input made program in
    [result; moved (List.hd !(made.clocks))]

  let test_silence env =
    with_files @@ fun file ->
    let input = String.make 150_000 'i' in
    let one = one env file in
    each "an answer" ["ok 0 \"out\""; "at 0 s"] (one ~input (declare ()) Finishes);
    List.iter (fun (what, input, text) ->
      let each name expected program = each (name ^ ", " ^ what) expected (one ~input program (Silent text)) in
      each "idle below total" ["timeout:idle"; "at 30 s"] (declare ());
      each "with an effect" ["outcome_unknown"; "at 30 s"] (declare ~effect_kind:P.Effectful ());
      each "total below idle" ["timeout:total"; "at 10 s"] (declare ~total:10_000 ());
      each "equal" ["timeout:total"; "at 30 s"] (declare ~total:30_000 ()))
      ["nothing", "", ""; "after output", "", "part"; "with a large input", input, "part"];
    each "output over the cap" ["output_too_large"; "at 0 s"] (one (declare ()) (Silent (String.make 70_001 'o')));
    (* The engine's first idle limit finds progress, and it begins another. *)
    each "progress after ten seconds" ["timeout:idle"; "at 40 s"] (one (declare ()) Late_then_silent);
    each "and total before the next limit" ["timeout:total"; "at 35 s"] (one (declare ~total:35_000 ()) Late_then_silent)

  let test_rounding env =
    with_files @@ fun file ->
    sweep ~first:(fun _ -> 10_000) (fun first idle -> one env file (declare ~idle ~total:(first + idle) ()) Late_then_silent ())

  let test_beside env =
    with_files @@ fun file ->
    let program = declare () in
    let pair other = fun () ->
      with_runner env file program [Finishes; Silent "part"; Finishes] @@ fun made ->
      let first, (second, third) = Fiber.pair (fun () -> run made program)
          (fun () -> Fiber.pair (fun () -> other (fun () -> run made program)) (fun () -> run made program)) in
      List.sort compare [first; second; third] @ List.sort compare (List.map moved !(made.clocks)) in
    let expected = ["ok 0 \"out\""; "ok 0 \"out\""; "timeout:idle"; "at 0 s"; "at 0 s"; "at 30 s"] in
    each "in one domain" expected (pair (fun run -> run ()));
    each "one in another domain" expected (pair (Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env)))

  (* What the interface says of a [limiting] that raises all the same. *)
  let test_limiting env =
    with_files @@ fun file ->
    let program = declare () in
    let raises name raised expected = List.iter (fun wanted ->
      let limiting clock limit _ = if limit = wanted then raise raised else Clock.mono ~limit clock in
      each name expected (fun () -> with_runner env ~limiting file program [Finishes; Finishes] @@ fun made ->
        let first = run made program in
        [first; run made program])) [R.Total_limit; R.Idle_limit] in
    raises "an exception" Exit ["cleanup_unconfirmed"; "program_disabled:cleanup_unconfirmed"];
    (* Such a limit is then missing, which these steps do not need. *)
    List.iter (fun raised -> raises "an error of the system" raised ["ok 0 \"out\""; "ok 0 \"out\""]) [unix_error; io_error]

  let silent_begun made =
    let idle clock = List.mem_assoc (Some R.Idle_limit) (Clock.waits clock) in
    while not (List.exists idle !(made.clocks)) do Fiber.yield () done

  (* The engine asks a silent step to stop, whatever the clock does. *)
  let test_stopped env =
    with_files @@ fun file ->
    let given_up effect_kind outcome =
      let program = declare ~effect_kind () in
      each ("a caller that gives up, " ^ outcome) ["gave up"; outcome; "ok 0 \"out\""] (fun () ->
        with_runner env file program [Silent "part"; Finishes] @@ fun made ->
        let first = Fiber.first (fun () -> run made program) (fun () ->
          silent_begun made; "gave up") in
        let ends = !(made.ends) in
        first :: ends @ [run made program]) in
    given_up P.Read_only "cancelled";
    given_up P.Effectful "outcome_unknown";
    let program = declare () in
    each "the end of the runner" ["outcome_unknown"; "outcome_unknown"] (fun () ->
      Eio.Switch.run @@ fun sw ->
      let result, ends = with_runner env file program [Silent "part"] (fun made ->
        let result = Fiber.fork_promise ~sw (fun () -> run made program) in
        silent_begun made;
        result, made.ends) in
      Promise.await_exn result :: !ends);
    (* At every moment from the start of the run to its end by the idle limit: the
       cleanup is always confirmed, and nothing is left over. *)
    let before = open_descriptors () in
    let outcomes = List.init 300 (fun n ->
      with_runner env file program [Silent "part"; Finishes] @@ fun made ->
      ignore (Fiber.first (fun () -> run made program) (fun () -> for _ = 1 to n do Fiber.yield () done; "") : string);
      let ends = !(made.ends) in
      made.steps := [Finishes];
      Alcotest.(check string) "then a good run" "ok 0 \"out\"" (run made program);
      String.concat " " ends) in
    strings "no other end" [] (List.filter (fun ends -> not (List.mem ends [""; "cancelled"; "timeout:idle"])) outcomes);
    Alcotest.(check int) "descriptors" before (open_descriptors ())
end

(* {2 The bound of these tests}

   Steps that would hold a test for ever: one that does not listen for a stop, in
   a run whose caller gives up, and one that blocks the domain. Each is played in
   a process of its own, with a bound of two seconds. The caller gives up when the
   step has begun, because a run that is cancelled before its start ends properly.
   The step moves no clock: a move to the idle limit would also end the engine's
   wait for the answer to the stop. *)
let held = ["deaf", (fun begun -> Runs.Deaf begun); "blocks", (fun _ -> Runs.Blocks)]

let hold name directory =
  let bound = Bound.start 2. in
  Bound.run bound ("the case " ^ name) @@ fun () -> Eio_main.run @@ fun env ->
  let begun, begin_ = Promise.create () in
  let step = List.assoc name held begin_ in
  let run () = Runs.one (env :> Eio_unix.Stdenv.base) (Filename.concat directory) (Runs.declare ()) step () in
  prerr_endline (Fiber.first (fun () -> ignore (run () : string list); "it ended")
                   (fun () -> Promise.await begun; "the caller's end ended it"))

let test_bound _env =
  Runs.with_files @@ fun file ->
  let begin_case (name, _) =
    let reader, writer = Unix.pipe ~cloexec:true () in
    let arguments = [| Sys.executable_name; "hold"; name; Filename.dirname (file "guard") |] in
    let pid = Unix.create_process Sys.executable_name arguments Unix.stdin Unix.stdout writer in
    Unix.close writer; name, pid, reader in
  let deadline = Unix.gettimeofday () +. 30. in
  (* If the bound does not work, this test ends them, and the message is missing. *)
  let rec ends pid = match Unix.waitpid [Unix.WNOHANG] pid with
    | 0, _ ->
        if Unix.gettimeofday () > deadline then Unix.kill pid Sys.sigkill;
        Unix.sleepf 0.01; ends pid
    | _, status -> status in
  let end_case (name, pid, reader) =
    let status = ends pid in
    let said = In_channel.input_all (Unix.in_channel_of_descr reader) in
    Unix.close reader; name, status, said in
  List.iter (fun (name, status, said) ->
    Alcotest.(check string) name (Printf.sprintf "%s\nthe case %s: no end within 2 s, killed\n" name name) said;
    Alcotest.(check bool) (name ^ ": killed") true (status = Unix.WSIGNALED Sys.sigkill))
    (List.map end_case (List.map begin_case held))

let tests () =
  let test = case (Bound.start 60.) in
  Alcotest.run "engines"
  ["bound", [test "it ends what nothing else ends" test_bound];
   "outbound", [test "retry and backoff" Outbound.test_retry; test "silence" Outbound.test_silence;
                test "rounded limits" Outbound.test_rounding;
                test "a silent call beside others" Outbound.test_beside; test "a hanging lookup" Outbound.test_lookup;
                test "a cancelled call" Outbound.test_cancelled; test "limiting raises" Outbound.test_limiting];
   "process", [test "silence" Runs.test_silence; test "rounded limits" Runs.test_rounding;
               test "a silent run beside others" Runs.test_beside;
               test "stopped" Runs.test_stopped; test "limiting raises" Runs.test_limiting]]

let () = match Sys.argv with
  | [| _; "hold"; name; directory |] -> hold name directory
  | _ -> tests ()
