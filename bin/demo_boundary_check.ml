(* Verify the inputs projected by one Dune context, before accepting its ordinary
   compiler artifacts. Paths in the reviewed inventory are build-root relative. *)
module Set = Set.Make (String)
module Json = Yojson.Safe.Util

exception Rejected of string * string

let safe_char = function
  | 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' | '.' | '/' -> true
  | _ -> false

let reject rule path =
  let safe = Filename.is_relative path && String.for_all safe_char path &&
             not (List.mem ".." (String.split_on_char '/' path)) in
  raise (Rejected (rule, if safe && path <> "" then path else "input"))

let require rule path ok = if not ok then reject rule path
let ( / ) = Filename.concat

let normalize path =
  let rec step acc = function
    | [] -> "/" ^ String.concat "/" (List.rev acc)
    | ("" | ".") :: rest -> step acc rest
    | ".." :: rest -> step (match acc with [] -> [] | _ :: xs -> xs) rest
    | part :: rest -> step (part :: acc) rest in
  step [] (String.split_on_char '/' path)

let absolute base path = normalize (if Filename.is_relative path then base / path else path)
let exact rule expected actual =
  let set xs = List.fold_left (fun seen path ->
    require rule path (not (Set.mem path seen)); Set.add path seen) Set.empty xs in
  let a = set expected and b = set actual in
  let diff = Set.union (Set.diff a b) (Set.diff b a) in
  if not (Set.is_empty diff) then reject rule (Set.min_elt diff)

let groups args =
  let rec take acc = function
    | [] -> List.rev acc, []
    | flag :: _ as rest when String.starts_with ~prefix:"--" flag -> List.rev acc, rest
    | x :: xs -> take (x :: acc) xs in
  let rec read acc = function
    | [] -> List.rev acc
    | key :: xs ->
        let values, rest = take [] xs in read ((key, values) :: acc) rest in
  read [] args

let sha256 path = Digestif.SHA256.(to_hex (digest_string (In_channel.with_open_bin path In_channel.input_all)))
let is_ml path = Filename.check_suffix path ".ml"
let is_mli path = Filename.check_suffix path ".mli"
let unit_name path =
  let name = Filename.basename path |> Filename.remove_extension in
  require "module-name" path (String.length name > 0 && name.[0] >= 'a' && name.[0] <= 'z' &&
    String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' -> true | _ -> false) name &&
    String.lowercase_ascii name <> "demo_controllers");
  String.capitalize_ascii name

let check_header ~root ~unit ~src ~kind artifact =
  let rule suffix = (match kind with `Interface -> "cmti-" | `Implementation -> "cmt-") ^ suffix in
  let info = try Cmt_format.read_cmt (root / artifact) with
    | Out_of_memory | Stack_overflow as error -> raise error
    | _ -> reject (rule "header") artifact in
  require (rule "unit") artifact (info.cmt_modname = unit);
  require (rule "builddir") artifact (info.cmt_builddir = "/workspace_root" ||
    normalize info.cmt_builddir = root);
  require (rule "source") artifact (Option.fold ~none:false ~some:(fun source ->
    absolute root source = root / src) info.cmt_sourcefile);
  require "source-digest" src (info.cmt_source_digest = Some (Digest.BLAKE128.file (root / src)));
  (match kind, info.cmt_annots with
   | `Implementation, Implementation _ | `Interface, Interface _ -> ()
   | `Implementation, _ -> reject (rule "implementation") artifact
   | `Interface, _ -> reject (rule "interface") artifact);
  info

(* The gate rule names every reviewed CMI using a Dune library dependency.
   Workspace paths use the compiler's object directory. In a package-only
   build the same dependencies point to the selected installed library. *)
