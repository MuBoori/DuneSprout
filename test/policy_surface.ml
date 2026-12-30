(* Approved-facade surface sweep (policy-02 Decision 6). Reviewed test
   helper: it reads compiled interfaces and typed trees with compiler-libs
   and writes nothing.

   The policy checker resolves a path the ordinary source names by raw
   path, normalized path and declaration UID. A declaration UID names only
   the compilation unit, so a restricted declaration re-exported from a
   nested scope, a class alias (fresh class UID) or an [inherit] wrapper is
   invisible to it once an approved facade exports it. This sweep checks
   the facades instead, for each FACADE.cmi:

   - declaration-uid: an exported value, type, constructor, label,
     extension, module, module type, class or class type whose declaration
     UID is in a restricted unit (Framework_policy.Policy.restricted_reference on the
     unit-rooted path, exactly as the checker's UID fallback);
   - adapter-uid: an item outside a private adapter that shares a UID with
     an item inside one (the adapter itself is refused by path);
   - module-alias, module-type: a module alias or module-type path (raw or
     normalized) that is restricted;
   - class-path: a Cty_constr in an exported class or class type whose
     path is restricted or whose class declaration UID is; the whole
     abbreviation chain is walked, so an alias of a bridge's alias is seen;
   - class-reference: a class path in the facade units' typed trees
     (Tcl_ident: inherit and class aliases; Tcty_constr: class-type inherit,
     aliases and constraints) that is restricted by path or class UID, so an
     [inherit] wrapper is seen although Types keeps no trace of it;
   - type-equation: an exported type whose manifest head names a
     restricted path or a type declared in a restricted unit, unless
     allowed by --allow-equation TYPE=TARGET; an allowance that matches
     nothing is reported (unused-allowance);
   - class-path, class-reference, module-type and type-equation also
     compare the target's declaration UID with the private adapters' UIDs,
     so a local path in the adapter's own unit ("Trace_id.Adapter.c") is
     seen; a class whose owner unit is outside the facade and unrestricted
     has that unit's typed tree scanned for class references too (a class
     that inherits a restricted class keeps only a plain signature).

   Module aliases are followed (their targets are walked under the facade
   path); functor results are walked with the parameter in scope. Items
   inside a private adapter only contribute their UIDs.

   Artifacts are bound to the interfaces in use: the load path is
   recovered from each artifact's own location (never the recorded build
   directory), and every typed tree scanned (facade member or class owner)
   must carry the interface digest of its unit as loaded, and a class
   owner's the one the referencing unit was compiled against. A stale or
   mismatched artifact is an error (fail closed), never a scan of another
   unit's tree.

   Output: one "rule: PATH[: DETAIL]" line per violation, "allowed-equation:
   TYPE: TARGET" per allowed equation, then "ok" when there is no violation.
   Exit 0 clean, 1 violations, 2 usage or unreadable artifact (fail
   closed). *)

let usage () =
  prerr_endline "Usage: policy_surface [--allow-equation TYPE=TARGET]... FACADE.cmi...";
  exit 2

let ( / ) = Filename.concat

let findings = ref []
let finding rule path detail =
  findings := (if detail = "" then Printf.sprintf "%s: %s" rule path
               else Printf.sprintf "%s: %s: %s" rule path detail) :: !findings

let restricted = Framework_policy.Policy.restricted_reference

