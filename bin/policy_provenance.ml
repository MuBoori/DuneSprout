(* Verify the ordinary library inputs from one trusted Dune build context. *)
module Members = Map.Make (String)

exception Rejected of string * string

let require rule path matches = if not matches then raise (Rejected (rule,path))
let ( / ) = Filename.concat

let normalize path =
  let rec segments acc = function
    | [] -> "/" ^ String.concat "/" (List.rev acc)
    | ("" | ".") :: rest -> segments acc rest
    | ".." :: rest -> segments (match acc with [] -> [] | _ :: tail -> tail) rest
    | item :: rest -> segments (item :: acc) rest in
  segments [] (String.split_on_char '/' path)

let absolute root path =
  let workspace = "/workspace_root/" in
  if path = "/workspace_root" then root
  else if String.starts_with ~prefix:workspace path then
    normalize (root / String.sub path (String.length workspace) (String.length path - String.length workspace))
  else normalize (if Filename.is_relative path then root / path else path)

let files dir suffix =
  Sys.readdir dir |> Array.to_list |> List.filter (fun name -> Filename.check_suffix name suffix)

let index rule path key entries =
  List.fold_left (fun members entry ->
    let name = key entry in
    require rule path (not (Members.mem name members));
    Members.add name entry members) Members.empty entries

let own_crc unit imports = Option.join (List.assoc_opt unit imports)

let present path = match Unix.lstat path with
  | _ -> true
  | exception Unix.Unix_error (Unix.ENOENT,_,_) -> false

(* Build-environment inputs that can change native compilation without
   changing a reviewed file. Dune exports DUNE_SOURCEROOT (the source
   workspace root) and INSIDE_DUNE (the build context root) to actions;
   the gate requires both and requires the context root to be the build
   root, so the application is the Dune workspace root. Dune does not key
   compilations on an external OCAMLPARAM, so refusing it here could not
   stop a later build from reusing objects compiled under it; instead the
   reviewed root dune file fixes OCAMLPARAM to "_" (no parameter) for every
   action through env-vars, and the gate requires exactly that value. Dune
   does not include env-vars values in compile rule keys either, so objects
   compiled earlier under another value (a transient edit of the root dune
   file) are reused from _build or the cache without this gate seeing it:
   deliverable builds start from an empty _build without a shared cache. A
   set DUNE_WORKSPACE is refused, and so is a dune-workspace file in the
   source root (any letter case: Dune tests for the root's file by name, so
   a case-insensitive file system resolves "Dune-workspace") or an entry
   named exactly dune-workspace in an ancestor (Dune finds an ancestor root
   by directory listing and ignores other spellings there). This is defence
   in depth only: a root workspace file can replace this checker, so the
   out-of-band verify-inputs command is the control. Return the source
   root. *)
let fixed_ocamlparam = "_"

let workspace_name = "dune-workspace"

let has_entry directory name = Array.mem name (Sys.readdir directory)

let root_workspace directory =
  Array.exists (fun name -> String.lowercase_ascii name = workspace_name) (Sys.readdir directory)

(* An unreadable ancestor falls back to a lookup, which a case-insensitive
   file system also resolves for other spellings (fail closed). *)
let ancestor_workspace directory =
  match has_entry directory workspace_name with
  | found -> found
  | exception Sys_error _ -> present (directory / workspace_name)

let build_environment root =
  require "ocamlparam" "OCAMLPARAM" (Sys.getenv_opt "OCAMLPARAM" = Some fixed_ocamlparam);
  require "dune-workspace-variable" "DUNE_WORKSPACE" (Sys.getenv_opt "DUNE_WORKSPACE" = None);
  let variable name = match Sys.getenv_opt name with
    | Some path when path <> "" && not (Filename.is_relative path) -> normalize path
    | Some _ | None -> raise (Rejected ("build-context",name)) in
  let source = variable "DUNE_SOURCEROOT" and context = variable "INSIDE_DUNE" in
  let rec ancestors dir =
    let parent = Filename.dirname dir in
    if parent <> dir then begin
      require "dune-workspace" (parent / workspace_name) (not (ancestor_workspace parent));
      ancestors parent
    end in
  require "dune-workspace" (source / workspace_name) (not (root_workspace source));
  ancestors source;
  ancestors (normalize (Unix.realpath source));
  require "build-context" root (Unix.realpath context = Unix.realpath root);
  source

