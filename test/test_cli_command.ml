open Cmdliner
open Demo_cli.Cli_command

let checked = function
  | Ok value -> value
  | Error Invalid_command_registry -> Alcotest.fail "expected a valid command registry"

let reject label = function
  | Error Invalid_command_registry -> ()
  | Ok _ -> Alcotest.failf "%s was accepted" label

let ordinary name =
  make ~name ~doc:"Ordinary command." ~effect_kind:Offline_read ~json_output:false
    ~variant:No_variant (lift (Term.const 19))

let registry ?(name = "fixture-app") ?(version = "1.2+test") descriptors =
  group ~name ~version descriptors

let invoke cmd args =
  let help = Buffer.create 128 and err = Buffer.create 128 in
  let help_fmt = Format.formatter_of_buffer help and err_fmt = Format.formatter_of_buffer err in
  let argv = Array.of_list (Cmd.name cmd :: args) in
  let result = Cmd.eval' ~argv ~help:help_fmt ~err:err_fmt ~catch:false cmd in
  Format.pp_print_flush help_fmt ();
  Format.pp_print_flush err_fmt ();
  result, Buffer.contents help, Buffer.contents err

let check_output label status stdout stderr (result, help, err) =
  Alcotest.(check int) (label ^ " exit") status result;
  Alcotest.(check string) (label ^ " stdout") stdout help;
  Alcotest.(check string) (label ^ " stderr") stderr err

let contains needle haystack =
  let width = String.length needle in
  let rec scan offset =
    offset + width <= String.length haystack
    && (String.sub haystack offset width = needle || scan (offset + 1))
  in
  scan 0

let test_selection () =
  let inspected = ref None and ordinary_calls = ref 0 in
  let inspect context =
    let metadata = List.map (fun (m : metadata) ->
      m.name, m.effect_kind, m.json_output, m.variant) (commands context) in
    inspected := Some (application context, metadata);
    17
  in
  let show = make ~name:"show" ~doc:"Show command metadata." ~effect_kind:Offline_read
      ~json_output:true ~variant:No_variant (Term.const inspect) |> checked in
  let run () = incr ordinary_calls; 23 in
  let apply = make ~name:"apply" ~doc:"Apply a fixture operation." ~effect_kind:Database_write
      ~json_output:false ~variant:Pretend_database_read
      Term.(lift (const run $ const ())) |> checked in
  let cmd = registry [show; apply] |> checked in
  Alcotest.(check int) "constructing the group leaves the ordinary term untouched" 0 !ordinary_calls;
  Alcotest.(check bool) "constructing the group leaves the inspector untouched" true (!inspected = None);
  List.iter (fun args ->
    let status, help, err = invoke cmd args in
    Alcotest.(check int) "help exit" 0 status;
    Alcotest.(check bool) "plain help" true (contains "SYNOPSIS" help);
    Alcotest.(check string) "help stderr" "" err)
    [["--help=plain"]; ["apply"; "--help=plain"]; ["show"; "--help=plain"]];
  Alcotest.(check int) "help leaves the ordinary term untouched" 0 !ordinary_calls;
  Alcotest.(check bool) "help leaves the inspector untouched" true (!inspected = None);
  check_output "metadata selection" 17 "" "" (invoke cmd ["show"]);
  Alcotest.(check int) "inspection leaves the ordinary term untouched" 0 !ordinary_calls;
  let expected =
    Some (("fixture-app", "1.2+test"),
          [("apply", Database_write, false, Pretend_database_read);
           ("show", Offline_read, true, No_variant)])
  in
  Alcotest.(check bool) "sorted metadata includes the inspector itself" true (!inspected = expected);
  inspected := None;
  check_output "ordinary selection" 23 "" "" (invoke cmd ["apply"]);
  Alcotest.(check int) "selected ordinary term runs once" 1 !ordinary_calls;
  Alcotest.(check bool) "ordinary selection leaves the inspector untouched" true (!inspected = None)

let test_rename () =
  let names = ref [] in
  let show context =
    names := List.map (fun (m : metadata) -> m.name) (commands context);
    17
  in
  let inspector =
    make ~name:"show" ~doc:"Show command metadata." ~effect_kind:Offline_read
      ~json_output:true ~variant:No_variant (Term.const show) |> checked in
  let fixture name = registry [inspector; checked (ordinary name)] |> checked in
  let verify name cmd =
    check_output "selected renamed term" 19 "" "" (invoke cmd [name]);
    check_output "selected metadata term" 17 "" "" (invoke cmd ["show"]);
    Alcotest.(check (list string)) "the registered name is the metadata name" [name; "show"] !names
  in
  verify "probe" (fixture "probe");
  let renamed = fixture "reveal" in
  verify "reveal" renamed;
  let code, stdout, stderr = invoke renamed ["probe"] in
  Alcotest.(check int) "unknown command exit" Cmd.Exit.cli_error code;
  Alcotest.(check string) "unknown command stdout" "" stdout;
  Alcotest.(check bool) "Cmdliner reports the unknown former name" true
    (contains "unknown command 'probe'" stderr)

let name_cases =
  [ "empty", "", "a";
    "overlong", String.make 65 'a', String.make 64 'a';
    "uppercase initial", "A", "a";
    "numeric initial", "0", "a";
    "underscore initial", "_", "a";
    "leading hyphen", "-a", "a";
    "leading colon", ":a", "a";
    "trailing hyphen", "a-", "a-b";
    "trailing colon", "a:", "a:b";
    "empty segment", "a-:b", "a-b";
    "uppercase segment initial", "a-B", "a-b";
    "numeric segment initial", "a:0", "a:b";
    "underscore segment initial", "a:_", "a:b";
    "dot", "a.b", "a_b";
    "space", "a b", "a_b";
    "NUL", "a\000b", "a0b";
    "non-ASCII", "a\195\169", "a_b";
    "trailing newline", "a-b\n", "a-b" ]

let test_names () =
  let base = checked (ordinary "a") in
  List.iter (fun (label, invalid, valid) ->
    reject (label ^ " command name") (ordinary invalid);
    let command = registry [checked (ordinary valid)] |> checked in
    check_output (label ^ " lawful command name") 19 "" "" (invoke command [valid]);
    reject (label ^ " application name") (registry ~name:invalid [base]);
    let command = registry ~name:valid [base] |> checked in
    Alcotest.(check string) "lawful application name" valid (Cmd.name command);
    check_output (label ^ " lawful application name") 19 "" "" (invoke command ["a"]))
    name_cases;
  let name = "a9_b-c0:d_e-ff" in
  let syntax = registry ~name [checked (ordinary name)] |> checked in
  check_output "mixed legal segments" 19 "" "" (invoke syntax [name])

