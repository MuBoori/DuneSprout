(* Program declarations, admission, registry and errors (outbound-02 Task 2;
   spec 2.1, 4, N6, N8 and N14). *)
module A = Framework_process_internal.Args
module P = Framework_process_internal.Program
module R = Framework_process_internal.Registry
module E = Framework_process_internal.Error

let kib = 1024
let mib = 1024 * kib
let limits = P.{ max_stdin = 4; max_stdout = mib; max_stderr = 0; cpu_seconds = 1; file_bytes = 0; open_files = 8;
                 address_space = 64 * mib }
let timeouts = P.{ idle_ms = 1000; total_ms = 1000 }
let declare ?(name = "tool") ?argv0 ?environment ?accepted_exits ?(limits = limits) ?(timeouts = timeouts)
    ?(max_concurrent = 1) () =
  P.declare ~name ~args:A.(positional (int ~min:0 ~max:9) empty) ?argv0 ?environment ?accepted_exits
    ~effect_kind:P.Effectful ~limits ~timeouts ~max_concurrent ()
let get = function Ok v -> v | Error _ -> Alcotest.fail "the declaration was refused"

let error_name = function
  | P.Invalid_name -> "name" | P.Invalid_arguments -> "arguments" | P.Invalid_environment -> "environment"
  | P.Invalid_exits -> "exits" | P.Invalid_limits -> "limits" | P.Invalid_timeouts -> "timeouts"
  | P.Invalid_concurrency -> "concurrency"
let outcome = function Ok _ -> "ok" | Error error -> error_name error
let accepted name result = Alcotest.(check string) name "ok" (outcome result)
let refused error name result = Alcotest.(check string) name (error_name error) (outcome result)

let names () =
  List.iter (fun name -> accepted name (declare ~name ())) ["a"; "thumb-2"; String.make 63 'a'];
  List.iter (fun name -> refused P.Invalid_name (String.escaped name) (declare ~name ()))
    [""; "2a"; "-a"; "a-"; "A"; "a_b"; "a.b"; "a b"; "a/b"; "a\000"; "\xC3\xA9"; String.make 64 'a']

let argv0 () =
  accepted "argv0" (declare ~argv0:"tool" ());
  let no argv0 = refused P.Invalid_arguments (Printf.sprintf "%S" argv0) (declare ~argv0 ()) in
  List.iter no [""; "."; ".."; "/"; "a/b"; "/bin/tool"; "a/"; "-"; "-tool"; "a b"; " a"; "a\000"; "a\n"; "a\127"; "\xFF";
                "\xC3\xA9"];
  List.iter (fun argv0 -> accepted argv0 (declare ~argv0 ())) ["a"; "!"; "~"; "a-b"; ".a"; "a:b=c"; "Tool_2.1"];
  (* The names of N14 and Amendment 3, in any case, alone or continued by a digit, [.], [-] or [_]. *)
  let names = String.split_on_char ' ' "sh bash dash zsh ksh mksh fish csh tcsh ash busybox toybox env xargs nohup nice \
    timeout setsid sudo su doas ssh perl python ruby node php lua tclsh awk gawk mawk sed find make git tar rsync \
    nodejs rbash pwsh luajit gmake bsdtar" in
  Alcotest.(check int) "refused names" 44 (List.length names);
  List.iter (fun name ->
    List.iter (fun suffix -> no (name ^ suffix); no (String.uppercase_ascii (name ^ suffix)))
      [""; "3"; "3.12"; "5.36.0"; "-5.2"; "-1.3.4-20200120"; ".1"; "3.13t"; "3.7m"; "3-dbg"; "5.36-aarch64-linux-gnu";
       "-"; "."; "_"; "-x"; ".x"; "_x"; "3x"; "0"; "9"];
    List.iter (fun argv0 -> accepted argv0 (declare ~argv0 ()))
      ["x" ^ name; "x-" ^ name; name ^ "x"; name ^ "+"; name ^ ":1"; name ^ "x-1"]) names;
  let argv p = Result.map (fun (a : P.admitted) -> a.argv) (P.admit ~base_name:"base" (P.invoke p 1)) in
  let same name expected got = Alcotest.(check bool) name true (got = Ok expected) in
  same "declared" ["mine"; "1"] (argv (get (declare ~argv0:"mine" ())));
  same "default" ["base"; "1"] (argv (get (declare ())))

