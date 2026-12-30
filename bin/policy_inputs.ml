(* Out-of-band verification of a generated application's build inputs and
   gated artifacts, run with the reviewed installed toolchain outside Dune
   (policy-02 Amendment 8). The in-Dune gates run whatever program Dune
   resolves for "framework-policy", and any Dune build file can run code
   during the build: a root dune-workspace file (any letter case on a
   case-insensitive file system), a lock directory, a local public
   executable of the package or a rule action can substitute the checker
   or rewrite the sources and artifacts it reads. Checks inside the build,
   or after it over state the build could change, cannot defend against
   that. The control is this command before the build:

   - it refuses those workspace, lock and environment inputs and a root
     "opam" file or directory, refuses any
     symbolic link Dune would follow (a link through _build dangles until
     Dune creates _build) and any cram test, requires "(cram disable)" in
     the pinned dune-project, verifies every pin (each pinned path must appear
     exactly in its directory listing), refuses every Dune build file
     and every tools/ file (the sources of the build-time programs) that is
     not pinned (so a build input is either reviewed or refused), refuses
     an existing _build (deliverable builds start fresh) and prints the
     build command.

   After the build it asks Dune for each gate's expanded action, reruns
   every gate's artifact verification itself, outside Dune, against the
   fresh _build, and refuses a gate program that is not this executable.
   That is a secondary signal over mutable post-build state, not the
   control: the pre-build check is. Pinned (reviewed) build files can still
   contain build-time actions and public executables; review of the pinned
   files is the control for those.

   "pin-inputs" writes the manifest for the tree as it is, for an author
   who has reviewed every build input (for example to upgrade an
   application generated before every build file and tools/ file was
   pinned). It records digests; it does not review anything.

   Refusals print "rule: path" on stderr and exit 1; usage errors exit 2. *)
open Policy_provenance

let usage () =
  prerr_endline "Usage: framework-policy verify-inputs [--root DIR] [--after-build]";
  prerr_endline "       framework-policy pin-inputs [--root DIR]";
  exit 2

(* The generator's pinned set: the gate's fixed set plus both generated
   ordinary libraries, whose gates the root dune file binds to the install.
   Every other build file and tools/ file present in the tree must be
   pinned as well (unpinned_build_inputs); a pinned file that is missing is
   unreadable and refused. *)
let deliverable_pins = required_pins @ ["resources/views/dune"; "routes/dune"]
let required_gates = ["resources/views"; "routes"]

(* Variables that change which workspace, build directory, compiler or
   instrumentation Dune uses. The printed command disables the cache, so
   the cache variables and DUNE_JOBS are accepted. *)
let accepted_dune_variables = ["DUNE_CACHE"; "DUNE_CACHE_ROOT"; "DUNE_JOBS"]

let environment () =
  require "ocamlparam" "OCAMLPARAM" (Sys.getenv_opt "OCAMLPARAM" = None);
  require "dune-workspace-variable" "DUNE_WORKSPACE" (Sys.getenv_opt "DUNE_WORKSPACE" = None);
  require "build-context" "INSIDE_DUNE" (Sys.getenv_opt "INSIDE_DUNE" = None);
  Array.iter (fun binding ->
    let name = match String.index_opt binding '=' with
      | Some index -> String.sub binding 0 index | None -> binding in
    require "dune-environment" name
      (not (String.starts_with ~prefix:"DUNE_" name) || List.mem name accepted_dune_variables))
    (Unix.environment ())

let self () = normalize (Unix.realpath Sys.executable_name)

let executable path = match Unix.stat path with
  | {Unix.st_kind = Unix.S_REG; _} -> (try Unix.access path [Unix.X_OK]; true with Unix.Unix_error _ -> false)
  | _ -> false
  | exception Unix.Unix_error _ -> false

let on_path program =
  let directories = String.split_on_char ':' (Option.value ~default:"" (Sys.getenv_opt "PATH")) in
  List.find_map (fun directory ->
    let candidate = (if directory = "" then "." else directory) / program in
    if executable candidate then Some candidate else None) directories

(* The gates run "framework-policy" from PATH: it must be this executable. *)
let checker_on_path () =
  require "checker-path" "framework-policy" (match on_path "framework-policy" with
    | Some path -> normalize (Unix.realpath path) = self ()
    | None -> false)

