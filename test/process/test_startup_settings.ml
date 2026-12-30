(* outbound-02 Task 4: what startup decides without starting a process. *)
module S = Framework_process_startup
module I = Framework_process_internal
module E = I.Error
module N = I.Installation
module Configuration = Framework_core.Configuration

let system = match Sys.argv with [|_; "--system"; name|] -> name | _ -> exit 2

let settings () =
  let s ?(guard = "/opt/fw/guard") ?(work_directory = "/var/fw/work") ?(program_file = "/etc/fw/programs.txt") () =
    Result.is_ok (S.settings ~guard ~work_directory ~program_file) in
  Alcotest.(check bool) "canonical absolute paths" true (s ());
  List.iter (fun path ->
    Alcotest.(check bool) ("guard " ^ path) false (s ~guard:path ());
    Alcotest.(check bool) ("work directory " ^ path) false (s ~work_directory:path ());
    Alcotest.(check bool) ("program file " ^ path) false (s ~program_file:path ()))
    [""; "x"; "./x"; "/a//x"; "/a/../x"; "/a/"; "/a b"; "/a\nx"]

let names = ["FRAMEWORK_PROCESS_GUARD", "/opt/fw/guard"; "FRAMEWORK_PROCESS_WORK_DIRECTORY", "/var/fw/work";
             "FRAMEWORK_PROCESS_PROGRAM_FILE", "/etc/fw/programs.txt"]

let environment () =
  let kind table = match S.settings_of_environment ~read:(fun name -> List.assoc_opt name table) with
    | Ok None -> "none" | Ok (Some _) -> "some" | Error S.Invalid_settings -> "invalid" in
  let check = Alcotest.(check string) in
  check "none" "none" (kind []);
  check "all" "some" (kind names);
  List.iter (fun (name, value) ->
    let rest = List.remove_assoc name names in
    check ("without " ^ name) "invalid" (kind rest);
    check ("only " ^ name) "invalid" (kind [name, value]);
    check ("relative " ^ name) "invalid" (kind ((name, "x") :: rest));
    check ("empty " ^ name) "invalid" (kind ((name, "") :: rest))) names;
  (* Each value goes to its own setting. *)
  let given name = Result.get_ok (S.settings_of_environment ~read:(fun n -> List.assoc_opt n name)) in
  Alcotest.(check bool) "in their places" true
    (given names = Some (Result.get_ok (S.settings ~guard:"/opt/fw/guard" ~work_directory:"/var/fw/work"
                                          ~program_file:"/etc/fw/programs.txt")))

let header = "framework.process.programs.v1\n"
let digest = String.concat "" (List.init 4 (fun _ -> "0123456789abcdef"))
let programs () =
  let parse text = S.parse_programs (header ^ text) in
  let line ?(name = "a") ?(path = "/x") ?(digest = digest) () =
    Printf.sprintf "program=%s path=%s sha256=%s\n" name path digest in
  Alcotest.(check bool) "two" true
    (parse (line () ^ line ~name:"b" ~path:"/usr/bin/y" ()) = Some ["a", "/x", digest; "b", "/usr/bin/y", digest]);
  Alcotest.(check bool) "none" true (parse "" = Some []);
  Alcotest.(check bool) "another header" true (S.parse_programs ("framework.process.programs.v2\n" ^ line ()) = None);
  let many n = String.concat "" (List.init n (fun i -> line ~name:(Printf.sprintf "p%02d" i) ())) in
  Alcotest.(check bool) "64 lines" true (Option.is_some (parse (many 64)));
  Alcotest.(check bool) "65 lines" true (parse (many 65) = None);
  let letter c = String.make 63 '0' ^ String.make 1 c in
  List.iter (fun c -> Alcotest.(check bool) (String.make 1 c) true (Option.is_some (parse (line ~digest:(letter c) ()))))
    ['0'; '9'; 'a'; 'f'];
  List.iter (fun text -> Alcotest.(check bool) (String.escaped text) true (parse text = None))
    ([line () ^ line (); line ~name:"b" () ^ line (); line ~name:"" (); line () ^ "\n"; "# note\n"; line () ^ "# note\n";
      "# program=a path=/x sha256=" ^ digest ^ "\n"; Printf.sprintf "program=a sha256=%s path=/x\n" digest;
      "program=a path=/x\n"; String.trim (line ())]
     @ List.map (fun path -> line ~path ()) [""; "x"; "/a/../x"; "/a//x"; "/x/"; "-"]
     @ List.map (fun digest -> line ~digest ())
         [""; String.sub digest 0 63; digest ^ "0"; String.uppercase_ascii digest; letter 'g'; letter '/'; letter ':';
          letter '`'; "sha256:" ^ digest])