let environment () =
  let entries n = List.init n (fun i -> Printf.sprintf "V%d" i, "x") in
  let sized n = ["A", String.make 8192 'a'; "B", String.make (n - 8192 - 4) 'b'] in
  let ok name environment = accepted name (declare ~environment ()) in
  let no name environment = refused P.Invalid_environment name (declare ~environment ()) in
  Alcotest.(check (list (pair string string))) "none by default" [] (P.declaration (get (declare ()))).environment;
  ok "empty value" ["A", ""]; ok "any plain value" ["PATH", "/a:/b=c d\u{E9}"]; ok "_a9" ["_a9", "x"];
  ok "32 entries" (entries 32); no "33 entries" (entries 33);
  ok "16 KiB" (sized 16_384); no "one over 16 KiB" (sized 16_385);
  ok "LD alone" ["LD", "x"]; ok "inside" ["OLD_PATH", "x"]; ok "DYLD alone" ["DYLD", "x"];
  List.iter (fun name -> no name [name, "x"])
    ["LD_"; "LD_PRELOAD"; "LD_LIBRARY_PATH"; "DYLD_"; "DYLD_INSERT_LIBRARIES"];
  no "a later entry" ["A", "x"; "LD_PRELOAD", "x"];
  List.iter (fun name -> no (Printf.sprintf "name %S" name) [name, "x"]) [""; "A=B"; "A\000"; "9A"; "A B"; "\xC3\xA9"];
  List.iter (fun value -> no (Printf.sprintf "value %S" value) ["A", value]) ["a\000b"; "a\nb"; "\xFF"];
  no "repeated name" ["A", "x"; "A", "y"]

let exits () =
  Alcotest.(check (list int)) "0 by default" [0] (P.declaration (get (declare ()))).accepted_exits;
  List.iter (fun accepted_exits -> accepted "exits" (declare ~accepted_exits ())) [[0]; [0; 1; 255]; [3]];
  List.iter (fun accepted_exits -> refused P.Invalid_exits "exits" (declare ~accepted_exits ()))
    [[]; [-1]; [256]; [0; 256]; [0; 0]]

(* The lowest and highest accepted value of each bound, and one beyond each. *)
let bounds check rows =
  List.iter (fun (name, low, high, set) ->
    List.iter (fun (value, expected) -> check (Printf.sprintf "%s %d" name value) expected (set value))
      [low - 1, false; low, true; high, true; high + 1, false]) rows

let bounded_limits () =
  bounds (fun name expected limits ->
    if expected then accepted name (declare ~limits ()) else refused P.Invalid_limits name (declare ~limits ())) P.[
    "stdin", 0, 16 * mib, (fun max_stdin -> { limits with max_stdin });
    "stdout", 0, 16 * mib, (fun max_stdout -> { limits with max_stdout });
    "stderr", 0, 64 * kib, (fun max_stderr -> { limits with max_stderr });
    "cpu", 1, 300, (fun cpu_seconds -> { limits with cpu_seconds });
    "file", 0, 1024 * mib, (fun file_bytes -> { limits with file_bytes });
    "open files", 8, 256, (fun open_files -> { limits with open_files });
    "address space", 64 * mib, 8192 * mib, (fun address_space -> { limits with address_space }) ]

let whole_mib () =
  let set address_space = declare ~limits:{ limits with address_space } () in
  accepted "65 MiB" (set (65 * mib));
  List.iter (fun count -> refused P.Invalid_limits (Printf.sprintf "%d MiB" count) (set (count * mib))) [0; 63; 8193];
  List.iter (fun bytes -> refused P.Invalid_limits (string_of_int bytes) (set bytes))
    [65 * mib - 1; 65 * mib + 1; 64 * mib + 1; 8192 * mib - 1; 65 * mib + kib]

(* Distinct values, none of them a default, are kept as declared. *)
let kept () =
  let limits = P.{ max_stdin = 1; max_stdout = 2; max_stderr = 3; cpu_seconds = 4; file_bytes = 5; open_files = 9;
                   address_space = 70 * mib } in
  let timeouts = P.{ idle_ms = 60; total_ms = 70 } in
  List.iter (fun effect_kind ->
    let d = P.declaration (get (P.declare ~name:"kept" ~args:A.empty ~argv0:"mine" ~environment:["B", "2"; "A", "1"]
      ~accepted_exits:[3; 1] ~effect_kind ~limits ~timeouts ~max_concurrent:6 ())) in
    let holds name got = Alcotest.(check bool) name true got in
    holds "name" (d.name = "kept"); holds "argv0" (d.argv0 = Some "mine");
    holds "environment" (d.environment = ["B", "2"; "A", "1"]); holds "exits" (d.accepted_exits = [3; 1]);
    holds "effect" (d.effect_kind = effect_kind); holds "limits" (d.limits = limits);
    holds "timeouts" (d.timeouts = timeouts); holds "concurrency" (d.max_concurrent = 6))
    [P.Read_only; P.Effectful]

