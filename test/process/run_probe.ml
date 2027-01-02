(* outbound-02 Task 5: run_probe CONFIG starts Framework_process_testing.with_runner
   as the JSON file CONFIG says, then obeys one JSON command per line of standard
   input and prints one JSON object per line. test_run.py drives it.

     {"id", "run": NAME, "args": [..], "stdin", "stdin_bytes", "scope", "copy",
      "way": "fiber"|"switch"|"domain"}   starts a run in its own fiber
     {"cancel": ID}   cancels that fiber, or fails the switch it runs in
     {"slots": NAME}  the slots held, of the program and of the process
     {"hold": [MS, ..], "after": FILE}  holds the domain, once FILE exists, for
                      each time, and only yields between them; with "timers": N
                      so many other fibers have a timer that falls due in each hold
     {"busy": MS, "after": FILE}  once FILE exists, keeps a timer due for so long,
                      so that Eio never comes to a descriptor
     {"starve": N}    takes every descriptor but N; {"feed": true} gives them back
     {"leak": true}   starts a child that has every pipe of this process
     {"admit": NAME}  what the installation alone says of a run now
     {"look": DIRECTORY}  checks it as the working directory of a start
     {"leave": true}  returns from the callback while runs go on
     {"cancel_owner": true}  cancels the fiber that the runner belongs to

   In CONFIG "starve" does the same during the start, "observer_waits" lets the
   observer wait 50 ms first, "clock" names a file: while it exists the wall
   clock is an hour ahead; "second_look" is what happens when the clock is
   read for the second time, which is the check just before the start: "cancel"
   cancels the run 1, and a number holds the domain for so many milliseconds as
   soon as the engine lets another fiber run.

   Every wait of 0.1 s or less after the start is counted: "slots" tells how
   many there were.

   Each run answers with its id and "ok", "error" or "raised". Records of the
   observer have "ended". After the callback "left" tells how many descriptors
   more than at the beginning are open. *)
module I = Framework_process_internal
module J = Yojson.Basic
module U = Yojson.Basic.Util

external descriptor : int -> Unix.file_descr = "%identity"

(* Observers can run on other domains. Keep each record, its newline and
   the flush together so the reader always receives one object per line. *)
let output_lock = Mutex.create ()
let say fields =
  let line = J.to_string (`Assoc fields) in
  Mutex.protect output_lock (fun () -> print_endline line)
let int name json = U.to_int (U.member name json)
let string name json = U.to_string (U.member name json)
let default value f json = if json = `Null then value else f json

(* A program of so many text arguments. *)
type program =
  | Declared : 'f I.Program.t * ('f -> string list -> I.Program.invocation) -> program

type template =
  | Template : ('f, I.Program.invocation) I.Args.t * ('f -> string list -> I.Program.invocation) -> template

let rec template = function
  | 0 -> Template (I.Args.empty, fun invocation values -> assert (values = []); invocation)
  | n ->
      let Template (rest, apply) = template (n - 1) in
      Template (I.Args.(positional (text Unrestricted_line ~max_bytes:65536) rest), fun f values ->
        match values with value :: values -> apply (f value) values | [] -> assert false)

let declare json =
  let Template (args, apply) = template (int "args" json) in
  let environment = List.map (fun (k, v) -> k, U.to_string v) (U.to_assoc (U.member "environment" json)) in
  match I.Program.declare ~name:(string "name" json) ~args ~environment
          ~accepted_exits:(List.map U.to_int (U.to_list (U.member "exits" json)))
          ~effect_kind:(if U.to_bool (U.member "effectful" json) then I.Program.Effectful else I.Program.Read_only)
          ~limits:{ max_stdin = int "stdin" json; max_stdout = int "stdout" json; max_stderr = int "stderr" json;
                    cpu_seconds = int "cpu" json; file_bytes = 0; open_files = 64; address_space = 1024 * 1024 * 1024 }
          ~timeouts:{ idle_ms = int "idle" json; total_ms = int "total" json } ~max_concurrent:(int "runs" json) () with
  | Ok program -> Declared (program, apply)
  | Error _ -> failwith "declaration"