let test_versions () =
  let entries = [checked (ordinary "a")] in
  let versions =
    [ "empty", "", "A";
      "overlong", String.make 65 '1', String.make 64 '1';
      "space", "v 1", "v_1";
      "separator", "v:1", "v-1";
      "non-ASCII", "v\195\169", "v.1";
      "NUL", "v\0001", "v+1";
      "trailing newline", "Az09.+_-\n", "Az09.+_-" ] in
  List.iter (fun (label, invalid, valid) ->
    reject (label ^ " version") (registry ~version:invalid entries);
    let cmd = registry ~version:valid entries |> checked in
    check_output (label ^ " lawful version") 0 (valid ^ "\n") "" (invoke cmd ["--version"]))
    versions

let test_group () =
  let descriptor name = checked (ordinary name) in
  let first = descriptor "one" in
  reject "empty group" (registry []);
  let singleton = registry [first] |> checked in
  check_output "one command" 19 "" "" (invoke singleton ["one"]);
  let full = List.init 128 (fun n -> descriptor (Printf.sprintf "row%03d" n)) in
  let max = registry full |> checked in
  check_output "command 128" 19 "" "" (invoke max ["row127"]);
  reject "129 commands" (registry (descriptor "row128" :: full));
  reject "duplicate name" (registry [first; descriptor "one"]);
  let distinct = registry [first; descriptor "two"] |> checked in
  check_output "two distinct commands" 19 "" "" (invoke distinct ["two"])

let test_variant () =
  let command default_effect variant =
    make ~name:"operation" ~doc:"Fixture operation." ~effect_kind:default_effect ~json_output:true
      ~variant (lift (Term.const 19))
  in
  List.iter (fun default_effect ->
    reject "pretend without a write default" (command default_effect Pretend_database_read);
    let cmd = registry [checked (command default_effect No_variant)] |> checked in
    check_output "other default without pretend" 19 "" "" (invoke cmd ["operation"]))
    [Offline_read; Database_read; Workspace_write; Listener];
  (* An external effect comes only from [make_external] and [make_external_process]. *)
  List.iter (fun variant -> reject "an external effect from make" (command External_effect variant))
    [No_variant; Pretend_database_read];
  let cmd = registry [checked (command Database_write Pretend_database_read)] |> checked in
  check_output "pretend with a write default" 19 "" "" (invoke cmd ["operation"])

let test_row_locks () =
  let make_locked locking effect_kind =
    make ~name:"read" ~doc:"Read under locks." ~locking
      ~effect_kind ~json_output:true ~variant:No_variant (lift (Term.const 19)) in
  List.iter (fun locking ->
    ignore (checked (make_locked locking Database_read));
    List.iter (fun kind -> reject "invalid lock declaration" (make_locked locking kind))
      [Offline_read; Database_write; Workspace_write; Listener; External_effect]) [Submission_observation; Event_observation]

let fixture_flags = flags ~force:"Fixture force." ~pretend:"Fixture pretend."

let test_write_gate () =
  let calls = ref [] in
  let gate _context ~name ~json admission run =
    calls := (name, json, admission) :: !calls; run () + 1 in
  let parsed = ref 0 in
  let write = make_write ~name:"write" ~doc:"Gated write." ~flags:fixture_flags
      ~json:Arg.(value & flag & info ["json"]) ~scope:Previewed
      Term.(const (fun () -> incr parsed; fun ~force:_ ~pretend:_ -> 40) $ const ()) |> checked in
  let lifted = make ~name:"lifted" ~doc:"Lifted write." ~effect_kind:Database_write ~json_output:true
      ~variant:No_variant (lift (Term.const 19)) |> checked in
  reject "ungated write with a gate" (group ~gate ~name:"fixture-app" ~version:"1" [write; lifted]);
  ignore (group ~name:"fixture-app" ~version:"1" [write; lifted] |> checked);
  let cmd = group ~gate ~name:"fixture-app" ~version:"1" [write; checked (make ~name:"offline" ~doc:"Offline."
      ~effect_kind:Offline_read ~json_output:false ~variant:No_variant (lift (Term.const 19)))] |> checked in
  check_output "gate runs the thunk" 41 "" "" (invoke cmd ["write"; "--json"; "--pretend"]);
  Alcotest.(check bool) "gate saw the parsed read-class invocation" true (!calls = ["write", true, Read]);
  Alcotest.(check int) "parsed once" 1 !parsed;
  let result, _, _ = invoke cmd ["write"; "--unknown"] in
  Alcotest.(check int) "parser error" 124 result;
  Alcotest.(check int) "gate not reached on a parser error" 1 (List.length !calls)