let bounded_times () =
  bounds (fun name expected timeouts ->
    if expected then accepted name (declare ~timeouts ())
    else refused P.Invalid_timeouts name (declare ~timeouts ())) P.[
    "idle", 50, 600_000, (fun idle_ms -> { timeouts with idle_ms });
    "total", 50, 600_000, (fun total_ms -> { timeouts with total_ms }) ];
  bounds (fun name expected max_concurrent ->
    if expected then accepted name (declare ~max_concurrent ())
    else refused P.Invalid_concurrency name (declare ~max_concurrent ()))
    ["concurrency", 1, 16, Fun.id]

let input () =
  let p = get (declare ()) in
  let admit ?stdin value = match P.admit ~base_name:"tool" (P.invoke ?stdin p value) with
    | Ok { stdin; _ } -> stdin | Error error -> E.code error in
  let check = Alcotest.(check string) in
  check "none" "" (admit 1); check "exact" "a\000\xFFb" (admit ~stdin:"a\000\xFFb" 1);
  check "one over" "input_too_large" (admit ~stdin:"abcde" 1);
  check "refused value" "argument_refused" (admit ~stdin:"abcd" 10);
  check "the values are checked first" "argument_refused" (admit ~stdin:"abcde" 10)

(* {2 Opacity} *)

(* The search of the Task 2 review: the greatest text whose value [build] does
   not order above [owner], which is the secret itself if [compare] reads it. *)
let recover owner build =
  let below text = match compare (build text) owner with exception Invalid_argument _ -> false | c -> c <= 0 in
  let rec grow text =
    let longer = Seq.ints 0 |> Seq.take 256 |> Seq.map (fun i -> text ^ String.make 1 (Char.chr (255 - i))) in
    match Seq.find below longer with Some next when String.length next <= 20 -> grow next | _ -> text in
  grow ""

let opaque name owner build =
  let check = Alcotest.(check bool) in
  Alcotest.(check string) (name ^ ": compare reads nothing") "" (recover owner build);
  let same = List.init 32 (fun _ -> build "secret") in
  let a = List.hd same and b = List.nth same 1 in
  check (name ^ ": equal content is not equal") false (a = b || compare a b = 0);
  check (name ^ ": equal to itself") true (a = a && compare a a = 0);
  check (name ^ ": the hash is not of the content") true
    (List.length (List.sort_uniq Int.compare (List.map Hashtbl.hash same)) > 16);
  Alcotest.check_raises (name ^ ": not serialized") (Invalid_argument "output_value: functional value")
    (fun () -> ignore (Marshal.to_string a []))

let opacity () =
  let program ?environment () = get (P.declare ~name:"tool" ~args:A.(positional (text Word ~max_bytes:20)
      @@ option "--n" (int ~min:0 ~max:9) empty) ?environment ~effect_kind:P.Read_only
      ~limits:{ limits with max_stdin = 20 } ~timeouts ~max_concurrent:1 ()) in
  let invoke ?stdin value = P.invoke ?stdin (program ()) value 1 in
  opaque "input" (invoke ~stdin:"key=s3cr3t/\xFF" "a") (fun stdin -> invoke ~stdin "a");
  opaque "argument" (invoke "s3cr3t") (fun value -> invoke value);
  let environment value = program ~environment:["KEY", value] () in
  (* A text that no declaration accepts cannot be compared. *)
  let or_first build text = match build text with v -> v | exception _ -> build "zzzz" in
  opaque "program" (environment "s3cr3t") (or_first environment);
  let packed value = P.Program (environment value) in
  opaque "packed program" (packed "s3cr3t") (or_first packed);
  let registry value = match R.make [packed value] with Ok r -> r | Error _ -> Alcotest.fail "refused" in
  opaque "registry" (registry "s3cr3t") (or_first registry)

(* An unfinished call is a closure, and hashing one follows what it holds. Whoever
   holds one, and can start the same call, tries every short secret (Amendment 3). *)