let library_directory ~cwd ~root ~workspace files =
  match files with
  | [] -> reject "library-cmi" workspace
  | first :: _ ->
      let selected = Filename.dirname first in
      let dir = if Filename.is_relative first then root / workspace else selected in
      let names = List.map (fun file ->
        let name = Filename.basename file in
        require "library-cmi" workspace (Filename.dirname file = selected && Filename.check_suffix name ".cmi");
        let cmi = dir / name in
        let info = Cmi_format.read_cmi cmi in
        require "library-cmi" workspace (info.cmi_name = String.capitalize_ascii (Filename.remove_extension name) &&
          (not (Filename.is_relative first) || sha256 cmi = sha256 (absolute cwd file)));
        name) files in
      let present = Sys.readdir dir |> Array.to_list |>
        List.filter (fun name -> Filename.check_suffix (String.lowercase_ascii name) ".cmi") in
      exact "library-cmi-membership" names present;
      dir

let check_visibility ~root ~self ~direct cmt info =
  let current = root and stdlib = normalize Config.standard_library in
  let allowed = current :: stdlib :: (root / self) :: direct in
  List.iter (fun dir -> require "visible-cmi" cmt (List.mem (absolute root dir) allowed))
    info.Cmt_format.cmt_loadpath.visible;
  if List.exists (fun dir -> absolute root dir = current) info.cmt_loadpath.visible then
    Array.iter (fun entry -> require "visible-cmi" cmt
      (not (Filename.check_suffix (String.lowercase_ascii entry) ".cmi"))) (Sys.readdir current)

(* Dune uses -no-alias-deps to bootstrap its generated wrapper. Retype
   ordinary source separately: the compiler must resolve even deferred
   aliases through the approved public directories. -i produces no artifacts. *)
let check_ordinary_source ~compiler ~root ~self ~direct ~hidden ~unit src =
  let visible = List.concat_map (fun dir -> ["-I"; dir]) ((root / self) :: direct) in
  let kind = if is_mli src then "-intf" else "-impl" in
  let args = [compiler; "-i"; "-nocwd"; "-alias-deps"; "-w"; "+8+74"; "-warn-error"; "+8+74";
              "-strict-sequence"; "-strict-formats"] @ visible @
    ["-H"; hidden; "-open"; "Demo_controllers"; "-o"; unit ^ ".cmo"; kind; root / src] in
  let null = Unix.openfile Filename.null [Unix.O_RDWR; Unix.O_CLOEXEC] 0 in
  let pid = Fun.protect ~finally:(fun () -> Unix.close null) (fun () ->
    Unix.create_process_env compiler (Array.of_list args) [||] null null null) in
  match snd (Unix.waitpid [] pid) with
  | Unix.WEXITED 0 -> ()
  | _ -> reject "ordinary-typecheck" src

let check_wrapper src names tree =
  let bindings = List.map (fun item -> match item.Typedtree.str_desc with
    | Tstr_module b ->
        require "wrapper-shape" src (List.for_all (fun a -> a.Parsetree.attr_name.txt = "ocaml.doc")
          b.mb_attributes && b.mb_expr.mod_attributes = []);
        (match b.mb_name.txt, b.mb_expr.mod_desc with
         | Some name, Tmod_ident (Path.Pident id, _) when Ident.persistent id &&
             Ident.name id = "Demo_controllers__" ^ name -> name
         | _ -> reject "wrapper-shape" src)
    | _ -> reject "wrapper-shape" src) tree.Typedtree.str_items in
  exact "wrapper-shape" names bindings