let environment = function
  | "development" -> Framework_core.Configuration.Development | "test" -> Test | "production" -> Production
  | _ -> failwith "environment"

let hex text = String.concat "" (List.map (fun c -> Printf.sprintf "%02x" (Char.code c)) (List.of_seq (String.to_seq text)))
let shown name text =
  if String.length text <= 8192 then name, `String (hex text)
  else name, `Assoc ["bytes", `Int (String.length text); "sha256", `String (Framework_custody.sha256 text)]

let cleanup = function
  | I.Runner.Tree_clean -> `String "tree_clean" | I.Runner.Group_clean -> `String "group_clean"

let answer = function
  | Ok (r : I.Runner.result) ->
      ["ok", `Assoc ["exit", `Int r.exit_status; shown "stdout" r.stdout; shown "stderr" r.stderr;
                     "ms", `Int r.duration_ms; "cleanup", cleanup r.cleanup]]
  | Error (I.Error.Exit_refused status as error) -> ["error", `String (I.Error.code error); "status", `Int status]
  | Error error -> ["error", `String (I.Error.code error)]

(* Descriptors above the standard ones. *)
let descriptors () =
  let kind fd = match Unix.fstat (descriptor fd) with st -> Some st.st_kind | exception Unix.Unix_error _ -> None in
  List.filter_map (fun fd -> Option.map (fun kind -> fd, kind) (kind fd)) (List.init 253 (fun i -> i + 3))

(* The child ends by itself. *)
let leak () =
  let pipes = List.filter_map (fun (fd, kind) -> if kind = Unix.S_FIFO then Some (descriptor fd) else None) (descriptors ()) in
  List.iter Unix.clear_close_on_exec pipes;
  let null = Unix.openfile "/dev/null" [Unix.O_RDWR; Unix.O_CLOEXEC] 0 in
  let pid = Unix.create_process "/bin/sleep" [| "/bin/sleep"; "9" |] null null null in
  Unix.close null;
  List.iter Unix.set_close_on_exec pipes;
  say ["leaked", `Int pid; "pipes", `Int (List.length pipes)]

exception Stop

(* Every descriptor but [free], as the soft limit allows. *)
let taken = ref []
let starve free =
  let rec take () = match Unix.openfile "/dev/null" [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 with
    | fd -> taken := fd :: !taken; take ()
    | exception Unix.Unix_error ((Unix.EMFILE | Unix.ENFILE), _, _) -> () in
  take ();
  for _ = 1 to free do Unix.close (List.hd !taken); taken := List.tl !taken done
let feed () = List.iter Unix.close !taken; taken := []

let with_clock env now =
  let real = Eio.Stdenv.clock env in
  let module Clock = struct
    type t = unit
    type time = float
    let now () = now (Eio.Time.now real)
    let sleep_until () time = Eio.Time.sleep_until real time
  end in
  Eio_unix.Stdenv.override env ~clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Clock)))

(* Counts the short waits. *)
let with_mono_clock env count =
  let real = Eio.Stdenv.mono_clock env in
  let module Clock = struct
    type t = unit
    type time = Mtime.t
    let now () = Eio.Time.Mono.now real
    let sleep_until () time =
      if Mtime.Span.compare (Mtime.span (Eio.Time.Mono.now real) time) Mtime.Span.(100 * ms) <= 0 then incr count;
      Eio.Time.Mono.sleep_until real time
  end in
  Eio_unix.Stdenv.override env ~mono_clock:(Eio.Resource.T ((), Eio.Time.Pi.clock (module Clock)))

