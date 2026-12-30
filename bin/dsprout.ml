(* The project owns command parsing, effect classification and admission.
   Never parse, interpolate or log an application's arguments here. *)
let usage = [
  `S "DUNESPROUT COMMANDS";
  `P "dsprout new NAME [OPTIONS]  Create an application in a fresh directory.";
  `P "dsprout list  Show commands registered in the current application. Use --json for compiled inspection.";
  `P "dsprout context [account|web|data|queue] [--json]  Show compiled registrations and a short API reference.";
  `P "dsprout verify [--json]  Run fresh dev and release checks. Pin and example options use the application verifier.";
  `P "dsprout build / dsprout test  Build the app or run its verification suite.";
  `P "dsprout serve  Run the local server with FRAMEWORK_ENV=development or test.";
  `P "dsprout migrate --pretend  Preview migrations with the migration role.";
  `P "dsprout make:job NAME --job-version VERSION  Create typed job source.";
  `P "dsprout COMMAND --help=plain  Show application command options.";
  `P "Use application commands only in a trusted generated project root. They build and execute local code.";
]

let stat path =
  try Some (Unix.lstat path) with Unix.Unix_error (Unix.ENOENT,_,_) -> None

let owned kind (s : Unix.stats) =
  s.st_kind = kind && s.st_uid = Unix.geteuid () && s.st_perm land 0o022 = 0

let project marker =
  List.for_all (fun path -> Option.fold ~none:false ~some:(owned Unix.S_DIR) (stat path))
    ["."; "bootstrap"] &&
  (match stat marker with
   | Some s -> owned Unix.S_REG s && s.st_size = 0
   | None -> false) &&
  List.for_all (fun path -> Option.fold ~none:false ~some:(owned Unix.S_REG) (stat path))
    ["dune-project"; "policy-inputs.b2"; "bootstrap/main.ml"]

(* Incremental builds may reuse Dune's own output directory. Never follow a
   replacement link on the path to the executable, even before the build. *)
let executable = "_build/default/bootstrap/main.exe"

let build_tree () =
  List.for_all (fun path -> Option.fold ~none:true ~some:(owned Unix.S_DIR) (stat path))
    ["_build"; "_build/default"; "_build/default/bootstrap"] &&
  Option.fold ~none:true ~some:(owned Unix.S_REG) (stat executable)

let tool name =
  let path = Option.value ~default:"" (Sys.getenv_opt "PATH") in
  String.split_on_char ':' path |> List.find_map (fun dir ->
    if Filename.is_relative dir then None else
    let file = Filename.concat dir name in
    try
      Unix.access file [Unix.X_OK];
      if (Unix.stat file).st_kind = Unix.S_REG then Some file else None
    with Unix.Unix_error _ -> None)

(* Keep app arguments, credential bindings and stdin out of build processes.
   Build diagnostics must never corrupt the application's JSON stdout. *)
let build_env () =
  Unix.environment () |> Array.to_list
    |> List.filter (fun s -> not (String.starts_with ~prefix:"FRAMEWORK_" s) ||
        String.starts_with ~prefix:"FRAMEWORK_OPENSSL_PREFIX=" s ||
        String.starts_with ~prefix:"FRAMEWORK_ARGON2_PREFIX=" s)
    |> Array.of_list

let spawn path args output diagnostics =
  let input = Unix.openfile Filename.null [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
  Fun.protect ~finally:(fun () -> Unix.close input) (fun () ->
    Unix.create_process_env path (Array.of_list (path :: args)) (build_env ()) input output diagnostics)

let wait pid =
  let rec wait () =
    try snd (Unix.waitpid [] pid) = Unix.WEXITED 0
    with Unix.Unix_error (Unix.EINTR,_,_) -> wait () in
  wait ()

let run_tool path args = wait (spawn path args Unix.stderr Unix.stderr)

(* Drain even after the limit so a verbose child cannot block on its pipe.
   Keep inspection stdout separate. Only verification captures diagnostics. *)
let capture ~limit ~merge path args =
  let reader, writer = Unix.pipe ~cloexec:true () in
  let pid = try Fun.protect ~finally:(fun () -> Unix.close writer) (fun () ->
      spawn path args writer (if merge then writer else Unix.stderr))
    with exn -> Unix.close reader; raise exn in
  let read_output () =
    let chunk = Bytes.create 8192 and buf = Buffer.create 4096 in
    let rec read () =
      match Unix.read reader chunk 0 (Bytes.length chunk) with
      | 0 -> ()
      | size ->
          Buffer.add_subbytes buf chunk 0 (min size (limit + 1 - Buffer.length buf));
          read ()
      | exception Unix.Unix_error (Unix.EINTR,_,_) -> read () in
    read (); Buffer.contents buf in
  match Fun.protect ~finally:(fun () -> Unix.close reader) read_output with
  | result -> wait pid, result
  | exception exn -> ignore (wait pid); raise exn

let context ~error ~reference ~emit topic =
  let limit = 1024 * 1024 in
  let success, output = capture ~limit ~merge:false executable ["inspect"; "--json"] in
  let invalid () = error "inspection_failed" "Expected a successful bounded application inspection." in
  if not success || String.length output > limit then invalid () else
  let open Yojson.Basic.Util in
  try
    let response = Yojson.Basic.from_string output in
    if member "schema_version" response <> `Int 1 || member "operation" response <> `String "inspect"
       || member "ok" response <> `Bool true then invalid ()
    else
      let data = member "data" response in
      let field entry key = member key entry |> to_string in
      let string entry key = `String (field entry key) in
      let entries key = member key data |> to_list in
      let rows key columns =
        let row entry = `List (List.map (string entry) columns) in
        key, `List (List.map row (entries key)) in
      let app = member "application" data in
      let topic = match topic with
        | Some name -> name
        | None ->
            if List.exists (fun c -> field c "name" = "account:setup") (entries "commands")
            then "account" else "web" in
      let summary = [
        "application", `Assoc ["name", string app "name"; "version", string app "version"];
        rows "routes" ["method"; "path"];
        rows "migrations" ["version"; "name"; "checksum"];
        rows "jobs" ["name"];
        "topic", `String topic
      ] in
      emit summary (reference topic)
  with Yojson.Json_error _ | Type_error _ | Stack_overflow -> invalid ()

type action = Build | Test | Verify of bool | Context of string option | Application of string list

let launch ~marker ~error ~reference ~emit action =
  let unsafe () = error "unsafe_application" "Check project ownership, build inputs and the local build directory." in
  try
    if not (project marker) then
      error "application_required" "Run in a trusted generated application root. To create one, use dsprout new NAME."
    else if not (build_tree ()) then unsafe ()
    else match tool "framework-policy", tool "dune" with
      | Some policy, Some dune ->
          let base = ["build"; "--root"; "."; "--no-config"; "--build-dir"; "_build"] in
          let build target = run_tool dune (base @ [target]) in
          let with_app run =
            if not (build "bootstrap/main.exe") then
              error "build_failed" "Application build failed. No command was run."
            else if not (build_tree ()) then unsafe ()
            else run () in
          let rec verify json = function
            | [] ->
                if json then Unix.execve executable
                  [|"dsprout"; "verify"; "--examples"; "--json"|] (build_env ())
                else (print_endline "Verified dev and release (build, tests, policy, examples and inspection)."; 0)
            | profile :: rest ->
                let limit = 8192 in
                let ok, log = capture ~limit ~merge:true dune
                  (base @ ["--profile"; profile; "--force"; "@verify"]) in
                if not ok then (
                  if String.length log > limit then
                    prerr_endline (String.sub log 0 limit ^ "\n[diagnostics truncated]")
                  else prerr_string log;
                  error "verification_failed" ("Verification failed in " ^ profile ^ "."))
                else if not (build_tree ()) then unsafe ()
                else verify json rest in
          if not (run_tool policy ["check-development-inputs"]) then unsafe ()
          else (match action with
            | Build -> if build "@all" then 0 else 1
            | Test -> if build "@verify" then 0 else 1
            | Verify json -> verify json ["dev"; "release"]
            | Context topic -> with_app (fun () -> context ~error ~reference ~emit topic)
            | Application args -> with_app (fun () ->
                Unix.execv executable (Array.of_list ("dsprout" :: args))))
      | _ -> error "toolchain_required" "Activate the switch containing Dune and framework-policy."
  with Unix.Unix_error _ | Sys_error _ ->
    error "launcher_unavailable" "Could not build or start the application."

(* Preserve the original NAME shorthand outside apps. Reserve standalone
   verbs there so that 'dsprout migrate' never creates a project. Inside
   an app all positional commands, including extensions, go to its registry. *)
let reserved marker name =
  String.contains name ':' ||
  List.mem name ["new"; "help"; "build"; "test"; "list"; "serve"; "migrate"; "inspect"; "capabilities"; "docs"; "context"; "verify"; "schema"; "routes"] ||
  (try Option.is_some (stat marker) || Option.is_some (stat "bootstrap/main.ml")
   with Unix.Unix_error _ -> true)

let dispatch ~marker ~generate ~error ~reference ~emit =
  let launch = launch ~marker ~error ~reference ~emit in
  let app args = launch (Application args) in
  let cli = generate "dsprout" usage in
  let args = List.tl (Array.to_list Sys.argv) in
  match Filename.basename Sys.executable_name, args with
  | ("framework-new" | "framework-new.exe"), _ -> generate "framework-new" [] args
  | _, "new" :: rest -> generate "dsprout new" [] rest
  | _, ([] | ["help"]) -> cli ["--help=plain"]
  | _, ["context"; ("--help" | "--help=plain" | "-h")] ->
      print_endline "dsprout context [account|web|data|queue] [--json]\nShow the current project's compiled registrations and API reference."; 0
  | _, (["context"] | ["context"; "--json"]) -> launch (Context None)
  | _, "context" :: (("account" | "web" | "data" | "queue") as topic) :: ([] | ["--json"]) ->
      launch (Context (Some topic))
  | _, "context" :: _ -> error "invalid_arguments" "Use dsprout context [account|web|data|queue] [--json]."
  | _, ["verify"] -> launch (Verify false)
  | _, ["verify"; "--json"] -> launch (Verify true)
  | _, ["build"] -> launch Build
  | _, ["test"] -> launch Test
  | _, ("build" | "test") :: _ -> error "invalid_arguments" "Use dsprout build or dsprout test without options."
  | _, ["list"] -> app ["--help=plain"]
  | _, ["list"; "--json"] -> app ["inspect"; "--json"]
  | _, "list" :: _ -> error "invalid_arguments" "Use dsprout list [--json]."
  | _, name :: _ when not (String.starts_with ~prefix:"-" name) && reserved marker name ->
      app args
  | _ -> cli args