(* audit:install is the one write that the gate never audits: its scope is
   fixed and it receives the group's application identity. *)
let test_audit_install () =
  let calls = ref [] in
  let gate _context ~name ~json admission run =
    calls := (name, json, admission) :: !calls; run () in
  let seen = ref None in
  let install = make_audit_install ~doc:"Install." ~json:Arg.(value & flag & info ["json"])
      Term.(const (fun application -> seen := Some application; 7)) |> checked in
  let cmd = group ~gate ~name:"fixture-app" ~version:"1" [install] |> checked in
  check_output "install runs through the gate unaudited" 7 "" "" (invoke cmd ["audit:install"; "--json"]);
  Alcotest.(check bool) "unaudited scope" true (!calls = ["audit:install", true, Run None]);
  Alcotest.(check bool) "application identity" true (!seen = Some ("fixture-app", "1"))

(* The registry decides the scope from its own --force and --pretend and
   FRAMEWORK_ENV, and the body receives the same parsed values. A local-only
   write adds no flag and is refused in production before the body. *)
let test_selectors () =
  let calls = ref [] and bodies = ref [] in
  let gate _context ~name ~json:_ admission run =
    calls := (name, admission) :: !calls;
    match admission with Run _ | Read -> run () | Refuse_production _ -> 3 | Invalid_environment -> 2 in
  let write name scope = make_write ~name ~doc:"Gated write." ~flags:fixture_flags
      ~json:Arg.(value & flag & info ["json"]) ~scope
      Term.(const (fun ~force ~pretend -> bodies := (name, force, pretend) :: !bodies; 0)) |> checked in
  let declared = ref [] in
  let inspect = make ~name:"inspect" ~doc:"Inspect." ~effect_kind:Offline_read ~json_output:false ~variant:No_variant
      Term.(const (fun context -> declared := List.map (fun m -> m.name, m.variant) (commands context); 0))
    |> checked in
  let descriptors = [inspect; write "forced" Forced; write "previewed" Previewed; write "local" (Local_only "Local only.");
                     write "migration" Migration; write "migration-previewed" Migration_previewed] in
  let cmd = group ~gate ~name:"fixture-app" ~version:"1" descriptors |> checked in
  check_output "inspect" 0 "" "" (invoke cmd ["inspect"]);
  Alcotest.(check bool) "previewed selectors declare the --pretend variant" true
    (!declared = ["forced", No_variant; "inspect", No_variant; "local", No_variant; "migration", No_variant;
                  "migration-previewed", Pretend_database_read; "previewed", Pretend_database_read]);
  let case ?(environment = "production") args admission body =
    calls := []; bodies := [];
    Unix.putenv "FRAMEWORK_ENV" environment;
    let result, _, _ = invoke cmd args in
    let name = List.hd args in
    Alcotest.(check bool) (String.concat " " (environment :: args) ^ " admission") true
      (!calls = [name, admission]);
    Alcotest.(check bool) (String.concat " " (environment :: args) ^ " body") true
      (!bodies = Option.to_list (Option.map (fun (force, pretend) -> name, force, pretend) body));
    result in
  ignore (case ["forced"] (Run None) (Some (false, false)));
  ignore (case ["forced"; "--force"] (Run (Some Framework_audit.Production)) (Some (true, false)));
  ignore (case ~environment:"test" ["forced"] (Run (Some Framework_audit.Test)) (Some (false, false)));
  ignore (case ["previewed"; "--pretend"; "--force"] Read (Some (true, true)));
  ignore (case ["previewed"; "--force"] (Run (Some Framework_audit.Production)) (Some (true, false)));
  ignore (case ~environment:"development" ["previewed"] (Run (Some Framework_audit.Development)) (Some (false, false)));
  ignore (case ["migration"; "--force"] (Run (Some Framework_audit.Production)) (Some (true, false)));
  ignore (case ["migration-previewed"; "--pretend"] Read (Some (false, true)));
  ignore (case ~environment:"test" ["previewed"; "--pretend"] Read (Some (false, true)));
  Alcotest.(check int) "local refused in production" 3
    (case ["local"] (Refuse_production "Local only.") None);
  ignore (case ~environment:"test" ["local"] (Run (Some Framework_audit.Test)) (Some (false, false)));
  Alcotest.(check int) "local refused under an invalid environment" 2
    (case ~environment:"staging" ["local"] Invalid_environment None);
  Alcotest.(check int) "local refused under an empty environment" 2
    (case ~environment:"" ["local"] Invalid_environment None);
  Unix.putenv "FRAMEWORK_ENV" "production";
  calls := [];
  List.iter (fun args ->
    let result, _, _ = invoke cmd args in
    Alcotest.(check int) (String.concat " " args ^ " is a usage error") 124 result)
    [["local"; "--force"]; ["local"; "--pretend"]; ["forced"; "--pretend"]; ["migration"; "--pretend"]];
  Alcotest.(check int) "usage errors reach no gate" 0 (List.length !calls);
  reject "local-only write without a gate" (group ~name:"fixture-app" ~version:"1" [write "local" (Local_only "x")]);
  ignore (group ~name:"fixture-app" ~version:"1" [write "forced" Forced] |> checked)

(* A database read registered with make/lift runs its effect while Cmdliner
   evaluates the term, before (and without) any gate: a gated group refuses
   it. A make_read body is a thunk that runs only when the gate runs it, so a
   gate that refuses leaves no effect; a local-only read is refused in
   production and under an invalid FRAMEWORK_ENV before its body. *)
let test_read_gate () =
  let hooks = ref [] and effects = ref [] and admit = ref true in
  let gate _context ~name ~json admission run =
    hooks := (name, json, admission) :: !hooks;
    match admission with
    | Read when !admit -> run ()
    | Read | Run _ -> 97
    | Refuse_production _ -> 3
    | Invalid_environment -> 2 in
  let lifted = make ~name:"lifted" ~doc:"Read." ~effect_kind:Database_read ~json_output:true ~variant:No_variant
      (lift Term.(const (fun () -> effects := "lifted" :: !effects; 0) $ const ())) |> checked in
  reject "ungated read with a gate" (group ~gate ~name:"fixture-app" ~version:"1" [lifted]);
  ignore (group ~name:"fixture-app" ~version:"1" [lifted] |> checked);
  let parsed = ref 0 in
  let read ?locking name scope = make_read ?locking ~name ~doc:"Gated read." ~json:Arg.(value & flag & info ["json"])
      ~scope Term.(const (fun () -> incr parsed; fun () -> effects := name :: !effects; 5) $ const ()) |> checked in
  let declared = ref [] in
  let inspect = make ~name:"inspect" ~doc:"Inspect." ~effect_kind:Offline_read ~json_output:false ~variant:No_variant
      Term.(const (fun context -> declared := List.map (fun m -> m.name, m.effect_kind, m.json_output, m.locking,
                                                                  m.variant) (commands context); 0))
    |> checked in
  let cmd = group ~gate ~name:"fixture-app" ~version:"1"
      [inspect; read "plain" Plain_read; read ~locking:Submission_observation "local" (Local_read "Local only.")]
    |> checked in
  check_output "inspect" 0 "" "" (invoke cmd ["inspect"]);
  Alcotest.(check bool) "make_read declares a database read" true
    (!declared = ["inspect", Offline_read, false, Unspecified, No_variant;
                  "local", Database_read, true, Submission_observation, No_variant;
                  "plain", Database_read, true, Unspecified, No_variant]);
  let case ?(environment = "production") ?(admitted = true) args admission ran =
    hooks := []; effects := []; parsed := 0; admit := admitted;
    Unix.putenv "FRAMEWORK_ENV" environment;
    let result, _, _ = invoke cmd args in
    let name = List.hd args in
    let label = String.concat " " (environment :: args) in
    Alcotest.(check bool) (label ^ " admission") true (!hooks = [name, List.mem "--json" args, admission]);
    Alcotest.(check int) (label ^ " parsed once") 1 !parsed;
    Alcotest.(check (list string)) (label ^ " effect") (if ran then [name] else []) !effects;
    result in
  Alcotest.(check int) "a refusing gate leaves no effect" 97 (case ~admitted:false ["plain"; "--json"] Read false);
  Alcotest.(check int) "an admitted read runs after the gate" 5 (case ["plain"] Read true);
  Alcotest.(check int) "development read" 5 (case ~environment:"development" ["plain"] Read true);
  Alcotest.(check int) "local read refused in production" 3 (case ["local"] (Refuse_production "Local only.") false);
  Alcotest.(check int) "local read in test" 5 (case ~environment:"test" ["local"; "--json"] Read true);
  Alcotest.(check int) "local read refused under an invalid environment" 2
    (case ~environment:"staging" ["local"] Invalid_environment false);
  hooks := [];
  let result, _, _ = invoke cmd ["plain"; "--force"] in
  Alcotest.(check int) "a read adds no --force" 124 result;
  Alcotest.(check int) "usage errors reach no gate" 0 (List.length !hooks);
  reject "local-only read without a gate"
    (group ~name:"fixture-app" ~version:"1" [read "local" (Local_read "x")]);
  let ungated = group ~name:"fixture-app" ~version:"1" [read "plain" Plain_read] |> checked in
  effects := [];
  Alcotest.(check int) "without a gate the read runs" 5 (let result, _, _ = invoke ungated ["plain"] in result);
  Alcotest.(check (list string)) "without a gate the effect runs once" ["plain"] !effects;
  reject "invalid read name" (make_read ~name:"Bad" ~doc:"Bad." ~json:(Term.const false) ~scope:Plain_read
                                (Term.const (fun () -> 0)))

let some = function Some value -> value | None -> Alcotest.fail "expected a value"

let unsigned grant_class =
  let module A = Framework_audit in
  match Framework_grant.unsigned ~unattended:false ~issuer:(Result.get_ok (Framework_crypto.Key_id.make Framework_grant.key_id_text))
          ~grant:(String.make 32 'a') ~application:(some (A.application "fixture-app")) ~version:(some (A.version "1"))
          ~operation:(some (A.operation "call")) ~grant_class ~installation:(Some (String.make 32 'b'))
          ~not_before_ms:1L ~expires_ms:700_000L ~uses:1 ~arguments:[] with
  | Ok unsigned -> unsigned
  | Error _ -> Alcotest.fail "expected an unsigned grant"

(* A command with an external effect behind a granted gate that gives [given].
   [case] runs it and compares what reached the gate and the body; the rows are
   its registry's capabilities once the command [show] ran. *)
let external_gate ~given ~bodies call =
  let requests = ref [] and rows = ref [] in
  let granted : granted_gate = fun _context ~name ~json:_ request run ->
    requests := (name, request) :: !requests;
    match request with
    | Admit (Run (Some _)) -> run None
    | Granted _ -> run (Some given)
    | Admit (Refuse_production _) -> 3
    | Admit Invalid_environment -> 2
    | Admit (Run None | Read) -> 98
    | Grant_outside_production -> 4 in
  (* Only a granted gate can carry the grant to the body. *)
  reject "no gate" (group ~name:"fixture-app" ~version:"1" [call]);
  reject "a plain gate" (group ~gate:(fun _ ~name:_ ~json:_ _ run -> run ()) ~name:"fixture-app" ~version:"1" [call]);
  let show = make ~name:"show" ~doc:"Show." ~effect_kind:Offline_read ~json_output:true ~variant:No_variant
      (Term.const (fun context -> rows := (match capabilities context with Ok rows -> rows | Error _ -> []); 0)) |> checked in
  let cmd = group ~granted ~name:"fixture-app" ~version:"1" [call; show] |> checked in
  let case environment args status ~request ~scope =
    let label = String.concat " " (environment :: args) in
    requests := []; bodies := [];
    Unix.putenv "FRAMEWORK_ENV" environment;
    let result, _, _ = invoke cmd args in
    Alcotest.(check int) (label ^ " exit") status result;
    Alcotest.(check bool) (label ^ " request") true (match request, !requests with
      | None, [] -> true
      | Some expected, ["call", actual] -> expected actual
      | None, _ :: _ | Some _, ([] | _ :: _) -> false);
    Alcotest.(check bool) (label ^ " scope") true (!bodies = Option.to_list scope) in
  cmd, case, rows

let grants = function
  | Granted { grant_class = External_grant; unattended = false; grant; arguments = _ } -> Some grant
  | Granted _ | Admit _ | Grant_outside_production -> None

(* An external command (outbound-01 Task 9): the registry decides the
   endpoint selection, --force and FRAMEWORK_ENV before the granted gate, and
   the body's scope is built only from that selection and the verified grant
   the gate passes on. *)
let test_external () =
  let json = Arg.(value & flag & info ["json"]) in
  let declared = ["inner", "internal"; "other", "external"; "outer", "external"] in
  let select ~external_ ~internal =
    let named cls name = List.assoc_opt name declared = Some cls in
    if List.for_all (named "external") external_ && List.for_all (named "internal") internal
    then Some (fun unsigned -> external_, internal, unsigned) else None in
  let bodies = ref [] in
  let make_call ?(name = "call") endpoints =
    make_external ~name ~doc:"Call." ~json ~endpoints:{ endpoints; select }
      Term.(const (fun scope -> bodies := scope :: !bodies; 7)) in
  let call = make_call declared |> checked in
  reject "bad name" (make_call ~name:"Bad" declared);
  reject "no endpoint" (make_call []);
  reject "unsorted or repeated endpoints" (make_call ["outer", "external"; "outer", "external"]);
  reject "an unknown class" (make_call ["outer", "public"]);
  reject "too many endpoints" (make_call (List.init 65 (fun n -> Printf.sprintf "e%02d" n, "external")));
  ignore (make_call (List.init 64 (fun n -> Printf.sprintf "e%02d" n, "external")) |> checked);
  let given = unsigned Framework_grant.External in
  let cmd, case, rows = external_gate ~given ~bodies call in
  let both = ["--outbound"; "outer"; "--outbound-internal"; "inner"] in
  case "production" ("call" :: "--force" :: both) 7
    ~request:(Some (fun r -> grants r = Some None)) ~scope:(Some (["outer"], ["inner"], Some given));
  case "production" ("call" :: "--force" :: "--grant" :: "f" :: both) 7
    ~request:(Some (fun r -> grants r = Some (Some "f"))) ~scope:(Some (["outer"], ["inner"], Some given));
  (* Without --force the registry itself refuses, with or without a grant. *)
  List.iter (fun extra ->
    case "production" ("call" :: extra @ both) 3
      ~request:(Some (function Admit (Refuse_production _) -> true | _ -> false)) ~scope:None)
    [[]; ["--grant"; "f"]];
  List.iter (fun (name, environment) ->
    List.iter (fun force ->
      case name ("call" :: force @ both) 7
        ~request:(Some (fun r -> r = Admit (Run (Some environment)))) ~scope:(Some (["outer"], ["inner"], None));
      case name ("call" :: force @ "--grant" :: "f" :: both) 4
        ~request:(Some (fun r -> r = Grant_outside_production)) ~scope:None) [[]; ["--force"]])
    ["development", Framework_audit.Development; "test", Framework_audit.Test];
  List.iter (fun name ->
    List.iter (fun force ->
      case name ("call" :: force @ both) 2
        ~request:(Some (fun r -> r = Admit Invalid_environment)) ~scope:None) [[]; ["--force"]]) ["staging"; ""];
  (* A refused selection reaches neither the gate nor the body. *)
  let repeat n option name = List.concat (List.init n (fun _ -> [option; name])) in
  List.iter (fun selection ->
    List.iter (fun environment ->
      case environment ("call" :: "--force" :: selection) 2 ~request:None ~scope:None)
      ["production"; "test"])
    [[]; ["--outbound"; "unknown"]; ["--outbound"; "inner"]; ["--outbound-internal"; "outer"];
     both @ ["--outbound"; "unknown"]; repeat 17 "--outbound" "outer"; repeat 17 "--outbound-internal" "inner"];
  case "test" ("call" :: repeat 16 "--outbound" "outer") 7
    ~request:(Some (fun r -> r = Admit (Run (Some Framework_audit.Test))))
    ~scope:(Some (List.init 16 (fun _ -> "outer"), [], None));
  let result, _, _ = invoke cmd ["call"; "--pretend"] in
  Alcotest.(check int) "no --pretend" 124 result;
  ignore (invoke cmd ["show"]);
  let member = Yojson.Basic.Util.member in
  let row = List.assoc "call" !rows in
  Alcotest.(check string) "declared effect" {|"external_effect"|} (Yojson.Basic.to_string (member "effect" row));
  Alcotest.(check string) "production admission"
    {|{"admission":"grant","class":"external","force":true,"audited":true,"max_uses":1,"max_lifetime_s":900,"unattended":false}|}
    (Yojson.Basic.to_string (member "production" row));
  Alcotest.(check string) "declared endpoints"
    {|[{"name":"inner","class":"internal"},{"name":"other","class":"external"},{"name":"outer","class":"external"}]|}
    (Yojson.Basic.to_string (member "endpoints" row));
  Alcotest.(check bool) "only an external row has endpoints" true (member "endpoints" (List.assoc "show" !rows) = `Null)

(* A command that starts programs (outbound-02 Task 6): the same decisions with
   the repeatable --program, and rows that hold the compiled entries. *)
let test_external_process () =
  let json = Arg.(value & flag & info ["json"]) in
  let entry name = name, `Assoc ["name", `String name; "effect", `String "read_only"] in
  let declared = [entry "convert"; entry "scan"] in
  let selections = ref 0 in
  let select names =
    incr selections;
    if List.for_all (fun name -> List.mem_assoc name declared) names
    then Some (fun unsigned -> List.sort_uniq String.compare names, unsigned) else None in
  let bodies = ref [] in
  let make_call ?(name = "call") programs =
    make_external_process ~name ~doc:"Call." ~json ~programs:{ programs; select }
      Term.(const (fun scope -> bodies := scope :: !bodies; 7)) in
  let many n = List.init n (fun i -> entry (Printf.sprintf "p%02d" i)) in
  let call = make_call declared |> checked in
  reject "bad name" (make_call ~name:"Bad" declared);
  reject "no program" (make_call []);
  reject "repeated programs" (make_call [entry "scan"; entry "scan"]);
  reject "unsorted programs" (make_call (List.rev declared));
  reject "too many programs" (make_call (many 65));
  ignore (make_call (many 64) |> checked);
  let given = unsigned Framework_grant.External in
  let cmd, case, rows = external_gate ~given ~bodies call in
  let both = ["--program"; "scan"; "--program"; "convert"] in
  let scope unsigned = Some (["convert"; "scan"], unsigned) in
  case "production" ("call" :: "--force" :: both) 7
    ~request:(Some (fun r -> grants r = Some None)) ~scope:(scope (Some given));
  case "production" ("call" :: "--force" :: "--grant" :: "f" :: both) 7
    ~request:(Some (fun r -> grants r = Some (Some "f"))) ~scope:(scope (Some given));
  (* The gate gets the names as they were given: the grant binds that argv. *)
  List.iter (fun extra ->
    case "production" ("call" :: extra @ both) 3
      ~request:(Some (function Admit (Refuse_production _) -> true | _ -> false)) ~scope:None)
    [[]; ["--grant"; "f"]];
  List.iter (fun (name, environment) ->
    List.iter (fun force ->
      case name ("call" :: force @ both) 7
        ~request:(Some (fun r -> r = Admit (Run (Some environment)))) ~scope:(scope None);
      case name ("call" :: force @ "--grant" :: "f" :: both) 4
        ~request:(Some (fun r -> r = Grant_outside_production)) ~scope:None) [[]; ["--force"]])
    ["development", Framework_audit.Development; "test", Framework_audit.Test];
  List.iter (fun name ->
    case name ("call" :: "--force" :: both) 2 ~request:(Some (fun r -> r = Admit Invalid_environment)) ~scope:None)
    ["staging"; ""];
  (* A refused selection reaches neither the gate nor the body, with or without
     a grant and before any other refusal. *)
  let repeat n = List.concat (List.init n (fun _ -> ["--program"; "scan"])) in
  selections := 0;
  List.iter (fun selection ->
    List.iter (fun environment ->
      List.iter (fun options ->
        case environment ("call" :: options @ selection) 2 ~request:None ~scope:None)
        [[]; ["--force"]; ["--force"; "--grant"; "f"]])
      ["production"; "test"; "staging"])
    [[]; ["--program"; "unknown"]; ["--program"; ""]; ["--program"; "scan,convert"]; both @ ["--program"; "unknown"];
     repeat 17];
  Alcotest.(check int) "the bounds come before the lookup" (4 * 9) !selections;
  case "test" ("call" :: repeat 16) 7
    ~request:(Some (fun r -> r = Admit (Run (Some Framework_audit.Test)))) ~scope:(Some (["scan"], None));
  List.iter (fun args ->
    let result, _, _ = invoke cmd args in
    Alcotest.(check int) (String.concat " " args) 124 result)
    [["call"; "--pretend"]; ["call"; "--outbound"; "scan"]; ["call"; "--program"]];
  ignore (invoke cmd ["show"]);
  let member = Yojson.Basic.Util.member in
  Alcotest.(check string) "the row"
    ({|{"name":"call","effect":"external_effect","development":{"admission":"none"},"test":{"admission":"none"},|}
     ^ {|"production":{"admission":"grant","class":"external","force":true,"audited":true,"max_uses":1,"max_lifetime_s":900,"unattended":false},|}
     ^ {|"variants":[],"programs":[{"name":"convert","effect":"read_only"},{"name":"scan","effect":"read_only"}]}|})
    (Yojson.Basic.to_string (List.assoc "call" !rows));
  Alcotest.(check bool) "no other row has programs" true (member "programs" (List.assoc "show" !rows) = `Null)

(* outbound:check (E13): [ok] is a 2xx response only, the exit status is 1
   with [calls_failed] when a selected row is not [ok], a row that was not
   selected is shown but not counted, and a result that leaves the outcome
   open is an error, never a report. *)
let response status = Ok Framework_outbound.Response.{ status; headers = []; body = ""; attempts = 1; redirects = 0;
  profile = { handshake_ms = 1; wire_out = 1; wire_in = 1 } }

let test_outbound_report () =
  let module E = Framework_outbound.Error in
  let module O = Demo_cli.Outbound_cli in
  let last_failure = Demo_cli.Cli_output.last_failure in
  let row (name, code) = `Assoc ["endpoint", `String name; "result", `String code] in
  let check label ~selected results rows ~status ~failure =
    let report = O.report ~selected results in
    (match report with
     | Ok (`Assoc ["calls", `List calls], _) ->
         Alcotest.(check (list string)) (label ^ " rows") (List.map (fun r -> Yojson.Basic.to_string (row r)) rows)
           (List.map Yojson.Basic.to_string calls)
     | Ok _ | Error _ -> Alcotest.fail (label ^ ": no rows"));
    List.iter (fun json ->
      last_failure := None;
      Alcotest.(check int) (label ^ " exit status") status (O.finish ~json report);
      Alcotest.(check (option string)) (label ^ " failure code") failure !last_failure) [true; false] in
  let failed = 1, Some "calls_failed" and passed = 0, None in
  List.iter (fun (code, result, (status, failure)) ->
    check (string_of_int code) ~selected:["a"] ["a", response code] ["a", result] ~status ~failure)
    [200, "ok", passed; 204, "ok", passed; 299, "ok", passed; 199, "http_status:199", failed;
     300, "http_status:300", failed; 304, "http_status:304", failed; 404, "http_status:404", failed;
     500, "http_status:500", failed];
  let definite = [Error (E.Address_refused E.Loopback), "address_refused:loopback";
                  Error (E.Retry_exhausted E.Connect_failed), "retry_exhausted:connect_failed";
                  Error E.Cancelled, "cancelled"; Error E.Grant_refused, "grant_refused"] in
  List.iter (fun (result, code) ->
    let status, failure = failed in
    check code ~selected:["a"] ["a", result] ["a", code] ~status ~failure;
    (* One failed row of a selected endpoint is enough, wherever it is. *)
    check (code ^ " last") ~selected:["a"; "b"] ["a", response 200; "b", result] ["a", "ok"; "b", code] ~status ~failure;
    check (code ^ " first") ~selected:["a"; "b"] ["a", result; "b", response 200] ["a", code; "b", "ok"] ~status ~failure;
    (* A row that was not selected is shown and not counted. *)
    let status, failure = passed in
    check (code ^ " unselected") ~selected:["a"] ["a", response 200; "b", result] ["a", "ok"; "b", code] ~status ~failure)
    definite;
  (* The command's own endpoints: an unselected one is called only as a
     probe, and its refusal does not fail the check. *)
  let refused = Error E.Grant_refused in
  List.iter (fun (label, probe, selected, local, other, rows, ok) ->
    match O.call_endpoints ~probe ~selected (fun endpoint ->
      if Framework_outbound.Endpoint.name endpoint = "status-local" then local else other) with
    | Ok (calls, passed) ->
        Alcotest.(check string) label (Yojson.Basic.to_string (`Assoc ["calls", `List (List.map row rows)]))
          (Yojson.Basic.to_string calls);
        Alcotest.(check bool) (label ^ " passed") ok passed
    | Error _ -> Alcotest.fail (label ^ ": no rows"))
    ["one", false, ["status-local"], response 200, refused, ["status-local", "ok"], true;
     "probe", true, ["status-local"], response 200, refused, ["status-local", "ok"; "status-other", "grant_refused"], true;
     "probe the first", true, ["status-other"], refused, response 200,
       ["status-local", "grant_refused"; "status-other", "ok"], true;
     "selected failure with a probe", true, ["status-local"], response 503, response 200,
       ["status-local", "http_status:503"; "status-other", "ok"], false;
     "both", false, ["status-local"; "status-other"], response 200, refused,
       ["status-local", "ok"; "status-other", "grant_refused"], false];
  List.iter (fun results ->
    let report = O.report ~selected:["a"] results in
    (match report with
     | Error Demo_cli.Cli_output.{ exit_code = 5; code = "outcome_unknown"; message = _ } -> ()
     | Ok _ | Error _ -> Alcotest.fail "an unknown outcome was reported as a result");
    last_failure := None;
    Alcotest.(check int) "unknown outcome status" 5 (O.finish ~json:true report);
    Alcotest.(check (option string)) "unknown outcome code" (Some "outcome_unknown") !last_failure)
    [["a", Error E.Outcome_unknown]; ["a", response 200; "b", Error E.Outcome_unknown];
     ["a", Error E.Outcome_unknown; "b", response 500]; ["a", Error (E.Retry_exhausted E.Outcome_unknown)]]

(* A failed snapshot removal after the body returned an error keeps that
   error; after an ordinary result it is [operation_failed]. *)
let test_outbound_cleanup () =
  let module C = Demo_cli.Cli_output in
  let run ?(cleanup = Framework_outbound_startup.Cleanup_failed) result =
    Demo_cli.Outbound_cli.settle (fun run -> ignore (run ()); raise cleanup) (fun () -> result) in
  let code label expected = function
    | Error C.{ exit_code = 5; code; message = _ } -> Alcotest.(check string) label expected code
    | Error _ | Ok () -> Alcotest.fail (label ^ ": not an exit 5 failure") in
  code "a result is lost" "operation_failed" (run (Ok ()));
  code "the body's error wins" "outcome_unknown" (run (C.fail 5 "outcome_unknown" "unknown"));
  code "also over another I/O failure" "outcome_unknown"
    (run ~cleanup:(Unix.Unix_error (Unix.EIO, "close", "")) (C.fail 5 "outcome_unknown" "unknown"));
  code "a failure before the body" "operation_failed"
    (Demo_cli.Outbound_cli.settle (fun _run -> raise Framework_outbound_startup.Cleanup_failed)
       (fun () -> Ok ()));
  Alcotest.(check bool) "without a failure the body's result stands" true
    (Demo_cli.Outbound_cli.settle (fun run -> run ()) (fun () -> Ok 7) = Ok 7)

(* process:check (outbound-02 Task 6): [ok] needs exactly the expected output,
   and a run that may have had its effect or left a process is an error and
   never a report. *)
let test_process_report () =
  let module P = Framework_process in
  let module E = P.Error in
  let module C = Demo_cli.Process_cli in
  let last_failure = Demo_cli.Cli_output.last_failure in
  let one, two = match C.checks with
    | [one; two] -> one, two | _ -> Alcotest.fail "expected the checks of two programs" in
  Alcotest.(check (list string)) "each program has its check, in registry order"
    (List.map fst (P.Registry.manifest C.registry)) [one.program; two.program];
  let ended ?(stderr = "") stdout =
    Ok P.{ exit_status = 0; stdout; stderr; duration_ms = 1; cleanup = Tree_clean } in
  let fine (check : C.check) = check, ended check.expected in
  let row (name, code) = `Assoc ["program", `String name; "result", `String code] in
  let failed = 1, Some "runs_failed" and passed = 0, None in
  let check label ~selected results codes (status, failure) =
    let report = C.run_checks ~probe:true ~selected (List.map fst results) (fun invocation ->
      snd (List.find (fun ((check : C.check), _) -> check.invocation == invocation) results)) in
    (match report with
     | Ok (runs, _) ->
         Alcotest.(check string) (label ^ " rows")
           (Yojson.Basic.to_string (`Assoc ["runs", `List (List.map row codes)])) (Yojson.Basic.to_string runs)
     | Error _ -> Alcotest.fail (label ^ ": no rows"));
    List.iter (fun json ->
      last_failure := None;
      Alcotest.(check int) (label ^ " exit status") status (C.finish ~json report);
      Alcotest.(check (option string)) (label ^ " failure code") failure !last_failure) [true; false] in
  let both = [one.program; two.program] in
  check "both" ~selected:both [fine one; fine two] [one.program, "ok"; two.program, "ok"] passed;
  List.iter (fun result ->
    check "another output" ~selected:[one.program] [one, result] [one.program, "unexpected_output"] failed)
    [ended ""; ended (one.expected ^ "\n"); ended two.expected; ended ~stderr:"x" one.expected];
  (* Every other error is definite: its row is shown. *)
  List.iter (fun error ->
    let code = E.code error in
    check code ~selected:both [one, Error error; fine two] [one.program, code; two.program, "ok"] failed;
    check (code ^ " last") ~selected:both [fine one; two, Error error] [one.program, "ok"; two.program, code] failed;
    check (code ^ " unselected") ~selected:[one.program] [fine one; two, Error error]
      [one.program, "ok"; two.program, code] passed)
    E.[Program_unknown; Program_disabled Cleanup_unconfirmed; Program_disabled Containment_unavailable; Overloaded;
       Argument_refused; Input_too_large; Grant_required; Grant_refused; Guard_broken; Start_failed; Exit_refused 3;
       Signaled; Timeout Idle; Timeout Total; Output_too_large; Left_children];
  (* The runs stop at the first such result. The message names its program, the
     earlier ones with their results, and the ones that were not started. *)
  let unknown label ~still_running ~started ~earlier ~not_started ~probe results =
    let ran = ref [] in
    let report = C.run_checks ~probe ~selected:(if probe then [one.program] else both) C.checks (fun invocation ->
      let check = List.find (fun (c : C.check) -> c.invocation == invocation) C.checks in
      ran := check.program :: !ran;
      List.assoc check.program results) in
    Alcotest.(check (list string)) (label ^ " runs") started (List.rev !ran);
    (match report with
     | Error Demo_cli.Cli_output.{ exit_code = 5; code = "outcome_unknown"; message } ->
         Alcotest.(check bool) (label ^ " tells of a process") still_running (contains "may still be running" message);
         Alcotest.(check bool) (label ^ " names the program") true (contains ("Program " ^ List.hd !ran ^ " ") message);
         let rest = (if earlier = "" then "" else " Earlier: " ^ earlier ^ ".")
           ^ (match not_started with [] -> "" | names -> " Not started: " ^ String.concat ", " names ^ ".") in
         if not (String.ends_with ~suffix:(" before another run." ^ rest) message) then
           Alcotest.failf "%s: the other programs: %s" label message
     | Ok _ | Error _ -> Alcotest.fail (label ^ ": an unknown outcome was reported as a result"));
    last_failure := None;
    Alcotest.(check int) (label ^ " status") 5 (C.finish ~json:true report);
    Alcotest.(check (option string)) (label ^ " code") (Some "outcome_unknown") !last_failure in
  let ended_well (check : C.check) = check.program, ended check.expected in
  List.iter (fun probe ->
    List.iter (fun (name, error, still_running) ->
      let name = if probe then name ^ ", probed" else name in
      unknown name ~still_running ~probe ~started:[one.program] ~earlier:"" ~not_started:[two.program]
        [one.program, Error error; ended_well two];
      unknown (name ^ " after a failure") ~still_running ~probe ~started:both ~not_started:[]
        ~earlier:(one.program ^ " (grant_refused)") [one.program, Error E.Grant_refused; two.program, Error error];
      unknown (name ^ " after other output") ~still_running ~probe ~started:both ~not_started:[]
        ~earlier:(one.program ^ " (unexpected_output)") [one.program, ended "secret"; two.program, Error error];
      (* With [probe] the second one was not selected. *)
      unknown (name ^ " last") ~still_running ~probe ~started:both ~not_started:[]
        ~earlier:(one.program ^ " (ok)") [ended_well one; two.program, Error error])
      ["unknown", E.Outcome_unknown, false; "unconfirmed", E.Cleanup_unconfirmed, true];
    unknown "both kinds" ~still_running:false ~probe ~started:[one.program] ~earlier:"" ~not_started:[two.program]
      [one.program, Error E.Outcome_unknown; two.program, Error E.Cleanup_unconfirmed]) [false; true];
  (* The earlier ones are named in the order in which they ran. *)
  let third = C.{ program = "third"; invocation = two.invocation; expected = "" } in
  let answers = ref [Error E.Overloaded; Ok (Result.get_ok (ended one.expected)); Error E.Outcome_unknown] in
  let next _ = match !answers with
    | answer :: rest -> answers := rest; answer | [] -> Alcotest.fail "a run after an unknown outcome" in
  (match C.run_checks ~probe:true ~selected:both [two; one; third; two] next with
   | Error Demo_cli.Cli_output.{ message; _ } ->
       let wanted = Printf.sprintf " Earlier: %s (overloaded), %s (ok). Not started: %s." two.program one.program two.program in
       if not (String.ends_with ~suffix:wanted message) then Alcotest.failf "the order of the earlier programs: %s" message
   | Ok _ -> Alcotest.fail "an unknown outcome was reported as a result");
  (* An unselected program is tried only as a probe, and each one once. *)
  List.iter (fun (label, probe, selected, expected, ok) ->
    let started = ref [] in
    let run invocation =
      let check = List.find (fun (c : C.check) -> c.invocation == invocation) C.checks in
      started := check.program :: !started;
      if List.mem check.program selected then ended check.expected else Error E.Grant_refused in
    (match C.run_checks ~probe ~selected C.checks run with
     | Ok (runs, passed) ->
         Alcotest.(check string) label (Yojson.Basic.to_string (`Assoc ["runs", `List (List.map row expected)]))
           (Yojson.Basic.to_string runs);
         Alcotest.(check bool) (label ^ " passed") ok passed
     | Error _ -> Alcotest.fail (label ^ ": no rows"));
    Alcotest.(check (list string)) (label ^ " runs") (List.map fst expected) (List.rev !started))
    ["one", false, [two.program], [two.program, "ok"], true;
     "a probe", true, [two.program], [one.program, "grant_refused"; two.program, "ok"], true;
     "two", false, both, [one.program, "ok"; two.program, "ok"], true]

let test_process_cleanup () =
  let module C = Demo_cli.Cli_output in
  let settle = Demo_cli.Process_cli.settle in
  let code label expected = function
    | Error C.{ exit_code = 5; code; message = _ } -> Alcotest.(check string) label expected code
    | Error _ | Ok () -> Alcotest.fail (label ^ ": not an exit 5 failure") in
  List.iter (fun (name, failure) ->
    let run result = settle (fun run -> ignore (run ()); raise failure) (fun () -> result) in
    code (name ^ ": a result is lost") "operation_failed" (run (Ok ()));
    code (name ^ ": the body's error wins") "outcome_unknown" (run (C.fail 5 "outcome_unknown" "unknown"));
    code (name ^ " before the body") "operation_failed" (settle (fun _run -> raise failure) (fun () -> Ok ())))
    ["a directory that stays", Framework_process_startup.Cleanup_failed;
     "a system error", Unix.Unix_error (Unix.EIO, "rmdir", "/sentinel");
     "an Eio error", Eio.Process.err (Eio.Process.Child_error (`Exited 1))];
  Alcotest.check_raises "another exception is not hidden" Not_found (fun () ->
    ignore (settle (fun _run -> raise Not_found) (fun () -> Ok ())))

(* An outcome append that fails or raises keeps the caller's status: a
   definite failure and an ordinary exception print the diagnostic and
   return; cancellation and fatal runtime errors are re-raised. *)
let test_outcome_append () =
  let module R = Demo_cli.Audit_runtime in
  let event = Framework_audit.Outcome {outcome = Framework_audit.Succeeded; exit_status = 0} in
  R.record_outcome (fun _ -> Ok ()) event;
  R.record_outcome (fun _ -> Error ()) event;
  R.record_outcome (fun _ -> failwith "unexpected") event;
  R.record_outcome (fun _ -> invalid_arg "unexpected") event;
  R.record_outcome (fun _ -> raise Not_found) event;
  let reraised exn = match R.record_outcome (fun _ -> raise exn) event with
    | () -> false
    | exception raised -> raised == exn in
  Alcotest.(check bool) "cancellation re-raised" true (reraised (Eio.Cancel.Cancelled Exit));
  Alcotest.(check bool) "out of memory re-raised" true (reraised Out_of_memory);
  Alcotest.(check bool) "stack overflow re-raised" true (reraised Stack_overflow)

let () = Alcotest.run "CLI command registry"
  ["Cmdliner", [
    Alcotest.test_case "selected terms and metadata" `Quick test_selection;
    Alcotest.test_case "renaming changes registration and metadata" `Quick test_rename;
  ]; "checked definitions", [
    Alcotest.test_case "command and application name grammar" `Quick test_names;
    Alcotest.test_case "application version grammar" `Quick test_versions;
    Alcotest.test_case "command counts and duplicates" `Quick test_group;
    Alcotest.test_case "row locks require database read" `Quick test_row_locks;
    Alcotest.test_case "pretend variant default effect" `Quick test_variant;
    Alcotest.test_case "gated writes run after parsing" `Quick test_write_gate;
    Alcotest.test_case "audit:install is never audited" `Quick test_audit_install;
    Alcotest.test_case "selectors decide the scope from the registry's flags" `Quick test_selectors;
    Alcotest.test_case "database reads are gated thunks" `Quick test_read_gate;
    Alcotest.test_case "external effects need the granted gate" `Quick test_external;
    Alcotest.test_case "program runs need the granted gate" `Quick test_external_process;
    Alcotest.test_case "outbound:check reports" `Quick test_outbound_report;
    Alcotest.test_case "process:check reports" `Quick test_process_report;
    Alcotest.test_case "process cleanup failures keep the body's error" `Quick test_process_cleanup;
    Alcotest.test_case "outbound cleanup failures keep the body's error" `Quick test_outbound_cleanup;
    Alcotest.test_case "outcome append failures keep the status" `Quick test_outcome_append;
  ]]