(* exit statuses of guard.c *)
let judged () =
  let answer = function Ok N.Tree -> "tree" | Ok N.Group -> "group" | Error reason -> E.disabled_label reason in
  let check name expected environment probe = Alcotest.(check string) name expected (answer (S.judge environment probe)) in
  let clean, other, contained, production = match system with
    | "macosx" -> "group_clean", "tree_clean", "group", "containment_unavailable"
    | _ -> "tree_clean", "group_clean", "tree", "tree" in
  let line word = "v1 probe " ^ word ^ "\n" in
  List.iter (fun (environment, expected) ->
    let check name expected = check name expected environment in
    check "clean" expected (S.Exited (0, line clean));
    check "the other system's line" "guard_refused" (S.Exited (0, line other));
    check "cannot contain" "containment_unavailable" (S.Exited (13, line "refused"));
    check "cannot contain, no line" "containment_unavailable" (S.Exited (13, ""));
    check "tree not proved ended" "containment_unavailable" (S.Exited (20, line "refused"));
    List.iter (fun status -> check (Printf.sprintf "clean line, status %d" status) "guard_refused"
                  (S.Exited (status, line clean))) [1; 10; 11; 12; 14; 19; 127];
    List.iter (fun text -> check (String.escaped text) "guard_refused" (S.Exited (0, text)))
      [""; line "refused"; "v1 probe " ^ clean; line clean ^ line clean; "R" ^ line clean; " " ^ line clean;
       "v2 probe " ^ clean ^ "\n"; line (clean ^ " ")];
    check "failed" "guard_refused" S.Failed;
    check "late" "guard_refused" S.Late)
    Configuration.[Development, contained; Test, contained; Production, production]

let root () =
  List.iter (fun (name, environment, euid, expected) ->
    Alcotest.(check bool) name expected (S.refuses_user environment euid))
    Configuration.["root in production", Production, 0, true; "a user in production", Production, 501, false;
                   "root in development", Development, 0, false; "root in test", Test, 0, false]

let json () =
  let state name state = S.{ name; state } in
  Alcotest.(check string) "states"
    "[{\"name\":\"a\",\"cleanup\":\"tree_clean\",\"address_space_limit\":true},\
      {\"name\":\"b\",\"cleanup\":\"group_clean\",\"address_space_limit\":false},\
      {\"name\":\"c\",\"disabled\":\"digest_mismatch\"}]"
    (Yojson.Basic.to_string (S.state_json [state "a" (Ok N.Tree); state "b" (Ok N.Group);
                                           state "c" (Error E.Digest_mismatch)]))

let refused () =
  let t = N.refused E.Not_configured ["a"; "b"] in
  let label name = match N.admit t name with Ok _ -> "ready"
    | Error (E.Program_disabled reason) -> E.disabled_label reason | Error error -> E.code error in
  let check = Alcotest.(check string) in
  check "refused" "not_configured" (label "a");
  N.disable t "a" E.Changed;
  check "the first reason stays" "not_configured" (label "a");
  check "an unknown program" "not_configured" (label "c");
  N.disable t "c" E.Changed;
  Alcotest.(check bool) "nothing is contained" true (N.containment t = None);
  N.close t;
  Alcotest.(check bool) "states" true (N.states t = ["a", Some E.Not_configured; "b", Some E.Not_configured])

(* The descriptors are closed while the working directory is still there. *)
let closed () =
  let work = Filename.temp_dir "fw-process-installation-" "" and guard = Filename.temp_file "fw-process-guard-" "" in
  Fun.protect ~finally:(fun () -> Unix.rmdir work; Unix.unlink guard) @@ fun () ->
  Unix.chmod work 0o500;
  Alcotest.(check bool) "a guard's copy that is not executable" true (N.guard guard = None);
  Unix.chmod guard 0o500;
  let path = Sys.executable_name in
  let program () =
    let fd = Unix.openfile path [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
    fd, N.program ~path ~descriptor:fd (Unix.fstat fd) in
  let (first, a), (_, b) = program (), program () in
  let t = N.make ~guard:(Option.get (N.guard guard)) (Option.get (N.directory work)) N.Tree
      ["a", Ok a; "b", Ok b; "c", Error E.Not_native] in
  let label name = match N.admit t name with Ok _ -> "ready"
    | Error (E.Program_disabled reason) -> E.disabled_label reason | Error error -> E.code error in
  let check = Alcotest.(check (list string)) in
  check "before" ["ready"; "ready"; "not_native"] (List.map label ["a"; "b"; "c"]);
  Alcotest.(check bool) "states" true (N.states t = ["a", None; "b", None; "c", Some E.Not_native]);
  N.close t;
  check "after" ["guard_refused"; "guard_refused"; "not_native"] (List.map label ["a"; "b"; "c"]);
  Alcotest.(check bool) "closed" true (match Unix.fstat first with
    | _ -> false | exception Unix.Unix_error (Unix.EBADF, _, _) -> true)

let () =
  let case name run = Alcotest.test_case name `Quick run in
  Alcotest.run ~argv:[|"startup"|] "process startup settings" [
    "startup", [case "settings" settings; case "environment" environment; case "program file" programs;
                case "probe" judged; case "root" root; case "state report" json; case "no installation" refused;
                case "after the end" closed] ]