(* The path the checker's declaration-UID fallback rebuilds. *)
let uid_path name = function
  | Shape.Uid.Item {comp_unit; _} | Local_opaque_item {comp_unit; _} ->
      Some (Path.Pdot (Path.Pident (Ident.create_persistent comp_unit), name))
  | Compilation_unit unit -> Some (Path.Pident (Ident.create_persistent unit))
  | Internal | Predef _ -> None

let uid_restricted name uid = match uid_path name uid with
  | Some path -> restricted path
  | None -> false

let uid_text uid = Format.asprintf "%a" Shape.Uid.print uid

(* Class and class-type paths have no normalizer; the owner is the
   normalized module prefix (as in the checker). *)
let normalize_class env = function
  | Path.Pdot (parent, name) -> Path.Pdot (Env.normalize_module_path None env parent, name)
  | Pident _ | Papply _ | Pextra_ty _ as path -> path

(* A class's abbreviation names the class, a class type's the class type;
   both share the declaration UID. Neither found is an error (Not_found),
   never a skipped check. *)
let class_uid env path = match Env.find_class path env with
  | declaration -> declaration.Types.cty_uid
  | exception Not_found ->
      match Env.find_cltype path env with
      | declaration -> declaration.clty_uid
      | exception Not_found ->
          failwith (Printf.sprintf "cannot resolve class or class type %s" (Path.name path))

(* Every class in a Cty_constr chain, with its declaration UID. The chain
   is the whole abbreviation: an alias of a bridge's alias of a restricted
   class keeps the restricted path one level down, with paths qualified by
   Env. *)
let rec class_chain env = function
  | Types.Cty_constr (path, _, inner) -> (path, class_uid env path) :: class_chain env inner
  | Cty_arrow (_, _, inner) -> class_chain env inner
  | Cty_signature _ -> []

(* The first restricted class in a chain (by raw path, normalized path or
   class declaration UID). *)
let restricted_class env chain =
  List.find_map (fun (path, uid) ->
    let normalized = normalize_class env path in
    if restricted path || restricted normalized || uid_restricted (Path.last path) uid
    then Some normalized else None) chain

(* References whose target is checked against the facade's private
   adapters once their UIDs are known: a reference written as a local path
   in the adapter's own unit ("Trace_id.Adapter.c") names no restricted
   unit-rooted path, so the target's declaration UID is compared instead.
   Entries: rule, display, detail, target UID. *)
let deferred = ref []
let defer rule display detail uid = deferred := (rule, display, detail, uid) :: !deferred

(* A declaration the checks need that Env cannot find is an error, never
   a skipped check. *)
let lookup kind find path = match find () with
  | uid -> uid
  | exception Not_found -> failwith (Printf.sprintf "cannot resolve %s %s" kind (Path.name path))

let unit_of_stem stem = String.capitalize_ascii stem

(* A compiler error's own report (it names the unit and files) on one
   line, without the placeholder location and "Error:" heading. *)
let explain error = match Location.error_of_exn error with
  | Some (`Ok report) ->
      let text = Format.asprintf "%a" Location.print_report report in
      let words = String.split_on_char '\n' text
        |> List.filter (fun line -> not (String.starts_with ~prefix:"File \"_none_\"" line))
        |> String.concat " " |> String.split_on_char ' ' |> List.filter (( <> ) "") in
      (match words with "Error:" :: rest -> String.concat " " rest | words -> String.concat " " words)
  | Some `Already_displayed | None -> Printexc.to_string error

(* The CRC of UNIT's interface as the environment loads it (consistent with
   every CRC imported so far). *)
let unit_crc unit = match Env.crc_of_unit unit with
  | crc -> crc
  | exception Not_found -> failwith ("no compiled interface for " ^ unit ^ " in the load path")
  | exception (Persistent_env.Error _ | Cmi_format.Error _ as error) ->
      failwith (Printf.sprintf "cannot load the interface of %s: %s" unit (explain error))
  | exception Persistent_env.Consistbl.Inconsistency {unit_name; inconsistent_source; original_source} ->
      failwith (Printf.sprintf "inconsistent interface for %s: %s and %s disagree"
                  unit_name inconsistent_source original_source)

(* The interface digest a typed tree was produced against: its own for an
   interface or an implementation without one, otherwise the CRC of the
   interface the implementation was checked against (its own import). *)
let artifact_digest filename (info : Cmt_format.cmt_infos) =
  match info.cmt_interface_digest with
  | Some digest -> digest
  | None ->
      match List.assoc_opt info.cmt_modname info.cmt_imports with
      | Some (Some digest) -> digest
      | Some None | None ->
          failwith (Printf.sprintf "typed tree %s records no interface digest for %s" filename info.cmt_modname)

let read_typed_tree filename = match Cmt_format.read_cmt filename with
  | info -> info
  | exception Sys_error message -> failwith ("cannot read typed tree " ^ filename ^ ": " ^ message)
  | exception (Cmt_format.Error _ | Cmi_format.Error _ as error) ->
      failwith (Printf.sprintf "cannot read typed tree %s: %s" filename (explain error))

(* The facade's own compilation units: the unit and its wrapped members. *)
let member facade unit = unit = facade || String.starts_with ~prefix:(facade ^ "__") unit

(* Units outside the facade that own a class reached from it (by an
   exported class, a Cty_constr chain or a class reference). Such a class
   can inherit a restricted class and keep only a plain signature, so the
   owner's typed tree is scanned for class references as well. A restricted
   owner is already a finding; an owner without a typed tree in the load
   path is an error (fail closed). Entries: unit, .cmt path, CRC of the
   unit's interface in the referencing environment (the typed tree must
   carry it). *)
let class_units = ref []

let class_owner ~facade name uid =
  match uid with
  | Shape.Uid.Item {comp_unit; _} | Local_opaque_item {comp_unit; _} ->
      if not (member facade comp_unit || uid_restricted name uid
              || List.mem_assoc comp_unit !class_units) then begin
        let crc = unit_crc comp_unit in
        let cmt = match Load_path.find_normalized (comp_unit ^ ".cmt") with
          | path -> path
          | exception Not_found -> failwith ("no typed tree for class owner " ^ comp_unit ^ " in the load path") in
        class_units := (comp_unit, (cmt, crc)) :: !class_units
      end
  | Compilation_unit _ | Internal | Predef _ -> ()

(* A class reference: a finding when the chain is restricted (if
   [report]), otherwise each class is checked against the adapters later
   (if [adapters]); every class's owner unit is scanned. *)
let class_references ~facade ~report ~adapters env rule display chain =
  List.iter (fun (path, uid) -> class_owner ~facade (Path.last path) uid) chain;
  match restricted_class env chain with
  | Some target -> if report then finding rule display (Path.name target)
  | None ->
      if adapters then
        List.iter (fun (path, uid) -> defer rule display (Path.name path) uid) chain

let artifacts directory facade =
  Sys.readdir directory |> Array.to_list |> List.sort String.compare
  |> List.filter (fun file ->
    (Filename.check_suffix file ".cmt" || Filename.check_suffix file ".cmti") &&
    member facade (unit_of_stem (Filename.remove_extension file)))
  |> List.map (fun file -> directory / file)

(* The build directory the artifact's relative load path is relative to,
   recovered from the artifact's own location, never the recorded directory
   (Dune records a mapped one, "/workspace_root", and a copied artifact
   records its origin): the relative load-path entry its directory ends
   with (Dune lists the unit's own object directory), otherwise its own
   directory when the load path lists "" or "." (compiled in place).
   Relative entries matching neither are an error (fail closed). *)
let build_directory filename (info : Cmt_format.cmt_infos) =
  let own = Filename.dirname (if Filename.is_relative filename then Sys.getcwd () / filename else filename) in
  let relative = List.filter Filename.is_relative (info.cmt_loadpath.visible @ info.cmt_loadpath.hidden) in
  let here path = path = "" || path = "." in
  let root path =
    if not (here path) && String.ends_with ~suffix:("/" ^ path) own
    then Some (String.sub own 0 (String.length own - String.length path - 1)) else None in
  match List.find_map root relative with
  | Some directory -> directory
  | None when relative = [] || List.exists here relative -> own
  | None ->
      failwith (Printf.sprintf "cannot recover the build directory of %s: no relative load-path entry (%s) matches its location %s"
                  filename (String.concat ", " relative) own)

let load_path_of filename (info : Cmt_format.cmt_infos) =
  let builddir = build_directory filename info in
  let absolute path = if Filename.is_relative path then builddir / path else path in
  List.map absolute info.cmt_loadpath.visible, List.map absolute info.cmt_loadpath.hidden

let init_load_path ~visible ~hidden =
  Load_path.init ~auto_include:Load_path.no_auto_include
    ~visible:(visible @ [Config.standard_library]) ~hidden;
  Env.reset_cache ();
  Envaux.reset_cache ()

(* One exported item seen by the walk. *)
type item = { display : string; name : string; uid : Shape.Uid.t; in_adapter : bool }

let sweep_interface ~allowances ~facade facade_cmi infos =
  let directory = Filename.dirname facade_cmi in
  let visible, hidden = List.fold_left (fun (visible, hidden) (file, info) ->
    let v, h = load_path_of file info in visible @ v, hidden @ h) ([directory], []) infos in
  init_load_path ~visible ~hidden;
  let env = Compmisc.initial_env () in
  let items = ref [] in
  let record display name uid in_adapter =
    items := { display; name; uid; in_adapter } :: !items in
  let report in_adapter rule display detail = if not in_adapter then finding rule display detail in
  let dotted display name = display ^ "." ^ name in
  let class_type env in_adapter display name uid class_type =
    class_owner ~facade name uid;
    class_references ~facade ~report:(not in_adapter) ~adapters:(not in_adapter) env "class-path" display (class_chain env class_type) in
  (* By raw path, normalized path or the module type's declaration UID;
     an unrestricted one is checked against the adapters later. *)
  let module_type_path env in_adapter display path =
    let normalized = Env.normalize_modtype_path env path in
    let uid = lookup "module type" (fun () -> (Env.find_modtype path env).mtd_uid) path in
    let bad = restricted path || restricted normalized || uid_restricted (Path.last path) uid in
    if bad then report in_adapter "module-type" display (Path.name normalized)
    else if not in_adapter then defer "module-type" display (Path.name path) uid;
    bad in
  let rec walk_module env path display stack in_adapter module_type =
    match module_type with
    | Types.Mty_alias target ->
        let normalized = Env.normalize_module_path None env target in
        if restricted target || restricted normalized then
          report in_adapter "module-alias" display (Path.name normalized)
        else if not (List.exists (Path.same normalized) stack) then
          walk_module env path display (normalized :: stack) in_adapter
            (lookup "module" (fun () -> (Env.find_module normalized env).md_type) normalized)
    | Mty_ident module_type_name ->
        if not (module_type_path env in_adapter display module_type_name) then
          (match Mtype.scrape env module_type with
           | Mty_ident _ -> () (* abstract: exposes no member *)
           | Mty_signature _ | Mty_functor _ | Mty_alias _ as expanded ->
               walk_module env path display stack in_adapter expanded)
    | Mty_signature signature -> walk_signature env path display stack in_adapter signature
    | Mty_functor (parameter, result) ->
        let env = match parameter with
          | Types.Named (id, parameter_type) ->
              (match parameter_type with
               | Mty_ident name -> ignore (module_type_path env in_adapter (display ^ "(_)") name)
               | Mty_alias _ | Mty_signature _ | Mty_functor _ -> ());
              (match id with
               | Some id -> Env.add_module id Mp_present parameter_type env
               | None -> env)
          | Unit -> env in
        walk_module env None (display ^ "(_)") stack in_adapter result
  and walk_module_type env display stack in_adapter = function
    | Types.Mty_ident name -> ignore (module_type_path env in_adapter display name)
    | Mty_alias _ as alias -> walk_module env None display stack in_adapter alias
    | Mty_signature _ | Mty_functor _ as module_type ->
        walk_module env None display stack in_adapter module_type
  and walk_signature env path display stack in_adapter signature =
    let env = Env.add_signature signature env in
    List.iter (function
      | Types.Sig_value (id, declaration, visibility) ->
          (match visibility with
           | Types.Exported ->
               let name = Ident.name id in
               record (dotted display name) name declaration.val_uid in_adapter
           | Hidden -> ())
      | Sig_type (id, declaration, _, visibility) ->
          (match visibility with
           | Exported ->
               let name = Ident.name id in
               let display = dotted display name in
               record display name declaration.type_uid in_adapter;
               (match declaration.type_kind with
                | Type_variant (constructors, _) ->
                    List.iter (fun (constructor : Types.constructor_declaration) ->
                      let name = Ident.name constructor.cd_id in
                      record (dotted display name) name constructor.cd_uid in_adapter) constructors
                | Type_record (labels, _) ->
                    List.iter (fun (label : Types.label_declaration) ->
                      let name = Ident.name label.ld_id in
                      record (dotted display name) name label.ld_uid in_adapter) labels
                | Type_abstract _ | Type_open | Type_external _ -> ());
               (match declaration.type_manifest with
                | None -> ()
                | Some manifest ->
                    (match Types.get_desc manifest with
                     | Tconstr (target, _, _) ->
                         let normalized = match target with
                           | Path.Pdot (parent, name) ->
                               Path.Pdot (Env.normalize_module_path None env parent, name)
                           | Pident _ | Papply _ | Pextra_ty _ -> target in
                         (* By raw path, normalized path or the target's
                            declaration UID; an unrestricted target is
                            checked against the adapters later. *)
                         let uid = lookup "type" (fun () -> (Env.find_type target env).type_uid) target in
                         let bad = restricted target || restricted normalized
                                   || uid_restricted (Path.last target) uid in
                         if bad && not in_adapter then begin
                           let key = display ^ "=" ^ Path.name target in
                           if Hashtbl.mem allowances key then begin
                             Hashtbl.replace allowances key true;
                             print_endline ("allowed-equation: " ^ display ^ ": " ^ Path.name target)
                           end else finding "type-equation" display (Path.name target)
                         end else if not in_adapter then
                           defer "type-equation" display (Path.name target) uid
                     | Tvar _ | Tarrow _ | Ttuple _ | Tobject _ | Tfield _ | Tnil | Tlink _
                     | Tsubst _ | Tvariant _ | Tunivar _ | Tpoly _ | Tpackage _ | Tfunctor _ -> ()))
           | Hidden -> ())
      | Sig_typext (id, declaration, _, visibility) ->
          (match visibility with
           | Exported ->
               let name = Ident.name id in
               record (dotted display name) name declaration.ext_uid in_adapter
           | Hidden -> ())
      | Sig_module (id, _, declaration, _, visibility) ->
          (match visibility with
           | Exported ->
               let name = Ident.name id in
               let sub = Option.map (fun parent -> Path.Pdot (parent, name)) path in
               let in_adapter = in_adapter || (match sub with Some p -> restricted p | None -> false) in
               let display = dotted display name in
               record display name declaration.md_uid in_adapter;
               walk_module env sub display stack in_adapter declaration.md_type
           | Hidden -> ())
      | Sig_modtype (id, declaration, visibility) ->
          (match visibility with
           | Exported ->
               let name = Ident.name id in
               let display = dotted display name in
               record display name declaration.mtd_uid in_adapter;
               Option.iter (walk_module_type env display stack in_adapter) declaration.mtd_type
           | Hidden -> ())
      | Sig_class (id, declaration, _, visibility) ->
          (match visibility with
           | Exported ->
               let name = Ident.name id in
               let display = dotted display name in
               record display name declaration.cty_uid in_adapter;
               class_type env in_adapter display name declaration.cty_uid declaration.cty_type
           | Hidden -> ())
      | Sig_class_type (id, declaration, _, visibility) ->
          (match visibility with
           | Exported ->
               let name = Ident.name id in
               let display = dotted display name in
               record display name declaration.clty_uid in_adapter;
               class_type env in_adapter display name declaration.clty_uid declaration.clty_type
           | Hidden -> ()))
      signature in
  let root = Path.Pident (Ident.create_persistent facade) in
  walk_module env (Some root) facade [root] false
    (lookup "module" (fun () -> (Env.find_module root env).md_type) root);
  let items = List.rev !items in
  let adapter_uids = List.filter_map (fun item -> if item.in_adapter then Some item.uid else None) items in
  List.iter (fun item ->
    if not item.in_adapter then begin
      if uid_restricted item.name item.uid then
        finding "declaration-uid" item.display (uid_text item.uid);
      if List.exists (Shape.Uid.equal item.uid) adapter_uids then
        finding "adapter-uid" item.display (uid_text item.uid)
    end) items;
  Printf.printf "swept: %s: %d items, %d in private adapters\n" facade
    (List.length items) (List.length adapter_uids);
  adapter_uids

(* Class references in a typed tree (the facade's units, then the units
   that own a class reached from it): inherit (classes and class types),
   class aliases and class-type constraints. A restricted reference is a
   finding anywhere; inside a private adapter (by the module path from the
   unit root) a reference is not checked against the adapter itself. *)
let sweep_typed_tree ~facade filename (info : Cmt_format.cmt_infos) =
  let visible, hidden = load_path_of filename info in
  init_load_path ~visible:(Filename.dirname filename :: visible) ~hidden;
  (match Env.import_crcs ~source:filename info.cmt_imports with
   | () -> ()
   | exception Persistent_env.Consistbl.Inconsistency {unit_name; inconsistent_source; original_source} ->
       failwith (Printf.sprintf "inconsistent interface for %s: %s and %s disagree"
                   unit_name inconsistent_source original_source));
  (* The typed tree must belong to its unit's interface as loaded. *)
  if not (Digest.BLAKE128.equal (artifact_digest filename info) (unit_crc info.cmt_modname)) then
    failwith (Printf.sprintf "typed tree %s does not match the loaded interface of %s" filename info.cmt_modname);
  let environment env = if info.cmt_use_summaries then Envaux.env_of_only_summary env else env in
  let scope = ref [] in
  let in_adapter () =
    restricted (List.fold_right (fun name parent -> Path.Pdot (parent, name)) !scope
                  (Path.Pident (Ident.create_persistent info.cmt_modname))) in
  let within name visit =
    match name with
    | Some name ->
        scope := name :: !scope;
        Fun.protect ~finally:(fun () -> scope := List.tl !scope) visit
    | None -> visit () in
  (* The referenced class itself, then its whole abbreviation chain, so a
     reference to an unchecked bridge's class alias is seen too. *)
  let check (loc : Location.t) env path class_type =
    let display = Printf.sprintf "%s:%d" (Filename.basename loc.loc_start.pos_fname)
        (max 1 loc.loc_start.pos_lnum) in
    class_references ~facade ~report:true ~adapters:(not (in_adapter ())) env "class-reference" display
      ((path, class_uid env path) :: class_chain env class_type) in
  let base = Tast_iterator.default_iterator in
  let iterator = { base with
    module_binding = (fun self binding ->
      within binding.Typedtree.mb_name.txt (fun () -> base.module_binding self binding));
    module_declaration = (fun self declaration ->
      within declaration.Typedtree.md_name.txt (fun () -> base.module_declaration self declaration));
    class_expr = (fun self expression ->
      (match expression.Typedtree.cl_desc with
       | Tcl_ident (path, id, _) ->
           let env = environment expression.cl_env in
           check id.loc env path (lookup "class" (fun () -> (Env.find_class path env).cty_type) path)
       | Tcl_structure _ | Tcl_fun _ | Tcl_apply _ | Tcl_let _ | Tcl_constraint _ | Tcl_open _ -> ());
      base.class_expr self expression);
    class_type = (fun self class_type ->
      (match class_type.Typedtree.cltyp_desc with
       | Tcty_constr (path, id, _) ->
           let env = environment class_type.cltyp_env in
           check id.loc env path (lookup "class type" (fun () -> (Env.find_cltype path env).clty_type) path)
       | Tcty_signature _ | Tcty_arrow _ | Tcty_open _ -> ());
      base.class_type self class_type) } in
  match info.cmt_annots with
  | Implementation structure -> iterator.structure iterator structure
  | Interface signature -> iterator.signature iterator signature
  | Packed _ | Partial_implementation _ | Partial_interface _ ->
      failwith ("incomplete typed tree " ^ filename)

(* Scan every class owner unit found so far, and those its scan finds. *)
let rec sweep_class_units ~facade scanned =
  match List.find_opt (fun (unit, _) -> not (List.mem unit scanned)) (List.rev !class_units) with
  | None -> ()
  | Some (unit, (cmt, crc)) ->
      let info = read_typed_tree cmt in
      if info.cmt_modname <> unit then failwith ("typed tree " ^ cmt ^ " does not name " ^ unit);
      if not (Digest.BLAKE128.equal (artifact_digest cmt info) crc) then
        failwith (Printf.sprintf "typed tree %s of class owner %s does not match the interface it was referenced through"
                    cmt unit);
      sweep_typed_tree ~facade cmt info;
      sweep_class_units ~facade (unit :: scanned)

let () =
  let allowances = Hashtbl.create 16 in
  let rec parse = function
    | "--allow-equation" :: value :: rest when String.contains value '=' ->
        Hashtbl.replace allowances value false; parse rest
    | "--allow-equation" :: _ -> usage ()
    | [] -> []
    | file :: rest -> file :: parse rest in
  let facades = parse (List.tl (Array.to_list Sys.argv)) in
  if facades = [] then usage ();
  match
    List.iter (fun facade_cmi ->
      if not (Filename.check_suffix facade_cmi ".cmi" && Sys.file_exists facade_cmi) then
        failwith ("not a compiled interface: " ^ facade_cmi);
      let facade = unit_of_stem (Filename.remove_extension (Filename.basename facade_cmi)) in
      let files = artifacts (Filename.dirname facade_cmi) facade in
      if files = [] then failwith ("no typed tree for " ^ facade ^ " (compile with -bin-annot)");
      let infos = List.map (fun file -> file, read_typed_tree file) files in
      deferred := [];
      class_units := [];
      List.iter (fun (file, info) -> sweep_typed_tree ~facade file info) infos;
      let adapter_uids = sweep_interface ~allowances ~facade facade_cmi infos in
      sweep_class_units ~facade [];
      List.iter (fun (rule, display, detail, uid) ->
        if List.exists (Shape.Uid.equal uid) adapter_uids then finding rule display detail)
        !deferred) facades
  with
  | () ->
      Hashtbl.iter (fun key used -> if not used then finding "unused-allowance" key "") allowances;
      let violations = List.sort_uniq String.compare !findings in
      List.iter print_endline violations;
      if violations = [] then (print_endline "ok"; exit 0) else exit 1
  | exception (Out_of_memory | Stack_overflow as error) -> raise error
  | exception error ->
      let message = match error with
        | Failure message -> message
        | Envaux.Error (Envaux.Module_not_found path) -> "cannot resolve module " ^ Path.name path
        | Not_found -> "unresolved lookup (Not_found) outside a named check"
        | Persistent_env.Consistbl.Inconsistency {unit_name; inconsistent_source; original_source} ->
            Printf.sprintf "inconsistent interface for %s: %s and %s disagree"
              unit_name inconsistent_source original_source
        | error -> explain error in
      prerr_endline ("policy_surface: " ^ message);
      exit 2