let pin_manifest = "policy-inputs.b2"

let lowercase_hex text =
  String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) text

let segment name = name <> "" && name <> "." && name <> ".." &&
  String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' -> true | _ -> false) name

let root_package path =
  Filename.check_suffix path ".opam" && segment (Filename.chop_suffix path ".opam")

(* The generator writes a root "<package>.opam.locked" that records the
   switch the reviewed toolchain is provisioned from; it is pinned too. *)
let lock_suffix = ".opam.locked"

let root_lock path =
  Filename.check_suffix path lock_suffix && segment (Filename.chop_suffix path lock_suffix)

(* The generated bootstrap/dune runs a program built from tools/ during the
   build, so every file under tools/ is a build input and must be pinned. *)
let tool_directory = "tools"

let tool_segment name = name <> "" && name <> "." && name <> ".." &&
  String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' | '.' -> true | _ -> false) name

let tool_path path = match String.split_on_char '/' path with
  | directory :: (_ :: _ as rest) -> directory = tool_directory && List.for_all tool_segment rest
  | _ -> false

let pinned_path path =
  path = "dune" || path = "dune-project" || root_package path || root_lock path || tool_path path ||
  (Filename.check_suffix path "/dune" &&
   List.for_all segment (String.split_on_char '/' (Filename.chop_suffix path "/dune")))

let required_pins = ["bootstrap/dune"; "config/dune"; "dune"; "dune-project"]

(* Reviewed build-input pins (policy-02 Amendment 8). policy-inputs.b2 in
   the application root lists "<BLAKE2b-512 hex>  <path>" lines (b2sum
   format) in strictly increasing path order: the root dune file,
   dune-project, every root .opam file (each defines a package whose
   libraries can shadow installed ones), every root .opam.locked file
   and the dune file of each gated
   ordinary library and of each directory that requests the gates, and
   every file under tools/. Every
   listed file must match its digest; the generator's fixed set (the root
   dune file, dune-project, bootstrap/dune, config/dune), this library's
   own dune file and every root .opam and .opam.locked file must be
   listed; every other
   build file and tools/ file of the tree must be listed too
   (build_inputs, unpinned_build_inputs); and no directory
   between the root and a listed directory may hold an entry named exactly
   "dune" (its env stanza would change that library's flags). Dune reads
   only that exact name, so the entry is matched by directory listing, not
   by a lookup that a case-insensitive file system would also resolve for
   an ignored "Dune". For the same reason every component of each listed
   path must appear exactly in its directory's listing before the file is
   read: otherwise "bootstrap/Dune", which Dune ignores, would satisfy the
   pin of "bootstrap/dune". Return the listed paths. *)