let lowercase_entries directory =
  Sys.readdir directory |> Array.to_list |> List.map String.lowercase_ascii

(* opam reads a root "opam" file or "opam/" directory (for example on
   "opam install ." or a pin of the tree) in place of the pinned
   "<package>.opam" files. The generator writes neither and neither is
   pinned, so any root entry named "opam" in any letter case (file,
   directory or link) is refused ("opam-input"), by verify-inputs and by
   pin-inputs. *)
let opam_inputs root =
  Array.iter (fun name ->
    require "opam-input" name (String.lowercase_ascii name <> "opam")) (Sys.readdir root)

(* Root entries Dune 3.25 reads that can rebind binaries, paths, the
   environment or the toolchain: a workspace file (Dune tests for it by
   name, so any letter case on a case-insensitive file system; every
   dune-workspace* spelling is refused here), a package-management lock
   directory (dune.lock, read whenever present) or dev-tool lock
   directories, and an alternative dune-file. *)
let root_inputs root =
  opam_inputs root;
  List.iter (fun name ->
    require "dune-workspace" name (not (String.starts_with ~prefix:workspace_name name));
    require "dune-lock" name
      (not (List.mem name ["dune.lock"; "dev-tools.locks"; ".dev-tools.locks"; ".dev-tool-locks"]));
    require "dune-file" name (name <> "dune-file")) (lowercase_entries root)

(* Stricter than the gate (fail closed): any spelling in any ancestor. *)
let ancestors root =
  let rec walk directory =
    let parent = Filename.dirname directory in
    if parent <> directory then begin
      let found = match lowercase_entries parent with
        | names -> List.exists (String.starts_with ~prefix:workspace_name) names
        | exception Sys_error _ -> present (parent / workspace_name) in
      require "dune-workspace" (parent / workspace_name) (not found);
      walk parent
    end in
  walk root;
  walk (normalize (Unix.realpath root))

(* Directories between the root and a pinned library must hold no Dune
   input that changes its environment or project: the gate refuses an
   exact "dune"; here also "dune-file" and a nested "dune-project" (both
   also refused anywhere as unpinned build files, after this check). *)
let intermediate root paths =
  List.iter (fun path ->
    let rec between directory =
      if directory <> "." then begin
        List.iter (fun name ->
          require "intermediate-dune" (directory / name) (not (has_entry (root / directory) name)))
          ["dune"; "dune-file"; "dune-project"];
        between (Filename.dirname directory)
      end in
    if Filename.check_suffix path "/dune" then
      between (Filename.dirname (Filename.dirname path))) paths

let packages root =
  let names = files root ".opam" |> List.map (fun name -> Filename.chop_suffix name ".opam")
              |> List.sort String.compare in
  require "build-input-pin" "*.opam" (names <> []);
  names

let inputs root =
  environment ();
  checker_on_path ();
  root_inputs root;
  ancestors root;
  (* No symbolic link before any pinned file is read through one. *)
  let found = build_inputs root in
  let paths = check_pins ~source:root ~required:deliverable_pins in
  cram_disabled root;
  intermediate root paths;
  (* The control for W3: every Dune build file and tools/ file of the tree
     is pinned. *)
  unpinned_build_inputs found paths;
  paths