let main () =
  let options = groups (List.tl (Array.to_list Sys.argv)) in
  let verify_link = match List.assoc_opt "--verify-link" options with
    | Some [] -> true
    | None -> false
    | Some _ -> reject "arguments" "input" in
  let expected = ["--core-cmis"; "--http-cmis"; "--view-cmis"; "--owner-cmis"; "--compiler"; "--build-root"; "--layout"; "--demo"; "--project"; "--wrapper"; "--authored";
    "--ordinary-ml"; "--ordinary-mli"; "--root-ml"; "--ordinary-cmt"; "--ordinary-cmti"] in
  exact "arguments" (if verify_link then "--verify-link" :: expected else expected) (List.map fst options);
  let args key = List.assoc key options in
  let one key = match args key with [path] -> path | _ -> reject "arguments" "input" in
  let cwd = Sys.getcwd () in
  let compiler = absolute cwd (one "--compiler") in
  let root = absolute cwd (one "--build-root") in
  let rel path =
    let prefix = root ^ "/" and path = absolute cwd path in
    require "input-path" "input" (String.starts_with ~prefix path);
    String.sub path (String.length prefix) (String.length path - String.length prefix) in
  let paths key = List.map rel (args key) in
  let demo = rel (one "--demo") and project = rel (one "--project") in
  let controllers = demo / "controllers" in
  let self = controllers / ".demo_controllers.objs/byte" in
  let wrapper = rel (one "--wrapper") in
  require "configuration-path" demo (demo = "examples/demo" && project = "dune-project" &&
    wrapper = controllers / "demo_controllers.ml-gen" && rel (one "--layout") = "config/demo-boundary.json");
  let inventory = Yojson.Safe.from_file (one "--layout") in
  let field name = Json.member name inventory in
  let entries name = Json.to_list (field name) in
  let string key obj = Json.to_string (Json.member key obj) in
  let configs = Json.to_assoc (field "configuration") in
  exact "configuration-path"
    [project; demo / "dune"; controllers / "dune"; "lib/auth/model/dune"; "lib/auth/credentials/dune";
     "lib/auth/quota/dune"; "lib/auth/service/dune"; "lib/auth/browser/dune"; "lib/auth/bootstrap/dune"]
    (List.map fst configs);
  List.iter (fun (path, expected) ->
    require "configuration-digest" path (sha256 (root / path) = Json.to_string expected)) configs;
  let trusted = List.map (fun (path, role) ->
    require "trusted-role" path (Filename.dirname path = demo && (is_ml path || is_mli path) &&
      List.mem (Json.to_string role) ["bootstrap"; "cli"; "repository"; "manifest"; "migration"]);
    path) (Json.to_assoc (field "privileged_sources")) in
  let authored = paths "--authored" in
  let controller_sources = List.filter (fun path -> Filename.dirname path = controllers &&
    (is_ml path || is_mli path)) authored in
  exact "unclassified-source" (trusted @ [demo / "dune"; controllers / "dune"] @ controller_sources) authored;
  let generated = List.map (fun obj ->
    let output = string "output" obj in
    require "generated-membership" output (Filename.dirname output = controllers && (is_ml output || is_mli output) &&
      string "stanza" obj = controllers / "dune");
    output) (entries "generated_ordinary") in
  let ordinary = paths "--ordinary-ml" in
  exact "generated-membership" (List.filter is_ml (controller_sources @ generated)) ordinary;
  let interfaces = List.filter is_mli (controller_sources @ generated) in
  exact "ordinary-interface" interfaces (paths "--ordinary-mli");
  List.iter (fun path -> require "ordinary-interface" path (List.mem (Filename.chop_suffix path "i") ordinary)) interfaces;
  let copies = List.map (fun obj ->
    let source = string "source" obj and dest = string "destination" obj in
    require "migration-copy" dest (Filename.dirname source = "database/migrations" &&
      Filename.basename source = dest && is_ml dest);
    let target = demo / dest in
    require "migration-copy" target (Sys.file_exists (root / source) && Sys.file_exists (root / target) &&
      sha256 (root / source) = sha256 (root / target));
    target) (entries "external_migrations") in
  exact "root-membership" (List.filter is_ml trusted @ copies) (paths "--root-ml");
  let compiled kind src =
    let unit = "Demo_controllers__" ^ unit_name src in
    let suffix = match kind with `Interface -> ".cmti" | `Implementation -> ".cmt" in
    kind, src, unit, self / (String.uncapitalize_ascii unit ^ suffix) in
  let implementations = List.map (compiled `Implementation) ordinary in
  let signatures = List.map (compiled `Interface) interfaces in
  let artifact_paths = List.map (fun (_, _, _, artifact) -> artifact) in
  let wrapper_cmt = self / "demo_controllers.cmt" in
  let cmts = wrapper_cmt :: artifact_paths implementations in
  exact "cmt-membership" cmts (paths "--ordinary-cmt");
  exact "cmti-membership" (artifact_paths signatures) (paths "--ordinary-cmti");
  let expected_cmis = List.map (fun path -> Filename.chop_suffix path ".cmt" ^ ".cmi") cmts in
  let self_cmis = Sys.readdir (root / self) |> Array.to_list |> List.filter (fun file -> Filename.check_suffix (String.lowercase_ascii file) ".cmi")
    |> List.map (( / ) self) in
  exact "cmi-membership" expected_cmis self_cmis;
  let direct = List.map2 (fun workspace key ->
    library_directory ~cwd ~root ~workspace:(Json.to_string workspace) (args key))
    (entries "direct_cmi_dirs") ["--core-cmis"; "--http-cmis"; "--view-cmis"] in
  let hidden = library_directory ~cwd ~root ~workspace:"lib/http/.framework_http_internal.objs/byte"
    (args "--owner-cmis") in
  let info = check_header ~root ~unit:"Demo_controllers" ~src:wrapper ~kind:`Implementation wrapper_cmt in
  check_visibility ~root ~self ~direct:[] wrapper_cmt info;
  (match info.cmt_annots with
   | Implementation tree -> check_wrapper wrapper (List.map unit_name ordinary) tree
   | _ -> reject "cmt-implementation" wrapper_cmt);
  let artifacts = signatures @ implementations in
  List.iter (fun (kind, src, unit, artifact) ->
    let info = check_header ~root ~src ~unit ~kind artifact in
    check_visibility ~root ~self ~direct artifact info;
    require "hidden-owner" artifact (List.exists (fun path -> absolute root path = hidden)
      info.cmt_loadpath.hidden)) artifacts;
  List.iter (fun (_, src, unit, _) ->
    check_ordinary_source ~compiler ~root ~self ~direct ~hidden ~unit src) artifacts;
  (* Policy siblings are exactly the library's members, already pinned by
     cmi-membership above, filtered like the artifact gate: the wrapped
     members' [__] names are not roots, so only the library alias
     (Demo_controllers) approves its own members. The byte directory is
     never searched for siblings. *)
  let siblings = "Demo_controllers" :: List.map (fun (_, _, unit, _) -> unit) artifacts
    |> List.sort_uniq String.compare |> List.filter Framework_policy.Policy.approvable_root in
  List.iter (fun (kind, src, _, artifact) ->
    let inspect = match kind with
      | `Implementation -> Framework_policy.Policy.check_cmt
      | `Interface -> Framework_policy.Policy.check_cmti in
    match inspect ~build_root:root ~siblings (root / artifact) with
    | Ok [] -> ()
    | Ok (v :: _) -> reject v.rule src
    | Error _ -> reject "policy-resolution" src) artifacts;
  if verify_link then begin
    let annotations entries = List.map (fun (_,_,unit,artifact) -> unit,artifact) entries in
    let linked = ("Demo_controllers",wrapper_cmt) :: annotations implementations in
    let units = List.map fst linked in
    let checksums =
      match Framework_policy.Link_provenance.verify
          ~directory:(root / controllers) ~library:"demo_controllers" ~units with
      | Ok checksums -> checksums
      | Error error -> reject error.rule (controllers / Filename.basename error.path) in
    List.iter (fun (unit,artifact) ->
      let info = Cmt_format.read_cmt (root / artifact) in
      require "linked-interface-digest" artifact
        (List.assoc_opt unit info.cmt_imports = Some (Some (List.assoc unit checksums))))
      (linked @ annotations signatures)
  end;
  print_endline "ok"

let () =
  try main () with
  | Rejected (rule, path) -> Printf.eprintf "%s %s\n" rule path; exit 1
  | Out_of_memory | Stack_overflow as error -> raise error
  | _ -> prerr_endline "invalid-input input"; exit 1