(* Every component of [path] appears exactly in its parent's listing. *)
let listed source path =
  let rec components directory = function
    | [] -> true
    | name :: rest ->
        (match Sys.readdir (if directory = "" then source else source / directory) with
         | names -> Array.mem name names
         | exception Sys_error _ -> false) &&
        components (if directory = "" then name else directory / name) rest in
  components "" (String.split_on_char '/' path)

(* Verify the manifest in [source] against the tree; [required] lists the
   paths it must contain besides every root .opam and .opam.locked file. Shared with the
   out-of-band verify-inputs command. *)
let check_pins ~source ~required =
  let text = In_channel.with_open_bin (source / pin_manifest) In_channel.input_all in
  let lines = String.split_on_char '\n' text in
  require "build-input-pin" pin_manifest
    (text <> "" && List.nth lines (List.length lines - 1) = "");
  let entries = List.filteri (fun index _ -> index < List.length lines - 1) lines |> List.map (fun line ->
    let width = 128 in
    require "build-input-pin" pin_manifest
      (String.length line > width + 2 && String.sub line width 2 = "  " &&
       lowercase_hex (String.sub line 0 width));
    let path = String.sub line (width + 2) (String.length line - width - 2) in
    require "build-input-pin" pin_manifest (pinned_path path);
    path,String.sub line 0 width) in
  let paths = List.map fst entries in
  require "build-input-pin" pin_manifest
    (List.sort_uniq String.compare paths = paths &&
     List.for_all (fun path -> List.mem path paths) required);
  List.iter (fun (path,digest) ->
    require "build-input-pin" path (listed source path);
    require "build-input-pin" path
      (Digest.BLAKE512.to_hex (Digest.BLAKE512.file (source / path)) = digest)) entries;
  require "build-input-pin" pin_manifest
    (List.for_all (fun name -> List.mem name paths) (files source ".opam" @ files source lock_suffix));
  List.iter (fun path ->
    let rec between directory =
      if directory <> "." then begin
        require "intermediate-dune" (directory / "dune") (not (has_entry (source / directory) "dune"));
        between (Filename.dirname directory)
      end in
    if Filename.check_suffix path "/dune" then
      between (Filename.dirname (Filename.dirname path))) paths;
  paths

(* Every Dune build file of the source tree, and every file under tools/
   (the sources of the build-time programs the generated bootstrap/dune
   runs), must be pinned (policy-02 Amendment 8): any of them can run code
   during the build, for example a rule action or a local public executable
   that shadows "framework-policy" for every gate. Dune 3.25 reads the
   entries named exactly "dune", "dune-file" (under
   accept_alternative_dune_file_name) and "dune-project" in every directory
   of the tree except _build and directories whose names start with "." or
   "_" (verified: an invalid dune file there is not read), unless a dune file
   names them in (dirs), (subdir) or (vendored_dirs) or pulls a file in with
   (include); those dune files are themselves pinned and reviewed. Nested
   "dune-project" and "dune-file" entries cannot be pinned (pinned_path), so
   they are always refused.

   Dune follows symbolic links, and it resolves them only when it scans the
   tree, after it has created _build: a link through _build dangles before
   the build and reaches an ignored directory during it. Generated
   applications need no symbolic link, so every entry this walk considers
   (everything outside ignored directories, and everything under tools/) is
   examined with lstat and any symbolic link is refused ("symlink"). Build
   files and tools/ files must be regular files and a root "tools" entry a
   directory ("build-input-kind"), and an entry that cannot be listed or
   examined is refused ("build-tree"), never skipped. The source root
   itself is resolved once by the caller (verify-inputs uses its real path;
   the gate uses Dune's source root); the walk then checks every path
   component below it.

   Under (lang dune 3.0) and later Dune runs every "*.t" file and every
   "*.t" directory's run.t as a cram test (shell commands) on dune runtest
   unless dune-project disables cram. The generated, pinned dune-project
   has (cram disable) (verified with Dune 3.25: a planted test then does
   not run); as defence in depth any entry this walk considers whose name
   ends in ".t" in any letter case, file or directory, is refused
   ("cram-test"), and so is any such file (not directory) whose name starts
   with "." or "_": Dune skips those directories but still runs such a file.
   Return the build files and tools/ files in walk order. *)
let build_file_names = ["dune"; "dune-file"; "dune-project"]

type build_input = Build_file of string | Build_tool of string

let input_path = function Build_file path | Build_tool path -> path

let cram_test name = Filename.check_suffix (String.lowercase_ascii name) ".t"

let build_inputs source =
  let kind path absolute = match Unix.lstat absolute with
    | {Unix.st_kind; _} -> st_kind
    | exception Unix.Unix_error _ -> raise (Rejected ("build-tree", path)) in
  let rec walk relative ~tools found =
    let directory = if relative = "" then source else source / relative in
    let names = match Sys.readdir directory with
      | names -> names
      | exception Sys_error _ -> raise (Rejected ("build-tree", if relative = "" then "." else relative)) in
    Array.to_list names |> List.sort String.compare
    |> List.fold_left (fun found name ->
      let path = if relative = "" then name else relative / name in
      let build_file = List.mem name build_file_names in
      if not (tools || build_file) && (name.[0] = '.' || name.[0] = '_') then begin
        (* Dune ignores such directories, but runs a cram file with such
           a name (".x.t", "_x.t") in a directory it reads (verified with
           Dune 3.25 when cram is enabled). *)
        if cram_test name then
          (match kind path (directory / name) with
           | Unix.S_DIR -> ()
           | Unix.S_REG | Unix.S_LNK | Unix.S_CHR | Unix.S_BLK | Unix.S_FIFO | Unix.S_SOCK ->
               raise (Rejected ("cram-test", path)));
        found
      end else
        let kind = kind path (directory / name) in
        require "symlink" path (kind <> Unix.S_LNK);
        require "cram-test" path (not (cram_test name));
        require "build-input-kind" path (path <> tool_directory || kind = Unix.S_DIR);
        match kind, build_file with
        | Unix.S_LNK, _ -> raise (Rejected ("symlink", path))
        | Unix.S_REG, true -> Build_file path :: found
        | (Unix.S_DIR | Unix.S_CHR | Unix.S_BLK | Unix.S_FIFO | Unix.S_SOCK), true ->
            raise (Rejected ("build-input-kind", path))
        | Unix.S_DIR, false -> walk path ~tools:(tools || path = tool_directory) found
        | Unix.S_REG, false when tools -> Build_tool path :: found
        | (Unix.S_CHR | Unix.S_BLK | Unix.S_FIFO | Unix.S_SOCK), false when tools ->
            raise (Rejected ("build-input-kind", path))
        | (Unix.S_REG | Unix.S_CHR | Unix.S_BLK | Unix.S_FIFO | Unix.S_SOCK), false -> found) found in
  List.rev (walk "" ~tools:false [])

let unpinned_build_inputs inputs pinned =
  List.iter (function
    | Build_file path -> require "unpinned-build-file" path (List.mem path pinned)
    | Build_tool path -> require "unpinned-build-tool" path (List.mem path pinned)) inputs

(* A minimal S-expression reader for "dune rules" output and the pinned
   dune-project: atoms, quoted strings whose only escapes are backslash
   followed by n, t, a double quote or a backslash, lists and line
   comments. Anything else Dune's lexer reads differently is refused as
   (rule, path): other escapes (so block strings, which start with a
   double quote, a backslash and a bar or greater-than sign), and an atom
   starting with "#;" (datum comment) or "#|" (block comment).
   Unbalanced input is refused. *)
type sexp = Atom of string | List of sexp list

let parse_sexp ~rule ~path text =
  let length = String.length text and position = ref 0 in
  let invalid () = raise (Rejected (rule, path)) in
  let rec skip () =
    if !position < length then match text.[!position] with
      | ' ' | '\n' | '\t' | '\r' -> incr position; skip ()
      | ';' -> while !position < length && text.[!position] <> '\n' do incr position done; skip ()
      | _ -> () in
  let rec value () =
    skip ();
    if !position >= length then invalid ();
    match text.[!position] with
    | '(' -> incr position; items []
    | ')' -> invalid ()
    | '"' ->
        incr position;
        let buffer = Buffer.create 32 in
        let rec quoted () =
          if !position >= length then invalid ();
          let c = text.[!position] in incr position;
          if c = '"' then Atom (Buffer.contents buffer)
          else if c = '\\' then begin
            if !position >= length then invalid ();
            let e = text.[!position] in incr position;
            Buffer.add_char buffer (match e with 'n' -> '\n' | 't' -> '\t' | '"' | '\\' -> e | _ -> invalid ());
            quoted ()
          end else (Buffer.add_char buffer c; quoted ()) in
        quoted ()
    | '#' when !position + 1 < length && (text.[!position + 1] = ';' || text.[!position + 1] = '|') ->
        invalid ()
    | _ ->
        let start = !position in
        while !position < length && not (String.contains " \n\t\r();\"" text.[!position]) do incr position done;
        Atom (String.sub text start (!position - start))
  and items acc =
    skip ();
    if !position >= length then invalid ();
    if text.[!position] = ')' then (incr position; List (List.rev acc)) else items (value () :: acc) in
  let rec all acc = skip (); if !position >= length then List.rev acc else all (value () :: acc) in
  all []

(* The pinned dune-project must disable cram (rule "cram-enabled"): under
   (lang dune 3.20) Dune otherwise runs every "*.t" file and "*.t/run.t"
   as shell commands on dune runtest, and the walk's "cram-test" refusal is
   defence in depth. The file is read as S-expressions, as Dune reads it,
   so a "(cram disable)" line inside a multi-line string does not count;
   fail closed: exactly one top-level form "(cram disable)" and no other
   top-level form whose head is "cram" in any letter case (a later
   "(cram enable)" is refused), and a file the reader refuses (a datum or
   block comment, a block string, an unknown escape, unbalanced
   parentheses) is refused as "cram-enabled". *)
let cram_disabled source =
  let text = In_channel.with_open_bin (source / "dune-project") In_channel.input_all in
  let cram = List.filter (function
    | List (Atom head :: _) -> String.lowercase_ascii head = "cram"
    | List (List _ :: _) | List [] | Atom _ -> false)
    (parse_sexp ~rule:"cram-enabled" ~path:"dune-project" text) in
  require "cram-enabled" "dune-project" (cram = [List [Atom "cram"; Atom "disable"]])

let verify_pins ~root ~source ~cwd inputs =
  require "build-input-pin" inputs (normalize inputs = root / pin_manifest);
  let relative = if cwd = root then "" else String.sub cwd (String.length root + 1)
      (String.length cwd - String.length root - 1) in
  let own = if relative = "" then "dune" else relative ^ "/dune" in
  let paths = check_pins ~source ~required:(own :: required_pins) in
  cram_disabled source;
  paths

(* With pins, an allowed interface or native object resolved inside the
   source tree (a local library, for example a nested project that shadows
   an installed facade package) is refused unless it is in the object
   directory of a library whose dune file is pinned: an upstream gated
   library. Approved facades must resolve outside the tree. Both the
   selected and the real path are checked. *)
let allowed_locations ~root ~source ~cwd ~pinned allowed_cmis =
  let inside base path = path = base || String.starts_with ~prefix:(base ^ "/") path in
  let check ~root ~source path =
    if inside root path then begin
      let relative = String.sub path (String.length root) (String.length path - String.length root) in
      let objects = Filename.dirname (Filename.dirname relative) in
      let kind = Filename.basename (Filename.dirname relative) in
      let objs = Filename.basename objects in
      let directory = Filename.dirname objects in
      let own = if directory = "/" then "dune" else
          String.sub directory 1 (String.length directory - 1) ^ "/dune" in
      require "allowed-location" path
        ((kind = "byte" || kind = "native") && String.length objs > 6 && objs.[0] = '.' &&
         Filename.check_suffix objs ".objs" && List.mem own pinned)
    end else require "allowed-location" path (not (inside source path)) in
  let real_root = normalize (Unix.realpath root) and real_source = normalize (Unix.realpath source) in
  List.iter (fun path ->
    let selected = absolute cwd path in
    check ~root ~source selected;
    check ~root:real_root ~source:real_source (normalize (Unix.realpath selected))) allowed_cmis

let check_source ~compiler ~root ~stdlib ~visible ~hidden ~interface source =
  let args = [compiler; "-i"; "-nocwd"; "-alias-deps"; "-w"; "+8+74"; "-warn-error"; "+8+74";
              "-strict-sequence"; "-strict-formats"] @
    List.concat_map (fun dir -> ["-I"; dir]) (List.filter (fun dir -> dir <> root && dir <> stdlib) visible) @
    List.concat_map (fun dir -> ["-H"; dir]) hidden @
    [if interface then "-intf" else "-impl"; source] in
  let null = Unix.openfile Filename.null [Unix.O_RDWR;Unix.O_CLOEXEC] 0 in
  let pid = Fun.protect ~finally:(fun () -> Unix.close null) (fun () ->
    Unix.create_process_env compiler (Array.of_list args) [||] null null null) in
  require "ordinary-typecheck" source (snd (Unix.waitpid [] pid) = Unix.WEXITED 0)

let inspect ~compiler ~root ~allowed ~allow_roots ~siblings ~interface ~unit ~crc ~imports ~source artifact =
  let info = Cmt_format.read_cmt artifact in
  let valid_kind = match interface, info.cmt_annots with
    | true,Cmt_format.Interface _ | false,Cmt_format.Implementation _ -> true
    | _ -> false in
  require "annotation-kind" artifact valid_kind;
  require "annotation-unit" artifact (info.cmt_modname = unit &&
    own_crc unit info.cmt_imports = Some crc);
  require "annotation-source" artifact
    (absolute root info.cmt_builddir = root &&
     Option.map (absolute root) info.cmt_sourcefile = Some source &&
     info.cmt_source_digest = Some (Digest.BLAKE128.file source));
  (* The checked typed tree saw only interfaces the linked bytecode object
     (and hence the native object) also imports, with the same CRCs. *)
  if not interface then
    require "annotation-imports" artifact (List.for_all (fun import -> List.mem import imports) info.cmt_imports);
  require "annotation-compiler" artifact
    (Array.length info.cmt_args > 0 && List.mem (Filename.basename info.cmt_args.(0)) ["ocamlc";"ocamlc.opt"]);
  let stdlib = normalize Config.standard_library in
  let visible = List.map (absolute root) info.cmt_loadpath.visible in
  let hidden = List.map (absolute root) info.cmt_loadpath.hidden in
  require "ordinary-dependency" source (List.for_all (fun dir ->
    dir = root || dir = stdlib || List.mem dir allowed) visible);
  if List.mem root visible then require "ordinary-dependency" source (files root ".cmi" = []);
  let policy = if interface then Framework_policy.Policy.check_cmti else Framework_policy.Policy.check_cmt in
  (match policy ~build_root:root ~allow_roots ~siblings artifact with
   | Ok [] -> ()
   | Ok (violation :: _) -> raise (Rejected (violation.rule,source))
   | Error _ -> raise (Rejected ("policy-resolution",artifact)));
  check_source ~compiler ~root ~stdlib ~visible ~hidden ~interface source

let valid_stem name =
  String.length name > 0 && name.[0] >= 'a' && name.[0] <= 'z' &&
  String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' -> true | _ -> false) name

let verify ~library ~build_root ~inputs ~compiler allowed_cmis =
  let cwd = normalize (Sys.getcwd ()) in
  let root = absolute cwd build_root in
  let compiler = absolute cwd compiler in
  let source_root = build_environment root in
  let source suffix = files cwd suffix |> List.map Filename.chop_extension in
  let named_sources stems = index "source-membership" cwd String.capitalize_ascii stems in
  require "library-name" cwd (valid_stem library && (cwd = root || String.starts_with ~prefix:(root ^ "/") cwd));
  Option.iter (fun inputs ->
    let found = build_inputs source_root in
    let pinned = verify_pins ~root ~source:source_root ~cwd (absolute cwd inputs) in
    allowed_locations ~root ~source:source_root ~cwd ~pinned allowed_cmis;
    (* Defence in depth: a substituted checker skips this, so the
       out-of-band verify-inputs refuses symbolic links and unpinned build
       inputs before the deliverable build. *)
    unpinned_build_inputs found pinned) inputs;
  let implementations = named_sources (source ".ml") in
  let interfaces = named_sources (source ".mli") in
  require "source-membership" cwd (not (Members.is_empty implementations) &&
    Members.for_all (fun name stem -> valid_stem stem && Members.mem name implementations) interfaces &&
    Members.for_all (fun _ stem -> valid_stem stem) implementations);
  let units = Members.bindings implementations |> List.map fst in
  let members = match Framework_policy.Link_provenance.members ~directory:cwd ~library ~units with
    | Ok members -> members
    | Error error -> raise (Rejected (error.rule,error.path)) in
  let objects = cwd / ("." ^ library ^ ".objs") in
  let byte_dir = objects / "byte" and native_dir = objects / "native" in
  let allowed = byte_dir :: native_dir :: List.concat_map (fun path ->
    let selected = absolute cwd path in
    [Filename.dirname selected; Filename.dirname (Unix.realpath selected)]) allowed_cmis in
  (* The reviewed visible CMIs (approved facades, upstream ordinary
     libraries) are also the only extra roots the policy accepts. *)
  let allow_roots = List.filter_map (fun path ->
    if Filename.check_suffix path ".cmi" then begin
      let root = String.capitalize_ascii (Filename.chop_suffix (Filename.basename path) ".cmi") in
      require "allowed-root" path (Framework_policy.Policy.approvable_root root);
      Some root
    end else None) allowed_cmis in
  let exact_annotations suffix expected =
    let actual = files byte_dir suffix |> List.map Filename.chop_extension in
    require "annotation-membership" byte_dir
      (List.sort String.compare actual = List.sort String.compare expected) in
  exact_annotations ".cmt" (List.map snd (Members.bindings implementations));
  (* Policy siblings are exactly the library members (Link_provenance has
     already required the byte directory's .cmi files to be exactly these
     units), never whatever the directory contains. A member that is not an
     approvable root is not offered as a sibling (fail closed): a reserved
     name is refused by its own reserved-module-name check, and references
     to any other such member are unapproved-module. *)
  let siblings = List.filter Framework_policy.Policy.approvable_root units in
  exact_annotations ".cmti" (List.map snd (Members.bindings interfaces));
  List.iter (fun {Framework_policy.Link_provenance.unit; crc; imports} ->
    let stem = Members.find unit implementations in
    let scan ~interface source artifact =
      inspect ~compiler ~root ~allowed ~allow_roots ~siblings ~interface ~unit ~crc ~imports ~source artifact in
    Option.iter (fun name ->
      scan ~interface:true (cwd / (name ^ ".mli")) (byte_dir / (name ^ ".cmti")))
      (Members.find_opt unit interfaces);
    scan ~interface:false (cwd / (stem ^ ".ml")) (byte_dir / (stem ^ ".cmt"))) members

let run ~library ~build_root ~inputs ~compiler allowed_cmis =
  try verify ~library ~build_root ~inputs ~compiler allowed_cmis; print_endline "ok"
  with
  | Rejected (rule,path) ->
      (* Source-relative paths are printed whole; absolute build paths by
         their last component. *)
      Printf.eprintf "%s: %s\n" rule (if Filename.is_relative path then path else Filename.basename path);
      exit 1
  | Out_of_memory | Stack_overflow as error -> raise error
  | _ -> prerr_endline "policy-artifact: invalid or missing compiler input"; exit 1