let unfinished () =
  let guessed owner build = List.find_opt (fun guess ->
      Hashtbl.hash_param 256 256 (build guess) = Hashtbl.hash_param 256 256 owner) (List.init 1000 string_of_int) in
  let safe name build =
    Alcotest.(check (option string)) (name ^ ": not guessed from the hash") None (guessed (build "471") build);
    Alcotest.(check bool) (name ^ ": not compared") true
      (match compare (build "1") (build "2") with _ -> false | exception Invalid_argument _ -> true) in
  let p = get (P.declare ~name:"tool" ~args:A.(option "--pin" (text Word ~max_bytes:20) @@ literal "x"
      @@ option_pair "-p" (text Word ~max_bytes:20) @@ flag "-q" @@ flag "--all" @@ terminator
      @@ positional (text Word ~max_bytes:20) @@ positional (int ~min:0 ~max:9) empty) ~effect_kind:P.Read_only
      ~limits:{ limits with max_stdin = 20 } ~timeouts ~max_concurrent:1 ()) in
  safe "input" (fun stdin -> P.invoke ~stdin p);
  safe "input and a value" (fun stdin -> P.invoke ~stdin p "a");
  safe "option" (P.invoke p);
  let second = P.invoke p "a" in
  safe "option pair" second;
  let quiet = second "b" in
  let flag = quiet true in
  safe "positional" (flag true);
  let shown call = Hashtbl.hash_param 256 256 call in
  List.iter (fun value ->
    Alcotest.(check bool) "flag: not told by the call before it" false (shown (quiet value) = shown (quiet value));
    Alcotest.(check bool) "flag and terminator" false (shown (flag value) = shown (flag value)))
    [true; false];
  (* The input alone, before the program. *)
  let alone stdin : (string -> string -> bool -> bool -> string -> int -> P.invocation) P.t -> _ = P.invoke ~stdin in
  safe "input without a program" alone;
  match P.admit ~base_name:"tool" (alone "in" p "1" "2" true true "3" 4) with
  | Ok { argv; stdin } ->
      Alcotest.(check (list string)) "the values are kept" ["tool"; "--pin=1"; "x"; "-p"; "2"; "-q"; "--all"; "--"; "3"; "4"] argv;
      Alcotest.(check string) "the input is kept" "in" stdin
  | Error _ -> Alcotest.fail "refused"

(* {2 Registry} *)

let registry_error = function
  | R.Empty -> "empty" | R.Too_many -> "too many" | R.Duplicate_name -> "duplicate"
  | R.Invalid_concurrency -> "concurrency" | R.Output_too_large -> "output"
let made ?max_concurrent programs = match R.make ?max_concurrent (List.map (fun p -> P.Program p) programs) with
  | Ok _ -> "ok" | Error error -> registry_error error
let check = Alcotest.(check string)
let quiet i = get (declare ~name:(Printf.sprintf "p%d" i) ~limits:{ limits with max_stdout = 0 } ())

let registry () =
  check "empty" "empty" (made []);
  check "64" "ok" (made (List.init 64 quiet)); check "65" "too many" (made (List.init 65 quiet));
  check "same name" "duplicate" (made [quiet 1; quiet 2; quiet 1]);
  let p = quiet 1 in
  check "the same declaration twice" "duplicate" (made [p; p]);
  bounds (fun name expected max_concurrent ->
    check name (if expected then "ok" else "concurrency") (made ~max_concurrent [p])) ["cap", 1, 64, Fun.id];
  match R.make [P.Program (quiet 2); P.Program (quiet 1)] with
  | Error _ -> Alcotest.fail "refused"
  | Ok registry ->
      Alcotest.(check int) "default cap" 16 (R.max_concurrent registry);
      Alcotest.(check (list string)) "name order" ["p1"; "p2"]
        (List.map (fun (P.Program p) -> (P.declaration p).name) (R.programs registry))

let output_sum () =
  let p ?(stderr = 0) name max_concurrent stdout =
    get (declare ~name ~max_concurrent ~limits:{ limits with max_stdout = stdout; max_stderr = stderr } ()) in
  let full = p "full" 16 (16 * mib) in
  check "256 MiB" "ok" (made [full]);
  check "standard error counts" "output" (made [p ~stderr:1 "full" 16 (16 * mib)]);
  check "runs beyond the cap do not count" "ok" (made [full; p "more" 16 (16 * mib)]);
  check "a larger cap" "output" (made ~max_concurrent:17 [full; p "one" 1 1]);
  check "a larger cap, exact" "ok" (made ~max_concurrent:17 [full; p "one" 1 0]);
  (* The largest runs count, whatever the order of the names. *)
  let half n = p n 16 (8 * mib) in
  check "largest first" "ok" (made ~max_concurrent:24 [p "z" 8 (16 * mib); half "a"]);
  check "largest first, one over" "output"
    (made ~max_concurrent:24 [p "z" 8 (16 * mib); p "y" 1 (8 * mib + 1); half "a"]);
  check "per-program cap" "ok" (made ~max_concurrent:64 [p "z" 15 (16 * mib); p "a" 1 (16 * mib)])