let () =
  let config = J.from_file Sys.argv.(1) in
  let programs = List.map (fun json -> string "name" json, (declare json, declare json))
      (U.to_list (U.member "programs" config)) in
  let packed (_, (Declared (program, _), _)) = I.Program.Program program in
  let registry = match I.Registry.make ~max_concurrent:(int "cap" config) (List.map packed programs) with
    | Ok registry -> registry | Error _ -> failwith "registry" in
  let settings = Result.to_option (Framework_process_startup.settings ~guard:(string "guard" config)
      ~work_directory:(string "work" config) ~program_file:(string "file" config)) in
  Eio_main.run @@ fun real_env ->
  let short_waits = ref 0 in
  let env = with_mono_clock real_env short_waits in
  let clock = Eio.Stdenv.clock env in
  let before = List.length (descriptors ()) in
  let on_end (r : I.Runner.run_end) =
    if U.to_bool (U.member "observer_waits" config) then Eio.Time.sleep clock 0.05;
    say ["ended", `String r.program; "outcome", `String r.outcome;
         "cleanup", (match r.cleanup with Some clean -> cleanup clean | None -> `Null)];
    if U.to_bool (U.member "observer_raises" config) then failwith "observer" in
  let cancels = Hashtbl.create 8 in
  let owner_cancelled, cancel_owner = Eio.Promise.create () in
  let scope json = match json with
    | `Null -> I.Scope.ambient
    | json when U.member "declared" json <> `Null ->
        I.Scope.Privileged.declared (List.map U.to_string (U.to_list (U.member "declared" json)))
    | json -> I.Scope.Privileged.granted ~programs:(List.map U.to_string (U.to_list (U.member "granted" json)))
                ~expires_ms:(Int64.of_float ((Eio.Time.now clock *. 1000.) +. float_of_int (int "ms" json))) in
  let start runs runner json =
    let id = "id", U.member "id" json in
    let registered, copied = List.assoc (string "run" json) programs in
    let Declared (program, apply) = if U.member "copy" json = `Null then registered else copied in
    let stdin = default "" U.to_string (U.member "stdin" json)
                ^ String.make (default 0 U.to_int (U.member "stdin_bytes" json)) 'i' in
    let invocation = apply (I.Program.invoke ~stdin program) (List.map U.to_string (U.to_list (U.member "args" json))) in
    let scope = scope (U.member "scope" json) in
    let cancelled, cancel = Eio.Promise.create () in
    Hashtbl.replace cancels (snd id) cancel;
    let call () = I.Runner.run runner scope invocation in
    Eio.Fiber.fork ~sw:runs @@ fun () ->
    let fields = match match default "fiber" U.to_string (U.member "way" json) with
      | "fiber" ->
          (* [run] itself has to say it. *)
          let result = ref ["raised", `String "nothing"] in
          Eio.Fiber.first
            (fun () -> result := (try answer (call ()) with Eio.Cancel.Cancelled _ -> ["raised", `String "cancelled"]))
            (fun () -> Eio.Promise.await cancelled);
          !result
      | "switch" ->
          (* The switch fails and the fiber of the run is not named. *)
          let result = ref ["raised", `String "nothing"] in
          (try Eio.Switch.run (fun sw ->
             Eio.Fiber.fork ~sw (fun () ->
               (try result := answer (call ()) with Eio.Cancel.Cancelled _ -> result := ["raised", `String "cancelled"]);
               ignore (Eio.Promise.try_resolve cancel () : bool));
             Eio.Promise.await cancelled;
             Eio.Switch.fail sw Stop) with Stop -> ());
          !result
      | "domain" -> Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () -> answer (call ()))
      | _ -> failwith "way" with
      | fields -> fields
      | exception error -> ["raised", `String (Printexc.to_string error)] in
    say (id :: fields) in
  let obey runs runner json =
    if U.member "run" json <> `Null then start runs runner json
    else if U.member "cancel" json <> `Null then
      ignore (Eio.Promise.try_resolve (Hashtbl.find cancels (U.member "cancel" json)) () : bool)
    else if U.member "slots" json <> `Null then
      say ["program", `Int (I.Runner.slots_held runner (string "slots" json));
           "process", `Int (I.Runner.process_slots_held ()); "failures", `Int (I.Runner.observer_failures runner);
           "waits", `Int !short_waits]
    else if U.member "hold" json <> `Null then
      Eio.Fiber.fork ~sw:runs (fun () ->
        let file = string "after" json in
        while not (Sys.file_exists file) do Eio.Time.sleep clock 0.002 done;
        let timers = default 0 U.to_int (U.member "timers" json) in
        List.iter (fun ms ->
            let seconds = float_of_int (U.to_int ms) /. 1000. in
            for i = 1 to timers do
              Eio.Fiber.fork ~sw:runs (fun () ->
                Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) (seconds *. float_of_int i /. float_of_int (timers + 1)))
            done;
            Unix.sleepf seconds; Eio.Fiber.yield ())
          (U.to_list (U.member "hold" json));
        say ["held", `Bool true])
    else if U.member "busy" json <> `Null then
      Eio.Fiber.fork ~sw:runs (fun () ->
        let file = string "after" json and mono = Eio.Stdenv.mono_clock real_env in
        while not (Sys.file_exists file) do Eio.Time.sleep clock 0.002 done;
        let until = Unix.gettimeofday () +. float_of_int (int "busy" json) /. 1000. in
        while Unix.gettimeofday () < until do Eio.Time.Mono.sleep mono 0. done;
        say ["was busy", `Bool true])
    else if U.member "leak" json <> `Null then leak ()
    else if U.member "starve" json <> `Null then (starve (int "starve" json); say ["starved", `Bool true])
    else if U.member "feed" json <> `Null then (feed (); say ["fed", `Bool true])
    else if U.member "admit" json <> `Null then
      say ["admit", `String (match I.Installation.admit (I.Runner.installation runner) (string "admit" json) with
        | Ok _ -> "ok" | Error error -> I.Error.code error | exception _ -> "raised")]
    (* What startup asks of a directory that it has just made. *)
    else if U.member "look" json <> `Null then
      say ["look", `String (match I.Installation.directory (string "look" json) with
        | Some _ -> "accepted" | None -> "refused" | exception _ -> "raised")]
    else if U.member "cancel_owner" json <> `Null then Eio.Promise.resolve cancel_owner ()
    else failwith "command" in
  let looks = ref 0 and open_ = ref false and looked_twice, second_look = Eio.Promise.create () in
  let env = with_clock env (fun now ->
    incr looks;
    if !looks = 2 && !open_ then Eio.Promise.resolve second_look ();
    if !looks = 2 && !open_ && U.member "second_look" config = `String "cancel" then (
      Option.iter (fun cancel -> ignore (Eio.Promise.try_resolve cancel () : bool)) (Hashtbl.find_opt cancels (`Int 1));
      (* Until the cancellation has reached the run. *)
      for _ = 1 to 20 do Eio.Fiber.yield () done);
    match U.member "clock" config with
    | `String file when Sys.file_exists file -> now +. 3600.
    | _ -> now) in
  let start_starved = U.member "starve" config <> `Null in
  if start_starved then starve (int "starve" config);
  Eio.Switch.run (fun runs -> Eio.Fiber.first (fun () -> Eio.Promise.await owner_cancelled) (fun () ->
    Framework_process_testing.with_runner env ~environment:(environment (string "environment" config))
      ~runs_as:(environment (string "runs_as" config)) ~guard_sha256:(string "sha256" config) ~on_end settings registry
      (fun runner states ->
        if start_starved then feed ();
        looks := 0; short_waits := 0; open_ := true;
        (match U.member "second_look" config with
         | `Int ms -> Eio.Fiber.fork ~sw:runs (fun () ->
             Eio.Promise.await looked_twice; Unix.sleepf (float_of_int ms /. 1000.))
         | _ -> ());
        say ["states", Framework_process_startup.state_json states; "backend", `String (Eio.Stdenv.backend_id env)];
        let input = Eio.Buf_read.of_flow ~max_size:(64 * 1024 * 1024) (Eio.Stdenv.stdin env) in
        let rec next () = match Eio.Buf_read.line input with
          | line ->
              let json = J.from_string line in
              if U.member "leave" json = `Null then (obey runs runner json; next ())
          (* Then the callback ends after its runs. *)
          | exception End_of_file ->
              while Eio.Switch.get_error runs = None && I.Runner.running runner > 0 do Eio.Time.sleep clock 0.01 done in
        next ()));
    say ["left", `Int (List.length (descriptors ()) - before)])