let run_dune root args =
  let dune = match on_path "dune" with Some path -> path | None -> raise (Rejected ("dune-rules","dune")) in
  let output, input = Unix.pipe ~cloexec:true () in
  let null = Unix.openfile Filename.null [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
  let pid = Fun.protect ~finally:(fun () -> Unix.close input; Unix.close null) (fun () ->
    Unix.create_process dune (Array.of_list ("dune" :: "rules" :: "--root" :: root :: args)) null input Unix.stderr) in
  let text = Fun.protect ~finally:(fun () -> Unix.close output) (fun () ->
    In_channel.input_all (Unix.in_channel_of_descr output)) in
  require "dune-rules" "dune rules" (snd (Unix.waitpid [] pid) = Unix.WEXITED 0);
  text

(* Each gate rule's action, as Dune expands it from the pinned dune file:
   (chdir DIR (with-stdout-to policy.checked (run PROGRAM --library ...))). *)
let gate_actions text =
  List.filter_map (function
    | List fields -> List.find_map (function
        | List [Atom "action"; List [Atom "chdir"; Atom directory;
            List [Atom "with-stdout-to"; Atom "policy.checked"; List (Atom "run" :: Atom program :: args)]]] ->
            Some (directory, program, List.map (function Atom arg -> arg | List _ -> raise (Rejected ("gate-rule",directory))) args)
        | _ -> None) fields
    | Atom _ -> None) (parse_sexp ~rule:"gate-rule" ~path:"dune rules" text)

(* Rerun one gate's verification with this executable, in the gate's build
   directory and with the variables Dune gives the action. Only the
   argument shape is checked here: the rerun itself requires a valid
   library name, a build root equal to the build context, the root's pin
   manifest and the pins, and each allowed path must name an interface or
   native object; which facades a gate allows is set by its pinned dune
   file, so review of the pins is the control for that set. *)
let rerun ~root ~context (directory, _program, args) =
  require "gate-rule" directory (match args with
    | "--library" :: _ :: "--build-root" :: _ :: "--inputs" :: _ :: "--compiler" :: _ :: allowed ->
        List.for_all (fun path -> Filename.check_suffix path ".cmi" || Filename.check_suffix path ".cmx") allowed
    | _ -> false);
  let cwd = root / directory in
  require "gate-rule" directory
    (String.starts_with ~prefix:(context ^ "/") (normalize cwd) && Sys.file_exists (cwd / "policy.checked"));
  let env = Array.append (Unix.environment ())
      [| "OCAMLPARAM=" ^ fixed_ocamlparam; "DUNE_SOURCEROOT=" ^ root; "INSIDE_DUNE=" ^ context |] in
  match Unix.fork () with
  | 0 ->
      (try
         Unix.chdir cwd;
         Unix.dup2 ~cloexec:false (Unix.openfile Filename.null [Unix.O_WRONLY] 0) Unix.stdout;
         Unix.execve (self ()) (Array.of_list ("framework-policy" :: args)) env
       with _ -> Unix._exit 1)
  | pid -> require "gate-artifacts" directory (snd (Unix.waitpid [] pid) = Unix.WEXITED 0)

let after_build root paths =
  let context = root / "_build/default" in
  require "missing-build" "_build/default" (Sys.file_exists context);
  (* Every pinned library directory with a gate stamp, and at least the
     two the root dune file binds to the install. *)
  let gated = List.filter_map (fun path ->
    if Filename.check_suffix path "/dune" then
      let directory = Filename.dirname path in
      if Sys.file_exists (context / directory / "policy.checked") then Some directory else None
    else None) paths in
  List.iter (fun directory -> require "missing-gate" (directory / "policy.checked") (List.mem directory gated))
    required_gates;
  require "missing-gate" "policy-gates.stamp" (Sys.file_exists (context / "policy-gates.stamp"));
  let actions = gate_actions (run_dune root (List.map (fun directory -> directory / "policy.checked") gated)) in
  List.iter (fun directory ->
    require "gate-rule" directory
      (List.length (List.filter (fun (dir,_,_) -> dir = "_build/default" / directory) actions) = 1)) gated;
  (* Secondary signals over post-build state, which a reviewed build file
     could have changed: every gate's verification rerun by this
     executable, then a gate program Dune resolved to anything other than
     this executable, or a local executable named like the checker. *)
  List.iter (rerun ~root ~context) actions;
  List.iter (fun (directory, program, _) ->
    require "checker-substituted" directory
      (not (Filename.is_relative program) && normalize (Unix.realpath program) = self ())) actions;
  (* Only an absent install bin directory is skipped; one that cannot be
     listed (any other error) is refused, never skipped. *)
  let bin = "_build/install/default/bin" in
  match Unix.lstat (root / bin) with
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()
  | exception Unix.Unix_error _ -> raise (Rejected ("checker-substituted", bin))
  | _ ->
      (match lowercase_entries (root / bin) with
       | names -> require "checker-substituted" (bin / "framework-policy")
                    (not (List.mem "framework-policy" names))
       | exception Sys_error _ -> raise (Rejected ("checker-substituted", bin)))

let quote = Filename.quote

(* Write policy-inputs.b2 for the tree as it is: the generator's required
   set, every build file and tools/ file the walk finds and every root
   .opam and .opam.locked file. The same walk refuses symbolic links and
   cram tests, a root "opam" file or directory and a dune-project without
   "(cram disable)" are refused, a path that cannot be pinned (a nested dune-project or
   dune-file) is refused, and every pinned path must appear exactly in its
   directory listing, so a manifest is written only for a tree verify-inputs
   can accept on these rules. The new manifest replaces the old one by
   rename; an existing staged manifest is refused ("stale-manifest"). *)
let pin root =
  let staged_name = "." ^ pin_manifest ^ ".new" in
  let staged = root / staged_name in
  (* A staged manifest left by an interrupted run is never overwritten. *)
  require "stale-manifest" staged_name (not (present staged));
  opam_inputs root;
  let found = build_inputs root in
  cram_disabled root;
  let paths = List.sort_uniq String.compare
      (deliverable_pins @ files root ".opam" @ files root lock_suffix @ List.map input_path found) in
  let lines = List.map (fun path ->
    require "build-input-pin" path (pinned_path path && listed root path);
    Printf.sprintf "%s  %s\n" (Digest.BLAKE512.to_hex (Digest.BLAKE512.file (root / path))) path) paths in
  let channel = open_out_gen [Open_wronly; Open_creat; Open_excl; Open_binary] 0o644 staged in
  match
    Fun.protect ~finally:(fun () -> close_out_noerr channel) (fun () ->
      List.iter (output_string channel) lines; close_out channel);
    Unix.rename staged (root / pin_manifest)
  with
  | () -> ()
  | exception error -> (try Sys.remove staged with Sys_error _ -> ()); raise error

let pin_inputs argv =
  let root = match argv with
    | [] -> None
    | ["--root"; dir] when not (String.starts_with ~prefix:"-" dir) -> Some dir
    | _ -> usage () in
  try
    let root = normalize (Unix.realpath (Option.value ~default:(Sys.getcwd ()) root)) in
    pin root;
    print_endline "ok";
    print_endline "Review every pinned file before committing policy-inputs.b2: the pins bind only through that review."
  with
  | Rejected (rule,path) -> Printf.eprintf "%s: %s\n" rule path; exit 1
  | Out_of_memory | Stack_overflow as error -> raise error
  | _ -> prerr_endline "pin-inputs: invalid or unreadable application tree"; exit 1

let run argv =
  let rec options root after = function
    | "--root" :: dir :: rest when root = None && not (String.starts_with ~prefix:"-" dir) ->
        options (Some dir) after rest
    | "--after-build" :: rest when not after -> options root true rest
    | [] -> root, after
    | _ -> usage () in
  let root, after = options None false argv in
  try
    let root = normalize (Unix.realpath (Option.value ~default:(Sys.getcwd ()) root)) in
    let paths = inputs root in
    let packages = String.concat "," (packages root) in
    if after then begin
      after_build root paths;
      print_endline "ok";
      Printf.printf "Install or ship only this build, for example: (cd %s && dune install %s)\n"
        (quote root) (String.concat " " (String.split_on_char ',' packages))
    end else begin
      require "stale-build" "_build" (not (present (root / "_build")));
      print_endline "ok";
      Printf.printf "Build: (cd %s && dune build -p %s --cache=disabled)\n" (quote root) packages;
      Printf.printf "Then: framework-policy verify-inputs --after-build --root %s\n" (quote root)
    end
  with
  | Rejected (rule,path) -> Printf.eprintf "%s: %s\n" rule path; exit 1
  | Out_of_memory | Stack_overflow as error -> raise error
  | _ -> prerr_endline "verify-inputs: invalid or unreadable application tree"; exit 1

(* Local iteration may reuse _build. This is only a source preflight, never
   the clean-build and artifact checks required by verify-inputs. *)
let check_development_inputs () =
  try ignore (inputs (Unix.realpath "."))
  with
  | Rejected (rule,path) -> Printf.eprintf "%s: %s\n" rule path; exit 1
  | Out_of_memory | Stack_overflow as error -> raise error
  | _ -> prerr_endline "check-development-inputs: unreadable application tree"; exit 1
