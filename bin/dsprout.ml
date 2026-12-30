(* The project owns command parsing, effect classification and admission.
   Never parse, interpolate or log an application's arguments here. *)
let usage = [
  `S "DUNESPROUT COMMANDS";
  `P "dsprout new NAME [OPTIONS]  Create an application in a fresh directory.";
  `P "dsprout list  Show commands registered in the current application. Use --json for compiled inspection.";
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
let run_tool path args =
  let env = Unix.environment () |> Array.to_list
    |> List.filter (fun s -> not (String.starts_with ~prefix:"FRAMEWORK_" s) ||
        String.starts_with ~prefix:"FRAMEWORK_OPENSSL_PREFIX=" s ||
        String.starts_with ~prefix:"FRAMEWORK_ARGON2_PREFIX=" s)
    |> Array.of_list in
  let input = Unix.openfile Filename.null [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
  let pid = Fun.protect ~finally:(fun () -> Unix.close input) (fun () ->
    Unix.create_process_env path (Array.of_list (path :: args)) env input Unix.stderr Unix.stderr) in
  let rec wait () =
    try snd (Unix.waitpid [] pid) = Unix.WEXITED 0
    with Unix.Unix_error (Unix.EINTR,_,_) -> wait () in
  wait ()

type action = Build | Test | Application of string list

let launch ~marker ~error action =
  let unsafe () = error "unsafe_application" "Check project ownership, build inputs and the local build directory." in
  try
    if not (project marker) then
      error "application_required" "Run in a trusted generated application root. To create one, use dsprout new NAME."
    else if not (build_tree ()) then unsafe ()
    else match tool "framework-policy", tool "dune" with
      | Some policy, Some dune ->
          let build target =
            run_tool dune ["build"; "--root"; "."; "--no-config"; "--build-dir"; "_build"; target] in
          if not (run_tool policy ["check-development-inputs"]) then unsafe ()
          else (match action with
            | Build -> if build "@all" then 0 else 1
            | Test -> if build "@verify" then 0 else 1
            | Application args ->
                if not (build "bootstrap/main.exe") then
                  error "build_failed" "Application build failed. No command was run."
                else if not (build_tree ()) then unsafe ()
                else Unix.execv executable (Array.of_list ("dsprout" :: args)))
      | _ -> error "toolchain_required" "Activate the switch containing Dune and framework-policy."
  with Unix.Unix_error _ | Sys_error _ ->
    error "launcher_unavailable" "Could not build or start the application."

(* Preserve the original NAME shorthand outside apps. Reserve standalone
   verbs there so that 'dsprout migrate' never creates a project. Inside
   an app all positional commands, including extensions, go to its registry. *)
let reserved marker name =
  String.contains name ':' ||
  List.mem name ["new"; "help"; "build"; "test"; "list"; "serve"; "migrate"; "inspect"; "capabilities"; "docs"; "verify"; "schema"; "routes"] ||
  (try Option.is_some (stat marker) || Option.is_some (stat "bootstrap/main.ml")
   with Unix.Unix_error _ -> true)

let dispatch ~marker ~generate ~error =
  let launch = launch ~marker ~error in
  let app args = launch (Application args) in
  let cli = generate "dsprout" usage in
  let args = List.tl (Array.to_list Sys.argv) in
  match Filename.basename Sys.executable_name, args with
  | ("framework-new" | "framework-new.exe"), _ -> generate "framework-new" [] args
  | _, "new" :: rest -> generate "dsprout new" [] rest
  | _, ([] | ["help"]) -> cli ["--help=plain"]
  | _, ["build"] -> launch Build
  | _, ["test"] -> launch Test
  | _, ("build" | "test") :: _ -> error "invalid_arguments" "Use dsprout build or dsprout test without options."
  | _, ["list"] -> app ["--help=plain"]
  | _, ["list"; "--json"] -> app ["inspect"; "--json"]
  | _, "list" :: _ -> error "invalid_arguments" "Use dsprout list [--json]."
  | _, name :: _ when not (String.starts_with ~prefix:"-" name) && reserved marker name ->
      app args
  | _ -> cli args