let identity () =
  let declared = get (declare ()) and rebuilt = get (declare ()) in
  match R.make [P.Program declared] with
  | Error _ -> Alcotest.fail "refused"
  | Ok registry ->
      let registered p = R.registered registry (P.invoked (P.invoke p 1)) in
      Alcotest.(check bool) "registered" true (registered declared);
      Alcotest.(check bool) "equal, built again" true (P.declaration declared = P.declaration rebuilt);
      Alcotest.(check bool) "not registered" false (registered rebuilt);
      let template = get (P.declare ~name:"tool" ~args:A.(literal (String.concat "" ["--"; "x"]) empty)
        ~effect_kind:P.Effectful ~limits ~timeouts ~max_concurrent:1 ()) in
      Alcotest.(check bool) "another template of the same name" false
        (R.registered registry (P.invoked (P.invoke template)));
      List.iter (fun (P.Program p) ->
        Alcotest.(check bool) "listed" true (P.declaration p == P.declaration declared)) (R.programs registry)

let codes () =
  let reasons = E.[Not_configured, "not_configured"; Program_file_invalid, "program_file_invalid";
    Path_refused, "path_refused"; Not_native, "not_native"; Name_refused, "name_refused";
    Digest_mismatch, "digest_mismatch"; Guard_refused, "guard_refused";
    Containment_unavailable, "containment_unavailable"; Changed, "changed";
    Cleanup_unconfirmed, "cleanup_unconfirmed"] in
  List.iter (fun (reason, label) ->
    check label label (E.disabled_label reason);
    check label ("program_disabled:" ^ label) (E.code (E.Program_disabled reason))) reasons;
  let errors = E.[Program_unknown, "program_unknown"; Overloaded, "overloaded"; Argument_refused, "argument_refused";
    Input_too_large, "input_too_large"; Grant_required, "grant_required"; Grant_refused, "grant_refused";
    Guard_broken, "guard_broken"; Start_failed, "start_failed"; Exit_refused 7, "exit_refused"; Signaled, "signaled";
    Timeout Idle, "timeout:idle"; Timeout Total, "timeout:total"; Output_too_large, "output_too_large";
    Left_children, "left_children"; Outcome_unknown, "outcome_unknown"; Cleanup_unconfirmed, "cleanup_unconfirmed"] in
  List.iter (fun (error, code) -> check code code (E.code error)) errors

(* outbound-03 Task 1: the description of an admitted invocation. *)
let recorded () =
  let program = get (P.declare ~name:"tool" ~args:A.(literal "-v" @@ positional (text Word ~max_bytes:20) empty)
                       ~effect_kind:P.Effectful ~limits ~timeouts ~max_concurrent:1 ()) in
  let admitted stdin = match P.admit ~base_name:"placeholder" (P.invoke ~stdin program "argum3nt") with
    | Ok admitted -> admitted | Error _ -> Alcotest.fail "admission" in
  let described = P.recorded (admitted "inp") in
  Alcotest.(check (list string)) "the arguments after the first word" ["-v"; "argum3nt"] (P.Recorded.arguments described);
  Alcotest.(check string) "the input" "inp" (P.Recorded.input described);
  (* A structural dump stops at an object. *)
  Alcotest.(check int) "opaque" Obj.object_tag (Obj.tag (Obj.repr described));
  Alcotest.(check bool) "equal content is not equal" false (P.recorded (admitted "inp") = described)

let () =
  let case name run = Alcotest.test_case name `Quick run in
  Alcotest.run "process programs" [
    "declaration", [case "names" names; case "argv[0]" argv0; case "environment" environment; case "exits" exits;
                    case "limits" bounded_limits; case "whole MiB" whole_mib;
                    case "values kept" kept; case "timeouts and concurrency" bounded_times];
    "admission", [case "input" input; case "recorded" recorded];
    "opacity", [case "invocations, programs and registries" opacity; case "unfinished calls" unfinished];
    "registry", [case "programs" registry; case "output sum" output_sum; case "identity" identity];
    "errors", [case "codes" codes] ]
