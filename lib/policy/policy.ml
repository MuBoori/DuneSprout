type violation = { filename : string; line : int; rule : string; symbol : string }
let restricted_modules = [
  "Flag_engine"; "Flag_bootstrap"; "Flag_memory"; "Flag_postgres";
  "Obj"; "Marshal"; "Unix"; "UnixLabels"; "Dynlink"; "Ctypes"; "Foreign";
  "Sys"; "Eio"; "Eio_main"; "Eio_unix"; "Cohttp_eio"; "Caqti_eio";
  "Tyxml"; "Tyxml_html"; "Scanf";
  (* Units outside Stdlib's namespace that escape structured concurrency or
     write runtime trace files. *)
  "Thread"; "Event"; "Runtime_events";
  "Caqti"; "Caqti_eio_unix"; "Caqti_platform"; "Caqti_platform_unix";
  "Caqti_driver_postgresql"; "Postgresql"; "Framework_pg_driver";
  "Framework_schedule_postgres"; "Framework_audit_postgres"; "Framework_audit_command"; "Framework_grant_issuer"; "Framework_test_http"; "Framework_test_console"; "Framework_test_wire"; "Framework_test_log"; "Framework_console_eio"; "Framework_console_terminal";
  "Framework_storage_internal"; "Framework_storage_bootstrap"; "Framework_storage_handlers";
  "Framework_cache"; "Framework_cache_handlers"; "Framework_rate_limit"; "Framework_db"; "Framework_db_pq_operator"; "Framework_wal_receiver_startup"; "Framework_db_vector"; "Framework_migrate"; "Framework_http_internal"; "Framework_http_bootstrap"; "Framework_http_pq_bootstrap"; "Framework_custody"; "Framework_scripted"; "Framework_outbound_internal"; "Framework_outbound_startup"; "Framework_outbound_bootstrap"; "Framework_outbound_grant"; "Framework_outbound_testing"; "Framework_outbound_fake"; "Framework_process_internal"; "Framework_process_startup"; "Framework_process_bootstrap"; "Framework_process_grant"; "Framework_process_testing"; "Framework_process_fake"; "Framework_signed_url_internal"; "Framework_signed_url_once"; "Framework_signed_url_once_internal";
  "Framework_crypto_internal"; "Framework_crypto_bootstrap"; "Framework_crypto_persistence";
  "Framework_compute_internal"; "Framework_compute_bootstrap";
  "Notice_capability"; "Notice_tables"; "Notice_inbox"; "Notice_account"; "Notice_plan"; "Notice_effects"; "Notice_publisher"; "Notice_browser";
  "Framework_request_context"; "Event_after_commit"; "Event_plan"; "Demo_report_plan"; "Event_bootstrap"; "Event_capability"; "Event_testing";
  "Queue_native"; "Queue_testing"; "Queue_submission_capability";
  "Mail_capability"; "Mail_testing"; "Mail_bootstrap";
  "Repository_scaffold"; "Resource_scaffold"; "Policy_scaffold"; "Package_scaffold"; "Queue_storage"; "Queue_scaffold"; "Queue_declaration"; "Queue_lifecycle"; "Queue_bootstrap"; "Queue_producer";
  "Demo_application_jobs"; "Demo_report_service"; "Demo_event_store"; "Demo_event_tables"; "Demo_event_evidence"; "Demo_report_effects";
  "Queue_maintenance"; "Demo_work_pruning"; "Queue_worker"; "Queue_dispatch"; "Demo_work_registry"; "Demo_work_effect";
  "Demo_work_tables"; "Demo_work_submission"; "Demo_work_retry";
  "Account_model"; "Account_credentials"; "Admission"; "Account_service"; "Shared_tenant_notes"; "Account_browser"; "Account_bootstrap";
  "Account_registration"; "Account_registration_service"; "Account_registration_browser"; "Account_recovery"; "Account_recovery_delivery"; "Account_recovery_browser"
]

(* Restricted unit families, matched on name boundaries: the family name
   itself or the family name followed by [_] ([X], [X_*]; wrapped [X__*]
   names are split into components first). Never a bare prefix, so
   [Eiolike] or [Framework_core__Domain_validation] stay outside [Eio] and
   [Domain]. Names in [restricted_modules] match exactly. *)
let restricted_families = [
  "Caqti"; "Eio"; "Tyxml"; "Html_f"; "Svg_f"; "Xml"; "Unix"; "Ctypes"; "Dynlink";
  "Framework_policy";
  (* Unchecked off-heap buffers (unsafe_get/unsafe_set, blits). *)
  "Bigstringaf"
]

let in_family family name =
  name = family || String.starts_with ~prefix:(family ^ "_") name

let restricted_unit name =
  List.mem name restricted_modules || List.exists (fun family -> in_family family name) restricted_families

(* The approved facades ordinary application code may name directly: the
   three libraries whose CMIs the generated-application artifact gate makes
   visible. Matched exactly on the root (a wrapped [Framework_core__X] has
   root [Framework_core]); [Framework_http_internal] is a different root.
   Every other root needs a sibling unit or a reviewed --allow-root.
   Documented in config/trusted-modules.md. *)
let approved_facades = ["Framework_core"; "Framework_view"; "Framework_http"]

(* Stdlib modules refused to ordinary code that are not already restricted
   units; an ordinary unit may not take one of these names. *)
let refused_stdlib_units = ["Arg"; "Callback"; "Domain"; "Effect"; "Gc"; "In_channel"; "Oo"; "Out_channel"]

let restricted_values = [
  "input_value"; "output_value"; "open_in"; "open_in_bin"; "open_in_gen";
  "open_out"; "open_out_bin"; "open_out_gen"; "open_process"; "open_process_in";
  "open_process_out"; "open_process_full"
]

let components symbol =
  let rec split part start index =
    if index + 1 >= String.length part then
      [String.sub part start (String.length part - start)]
    else if part.[index] = '_' && part.[index + 1] = '_' then
      String.sub part start (index - start) :: split part (index + 2) (index + 2)
    else split part start (index + 1) in
  (* Split wrapping separators, preserving real module names like Cohttp_eio. *)
  String.split_on_char '.' symbol |> List.concat_map (fun part -> split part 0 0)

let safe_work_api path = match Path.flatten path with
  | `Ok (root, suffix) when Ident.persistent root ->
      (match components (Ident.name root) @ suffix with
       | ["Framework_db"; "Postgres"; "Unit_of_work"]
       | ["Framework_db"; "Postgres"; "Unit_of_work"; "run"] -> true
       | _ -> false)
  | _ -> false

(* The reviewed Stdlib surface for ordinary code: one table, one row per
   OCaml 5.5 Stdlib module. A module absent from this table (including any
   module a future OCaml release adds) is refused until it is reviewed.

   - [Allowed excluded]: the module may be named; [excluded rest] receives the
     components after the module name and refuses the reviewed exclusions
     with [restricted-value]. Name matches apply at any depth, so a nested
     submodule (Digest.BLAKE128.file) and a declaration-UID path that lost its
     submodule (Stdlib__Float.create) are both covered.
   - [Ambient_io]: every member is ambient process or file I/O and is refused
     with [restricted-value].
   - Absent: refused with [restricted-module].

   The [unsafe_] value prefix and an [Unsafe] module component are refused
   separately for every Stdlib path. Modules also in [restricted_modules]
   (Obj, Marshal, Sys, Scanf) are refused before this table is consulted.
   Documented in config/trusted-modules.md. *)
type stdlib_decision = Allowed of (string list -> bool) | Ambient_io

let stdlib_modules =
  let none _ = false in
  let named names rest = List.exists (fun part -> List.mem part names) rest in
  let prefixed prefixes rest =
    List.exists (fun part ->
      List.exists (fun prefix -> String.starts_with ~prefix part) prefixes) rest in
  let either a b rest = a rest || b rest in
  (* Record labels share the value namespace of this check. Exempt the
     formatter_stag_functions fields, which no Format value shares. *)
  let except names a rest = a (List.filter (fun part -> not (List.mem part names)) rest) in
  [ "Array", Allowed (named ["create_float"]);             (* uninitialized float array *)
    "ArrayLabels", Allowed (named ["create_float"]);
    "Atomic", Allowed none;
    "Bigarray", Allowed (named ["create"]);                (* {Genarray,Array0..3}.create: uninitialized C heap *)
    "Bool", Allowed none;
    "Buffer", Allowed (named ["add_channel"; "output_buffer"]);
    "Bytes", Allowed (named ["create"; "extend"]);         (* uninitialized heap bytes *)
    "BytesLabels", Allowed (named ["create"; "extend"]);
    "Char", Allowed none;
    "Complex", Allowed none;
    "Condition", Allowed none;
    "Digest", Allowed (named ["channel"; "file"; "input"; "output"]); (* every Digest submodule *)
    "Dynarray", Allowed none;
    "Either", Allowed none;
    "Ephemeron", Allowed none;
    "Filename", Allowed (named ["temp_file"; "open_temp_file"; "temp_dir";
                                "set_temp_dir_name"; "get_temp_dir_name"]);
    "Float", Allowed (named ["create"]);                   (* Float.{Array,ArrayLabels}.create *)
    "Format", Allowed (either
      (except ["print_open_stag"; "print_close_stag"]
         (prefixed ["print_"; "open_"; "close_"; "set_"; "get_formatter_"]))
      (named ["printf"; "eprintf"; "lprintf"; "leprintf"; "force_newline"; "std_formatter";
              "err_formatter"; "get_std_formatter"; "get_err_formatter";
              "formatter_of_out_channel"; "synchronized_formatter_of_out_channel";
              "pp_set_formatter_out_channel";
              (* Global std_formatter geometry. *)
              "safe_set_geometry"; "update_geometry";
              (* Process-global string buffers shared across requests. *)
              "str_formatter"; "get_str_formatter"; "flush_str_formatter"; "stdbuf"; "get_stdbuf"]));
    "Fun", Allowed none;
    "Hashtbl", Allowed none;
    "Iarray", Allowed none;
    "Int", Allowed none;
    "Int32", Allowed none;
    "Int64", Allowed none;
    "Lazy", Allowed none;
    "Lexing", Allowed (named ["from_channel"]);
    "List", Allowed none;
    "ListLabels", Allowed none;
    "Map", Allowed none;
    "MoreLabels", Allowed none;
    "Mutex", Allowed none;
    "Nativeint", Allowed none;
    "Option", Allowed none;
    "Pair", Allowed none;
    "Parsing", Allowed (named ["set_trace"]);              (* parser tracing writes to stderr *)
    "Pqueue", Allowed none;
    "Printexc", Allowed (named ["print"; "print_backtrace"; "print_raw_backtrace";
                                "set_uncaught_exception_handler"; "default_uncaught_exception_handler";
                                "catch"; "register_printer"; "record_backtrace"]);
    "Printf", Allowed (named ["printf"; "eprintf"; "fprintf"; "kfprintf"; "lprintf"; "leprintf"; "lfprintf"]);
    "Queue", Allowed none;
    "Random", Allowed none;
    "Repr", Allowed none;
    "Result", Allowed none;
    "Semaphore", Allowed none;
    "Seq", Allowed none;
    "Set", Allowed none;
    "Stack", Allowed none;
    "StdLabels", Allowed none;                             (* members are aliases; normalized paths decide *)
    "String", Allowed none;
    "StringLabels", Allowed none;
    "Type", Allowed none;
    "Uchar", Allowed none;
    "Unit", Allowed none;
    "Weak", Allowed none;
    "Arg", Ambient_io;
    "In_channel", Ambient_io;
    "Out_channel", Ambient_io;
    "LargeFile", Ambient_io;
    (* Refused by absence: Callback, Domain, Effect, Gc, Marshal, Obj, Oo,
       Scanf, Sys, and every module not listed. *)
  ]

(* Stdlib's own top-level exceptions and constructors (stdlib.mli). *)
let stdlib_constructors = [
  "Exit"; "Match_failure"; "Assert_failure"; "Invalid_argument"; "Failure"; "Not_found";
  "Out_of_memory"; "Stack_overflow"; "Sys_error"; "End_of_file"; "Division_by_zero";
  "Sys_blocked_io"; "Undefined_recursive_module";
  "FP_normal"; "FP_subnormal"; "FP_zero"; "FP_infinite"; "FP_nan";
  "Open_rdonly"; "Open_wronly"; "Open_append"; "Open_creat"; "Open_trunc"; "Open_excl";
  "Open_binary"; "Open_text"; "Open_nonblock"; "Ok"; "Error"
]

(* Reviewed exclusions among Stdlib's top-level values. *)
let restricted_stdlib_value name =
  let prefixed prefixes = List.exists (fun prefix -> String.starts_with ~prefix name) prefixes in
  List.mem name restricted_values ||
  prefixed ["print_"; "prerr_"; "read_"; "input_"; "output_"; "really_input"; "seek_";
            "close_in"; "close_out"; "set_binary_mode_"] ||
  List.mem name ["stdin"; "stdout"; "stderr"; "flush"; "flush_all"; "input"; "output";
                 "pos_in"; "pos_out"; "in_channel_length"; "out_channel_length";
                 (* Process exit and exit hooks. do_domain_local_at_exit is a ref. *)
                 "exit"; "at_exit"; "do_at_exit"; "do_domain_local_at_exit"]

(* A unit name component an ordinary unit may not use: a restricted unit or
   family, a refused Stdlib module, or a standard-library root the checker
   treats specially.

   [Unsafe] (and the [Unsafe_*] family) is reserved too: the [unsafe-memory]
   rule refuses every [Unsafe] path component, so a unit of that name could
   never be named without a misleading report. *)
let reserved_component name =
  restricted_unit name || List.mem name refused_stdlib_units ||
  name = "Stdlib" || name = "Std_exit" || String.starts_with ~prefix:"Camlinternal" name ||
  in_family "Unsafe" name

(* Known capability-bearing third-party roots (io_uring, raw fd polling,
   process/argv and filesystem access, C stub generation, OS entropy and
   clocks). They are refused as --allow-root/--sibling values by family
   ([X], [X_*]). This is not an exhaustive capability inventory: review of
   every --allow-root is the control for any root not listed here. *)
let capability_roots = [
  "Uring"; "Iomux"; "Cmdliner"; "Bos"; "Cstubs"; "Mirage_crypto_rng_unix";
  "Ptime_clock"; "Mtime_clock"
]

let identifier name =
  String.length name > 0 && name.[0] >= 'A' && name.[0] <= 'Z' &&
  String.for_all (function 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' -> true | _ -> false) name

let approvable_root name =
  identifier name && components name = [name] && not (reserved_component name) &&
  not (List.exists (fun family -> in_family family name) capability_roots)

let capitalized name = name <> "" && Char.uppercase_ascii name.[0] = name.[0]
                       && Char.lowercase_ascii name.[0] <> name.[0]

(* Rule for a path rooted in the compiler's standard library directory. *)
let stdlib_rule parts =
  let unsafe part = part = "Unsafe" || String.starts_with ~prefix:"unsafe_" part in
  if List.exists unsafe parts then Some "unsafe-memory"
  else match parts with
    | ["CamlinternalFormatBasics"] | "CamlinternalFormatBasics" :: _ -> None
    | "Std_exit" :: _ -> Some "restricted-module"
    | root :: _ when String.starts_with ~prefix:"Camlinternal" root -> Some "restricted-module"
    | ["Stdlib"] -> None
    | ["Stdlib"; name] when not (capitalized name) ->
        if restricted_stdlib_value name then Some "restricted-value" else None
    | ["Stdlib"; name] when List.mem name stdlib_constructors -> None
    | "Stdlib" :: name :: rest ->
        (match List.assoc_opt name stdlib_modules with
         | Some (Allowed excluded) -> if excluded rest then Some "restricted-value" else None
         | Some Ambient_io -> Some "restricted-value"
         | None -> Some "restricted-module")
    | _ -> None

let stdlib_root = function
  | "Stdlib" :: _ | "Std_exit" :: _ -> true
  | root :: _ -> String.starts_with ~prefix:"Camlinternal" root
  | [] -> false

(* [approved], when given, decides from the persistent compilation unit
   name (e.g. [App__Helper]) whether a path the ordinary source names (raw
   or normalized) is allowed. Paths rebuilt from a
   declaration UID omit it: facades may re-export declarations of pure
   libraries, so the UID fallback keeps only the restricted denylist. *)
let rec rule_for ?approved path =
  (* Work with normalized compiler paths and persistent binding identities.
     A local module named Obj or value named output_value is not the Stdlib API. *)
  match Path.flatten path with
  | `Contains_apply ->
      (match path with
       | Path.Papply (fn, arg) ->
           (match rule_for ?approved fn with Some _ as r -> r | None -> rule_for ?approved arg)
       | Pdot (parent, _) | Pextra_ty (parent, _) -> rule_for ?approved parent
       | Pident _ -> None)
  | `Ok (root, suffix) when Ident.persistent root ->
      let parts = components (Ident.name root) @ suffix in
      let restricted_module = match parts with
        | "Stdlib" :: name :: _ -> List.mem name restricted_modules
        | name :: _ -> restricted_unit name
        | [] -> false in
      let private_adapter = match parts with
        | "Framework_core" :: ("Trace_id" | "Scoped_log") :: "Adapter" :: _
        | "Framework_console" :: "Prompt_adapter" :: _ -> true
        | _ -> false in
      let unsafe part = part = "Unsafe" || String.starts_with ~prefix:"unsafe_" part in
      if restricted_module || private_adapter then Some "restricted-module"
      else if stdlib_root parts then stdlib_rule parts
      else (match approved, parts with
        | None, _ -> None
        (* For every other root the source names: no framework module
           exports such a name, and third-party ones (Bigstringaf,
           Angstrom.Unsafe) bypass bounds checks. A declaration-UID path
           may be the checked unit's own local module, so it is exempt. *)
        | Some _, _ when List.exists unsafe parts -> Some "unsafe-memory"
        | Some approved, _ when not (approved (Ident.name root)) -> Some "unapproved-module"
        | Some _, _ -> None)
  | `Ok _ -> None

(* The declaration-UID fallback's verdict for a persistent path, without
   any approval: a restricted unit or family, a private adapter, or a
   refused Stdlib module or value. The approved-facade surface sweep
   (test/test_policy_surface.py) applies it to every exported declaration. *)
let restricted_reference path = Option.is_some (rule_for path)

(* The interface CRC a .cmt/.cmti was compiled against: the recorded digest
   (implementation without a separate interface) or the unit's own import. *)
let annotated_interface_crc (annots : Cmt_format.cmt_infos) =
  match annots.cmt_interface_digest with
  | Some crc -> Some crc
  | None -> Option.join (List.assoc_opt annots.cmt_modname annots.cmt_imports)

(* Sibling compilation units inferred from the artifact's directory. The
   result is a set of exact unit names, never roots: an inferred [X] does
   not approve [X__Y]. Directory contents are not trusted: a [U.cmi] counts
   only when
   - [U] is a well-formed unit name whose root component (the whole name
     when [U] is unwrapped) is an approvable root, exactly as for
     --sibling: capability, reserved and restricted names are never
     siblings;
   - [U.cmti] or [U.cmt] in the same directory names unit [U], was compiled
     in the checked artifact's own build directory and against exactly that
     interface (CRC);
   - the checked artifact imports [U] with that same CRC: an artifact
     compiled against another interface of the same name (an installed
     package earlier in its load path), or that records no CRC for [U]
     (e.g. a unit named only through an alias under -no-alias-deps), does
     not name this unit; and
   - for a wrapped unit [X__Y], the root [X] is itself a verified unwrapped
     unit (the dune alias module). A genuine local [stdune.ml] therefore
     never approves an installed [Stdune__Fpath], and a wrapped [fmt__x]
     never approves [Fmt].
   A copied third-party interface on its own (with or without its installed
   .cmt/.cmti, which record the package's build directory) is never a
   sibling. The remaining residual is a local unit whose interface CRC equals
   the third-party one: a recompiled copy of the interface, or a harmless
   local implementation compiled against a copied .cmi with [-cmi-file].
   Only the artifact gate's exact member list enforces it. *)
let inferred_siblings (info : Cmt_format.cmt_infos) filename =
  let directory = Filename.dirname filename in
  let protect read path = match read path with
    | value -> Some value
    | exception (Out_of_memory | Stack_overflow as error) -> raise error
    | exception _ -> None in
  let verified = Sys.readdir directory |> Array.to_list |> List.sort String.compare |> List.filter_map (fun file ->
    if not (Filename.check_suffix file ".cmi") then None else
    let stem = Filename.chop_suffix file ".cmi" in
    let unit = String.capitalize_ascii stem in
    match components unit with
    | [] -> None
    | root :: wrapped ->
    if not (identifier unit && approvable_root root && List.for_all (fun part -> part <> "") wrapped)
    then None else
    match protect Cmi_format.read_cmi (Filename.concat directory file) with
    | None -> None
    | Some cmi ->
        let crc = Option.join (List.assoc_opt unit cmi.cmi_crcs) in
        let imported crc = match List.assoc_opt unit info.cmt_imports with
          | Some (Some imported) -> Digest.BLAKE128.equal imported crc
          | Some None | None -> false in
        let compiled_here suffix =
          let path = Filename.concat directory (stem ^ suffix) in
          Sys.file_exists path &&
          match protect Cmt_format.read_cmt path, crc with
          | Some annots, Some crc ->
              annots.cmt_modname = unit && annots.cmt_builddir = info.cmt_builddir &&
              (match annotated_interface_crc annots with
               | Some recorded -> Digest.BLAKE128.equal recorded crc
               | None -> false)
          | (Some _ | None), _ -> false in
        let artifact_imports = match crc with Some crc -> imported crc | None -> false in
        if cmi.cmi_name = unit && artifact_imports && (compiled_here ".cmti" || compiled_here ".cmt")
        then Some (unit, root, wrapped = [])
        else None) in
  let roots = List.filter_map (fun (unit, _, unwrapped) -> if unwrapped then Some unit else None) verified in
  List.filter_map (fun (unit, root, unwrapped) ->
    if unwrapped || List.mem root roots then Some unit else None) verified

let check_artifact kind ?build_root ?(allow_roots = []) ?siblings filename =
  try
    List.iter (fun name ->
      if not (approvable_root name) then failwith ("invalid allowed root " ^ name)) allow_roots;
    Option.iter (List.iter (fun name ->
      if not (approvable_root name) then failwith ("invalid sibling " ^ name))) siblings;
    let info = Cmt_format.read_cmt filename in
    (* Explicit siblings (the artifact gate's exact library members, or
       --sibling) come from trusted build provenance, approve their roots
       ([X] covers [X__Y]) and replace directory inference entirely.
       Inferred siblings approve exact verified compilation units only. *)
    let inferred = lazy (inferred_siblings info filename) in
    let approved unit =
      let root = match components unit with root :: _ -> root | [] -> unit in
      List.mem root approved_facades || List.mem root allow_roots ||
      (match siblings with
       | Some names -> List.mem root names
       | None -> List.mem unit (Lazy.force inferred)) in
    let root = Option.value ~default:info.cmt_builddir build_root in
    let absolute path = if Filename.is_relative path then Filename.concat root path else path in
    Load_path.init ~auto_include:Load_path.no_auto_include
      ~visible:(List.map absolute info.cmt_loadpath.visible)
      ~hidden:(List.map absolute info.cmt_loadpath.hidden);
    Env.reset_cache ();
    Envaux.reset_cache ();
    Env.import_crcs ~source:filename info.cmt_imports;
    let traversal = match kind, info.cmt_annots with
      | `Implementation, Cmt_format.Implementation s -> Ok ((fun it -> it.Tast_iterator.structure it s), Some s)
      | `Interface, Cmt_format.Interface s -> Ok ((fun it -> it.Tast_iterator.signature it s), None)
      | `Implementation, _ -> Error "expected a complete implementation .cmt artifact"
      | `Interface, _ -> Error "expected a complete interface .cmti artifact" in
    match traversal with
    | Error _ as error -> error
    | Ok (traverse, implementation) ->
        let violations = ref [] in
        let add loc rule symbol =
          let source = if loc.Location.loc_start.pos_fname = "" then filename else loc.loc_start.pos_fname in
          violations := { filename = source; line = max 1 loc.loc_start.pos_lnum; rule; symbol } :: !violations in
        let environment env = if info.cmt_use_summaries then Envaux.env_of_only_summary env else env in
        (* An ordinary unit may not take a restricted unit's name, in any
           wrapped component. Its own declarations would otherwise resolve
           to the restricted unit's UIDs. No UID is skipped for the unit
           itself: a copied interface would launder restricted values. *)
        let reserved = List.exists reserved_component (components info.cmt_modname) in
        (* Once the unit is refused by name, declaration UIDs of the unit
           itself are not reported again (a copied interface cannot launder
           anything: the unit fails regardless). *)
        let own_uid comp_unit = reserved && comp_unit = info.cmt_modname in
        if reserved then begin
          let source = Option.value ~default:filename info.cmt_sourcefile in
          violations := { filename = source; line = 1; rule = "reserved-module-name";
                          symbol = info.cmt_modname } :: !violations
        end;
        let inspect ?uid ?(declared = false) loc path =
          let symbol = Path.name path in
          let from_declaration = match uid with
            | Some (Shape.Uid.Item {comp_unit; _}) when not (own_uid comp_unit) ->
                let name = match List.rev (String.split_on_char '.' symbol) with head :: _ -> head | [] -> symbol in
                rule_for (Path.Pdot (Path.Pident (Ident.create_persistent comp_unit), name))
            | _ -> None in
          (* Includes retain declaration UIDs even when normalization leaves a
             local re-export path. This must not turn a restricted API safe. *)
          let approved = if declared then None else Some approved in
          let rule = if safe_work_api path then None else
            match rule_for ?approved path with Some _ as rule -> rule | None -> from_declaration in
          Option.iter (fun rule -> add loc rule symbol) rule in
        (* Resolve explicit record/constructor names by declaration identity. Never
           follow inferred types through the public facade's manifest equations. *)
        let member loc name = function
          | Shape.Uid.Item {comp_unit; _} when not (own_uid comp_unit) ->
              inspect ~declared:true loc (Path.Pdot (Path.Pident (Ident.create_persistent comp_unit), name))
          | _ -> () in
        let qualifier env id = match id.Location.txt with
          | Longident.Ldot (parent, _) ->
              let env = environment env in
              let path = Env.lookup_module_path ~use:false ~loc:parent.loc ~load:true parent.txt env in
              inspect id.loc path;
              inspect id.loc (Env.normalize_module_path None env path)
          | Lident _ | Lapply _ -> () in
        let label env id (d : Data_types.label_description) =
          qualifier env id; member id.loc d.lbl_name d.lbl_uid in
        let constructor env id (d : Data_types.constructor_description) =
          qualifier env id; member id.loc d.cstr_name d.cstr_uid in
        let extension_path env id path =
          qualifier env id;
          let uid = Env.find_uid Shape.Sig_component_kind.Extension_constructor path (environment env) in
          inspect ?uid id.loc path in
        let type_path env id path =
          let decl = Env.find_type path (environment env) in
          inspect ~uid:decl.type_uid id.Location.loc path in
        (* Class and class-type paths have no normalizer of their own; the
           owner is the normalized module prefix. The declaration UID keeps
           the restricted owner through includes in unchecked bridges. *)
        let class_like loc env path uid =
          inspect loc path;
          let normalized = match path with
            | Path.Pdot (parent, name) -> Path.Pdot (Env.normalize_module_path None env parent, name)
            | Pident _ | Papply _ | Pextra_ty _ -> path in
          inspect ~uid loc normalized in
        let class_path env loc path =
          let env = environment env in
          class_like loc env path (Env.find_class path env).cty_uid in
        let class_type_path env loc path =
          let env = environment env in
          class_like loc env path (Env.find_cltype path env).clty_uid in
        (* Binding operators resolve like identifiers: raw path, normalized
           path and the operator value's declaration UID, for let_ and every and*. *)
        let binding_op env (op : Typedtree.binding_op) =
          let loc = op.bop_op_name.loc in
          inspect loc op.bop_op_path;
          inspect ~uid:op.bop_op_val.val_uid loc
            (Env.normalize_value_path None (environment env) op.bop_op_path) in
        (* Extension declarations carry no environment of their own. Resolve their
           explicit target names in the enclosing structure or signature item. *)
        let rebind env ext = match ext.Typedtree.ext_kind with
          | Text_rebind (path, id) -> extension_path env id path
          | Text_decl _ -> () in
        let type_extension env ext =
          qualifier env ext.Typedtree.tyext_txt;
          type_path env ext.tyext_txt ext.tyext_path;
          List.iter (rebind env) ext.tyext_constructors in
        (* An explicit include exports its stored signature. The typed
           expression can name a harmless wrapper while that signature
           still carries a restricted module alias. Only examine concrete
           module members, without following value or type equations. *)
        let include_aliases env loc signature =
          let visited = ref Path.Set.empty in
          let rec included_module env = function
            | Types.Mty_alias path ->
                inspect loc path;
                let target = Env.normalize_module_path None env path in
                inspect loc target;
                (* Strengthening can introduce an alias to an included
                   module whose concrete signature contains more aliases. *)
                if Option.is_none (rule_for target) && not (Path.Set.mem target !visited) then begin
                  visited := Path.Set.add target !visited;
                  let declaration = match Env.find_module target env with
                    | declaration -> declaration
                    | exception Not_found -> raise (Envaux.Error (Envaux.Module_not_found target)) in
                  included_module env declaration.md_type
                end
            | Types.Mty_signature signature -> included_signature env signature
            | Types.Mty_ident _ | Types.Mty_functor _ -> ()
          and included_signature env signature =
            (* An inline signature may name its own local sibling modules. *)
            let env = Env.add_signature signature env in
            List.iter (function
              | Types.Sig_module (_, _, declaration, _, Types.Exported) ->
                  included_module env declaration.md_type
              | _ -> ()) signature in
          included_signature (environment env) signature in
        (* A signature coercion (module constraint, include of a constraint,
           functor argument, first-class module pack, unit interface) gives
           every kept member a fresh declaration UID, so later uses no longer
           resolve to the source declaration. Check each kept member whose
           UID the coercion replaced against its source declaration, and its
           path below the normalized source module, at the coercion site. *)
        let unexpected what = failwith ("unexpected module type shape in " ^ what) in
        (* Expand a coercion side to its visible shape. [None] is an abstract
           module type, which exposes no member; a module type or module that
           cannot be found is an error, never an empty signature. *)
        let rec coerced_type env = function
          | Types.Mty_signature _ | Mty_functor _ as module_type -> Some module_type
          | Mty_alias path ->
              let path = Env.normalize_module_path None env path in
              (match Env.find_module path env with
               | declaration -> coerced_type env declaration.md_type
               | exception Not_found -> raise (Envaux.Error (Envaux.Module_not_found path)))
          | Mty_ident _ as module_type ->
              (match Mtype.scrape env module_type with
               | Mty_ident path ->
                   (match Env.find_modtype path env with
                    | {mtd_type = None; _} -> None
                    | {mtd_type = Some _; _} -> unexpected "an unexpanded module type"
                    | exception Not_found -> raise (Envaux.Error (Envaux.Module_not_found path)))
               | Mty_signature _ | Mty_functor _ | Mty_alias _ as expanded ->
                   coerced_type env expanded) in
        (* Shadowed items stay in an unsimplified signature; the last
           same-named item of each kind is the live one. *)
        let live signature =
          let key = function
            | Types.Sig_value (id, _, _) -> `Value, Ident.name id
            | Sig_type (id, _, _, _) -> `Type, Ident.name id
            | Sig_typext (id, _, _, _) -> `Extension, Ident.name id
            | Sig_module (id, _, _, _, _) -> `Module, Ident.name id
            | Sig_modtype (id, _, _) -> `Modtype, Ident.name id
            | Sig_class (id, _, _, _) -> `Class, Ident.name id
            | Sig_class_type (id, _, _, _) -> `Class_type, Ident.name id in
          let _, items = List.fold_left (fun (seen, items) item ->
            let k = key item in
            if List.mem k seen then (seen, items) else (k :: seen, item :: items))
            ([], []) (List.rev signature) in
          items in
        let coercion loc env ?source_path source target =
          let check_source source_path name source_uid =
            match source_path with
            | Some parent -> inspect ~uid:source_uid loc (Path.Pdot (parent, name))
            | None -> member loc name source_uid in
          let module_alias env (source : Types.module_declaration) = match source.md_type with
            | Mty_alias path -> Some (Env.normalize_module_path None env path)
            | Mty_ident _ | Mty_signature _ | Mty_functor _ -> None in
          let child_path name source_alias source_path = match source_alias, source_path with
            | Some path, _ -> Some path
            | None, Some parent -> Some (Path.Pdot (parent, name))
            | None, None -> None in
          let parameter env = function
            | Types.Named (Some id, module_type) -> Env.add_module id Mp_present module_type env
            | Named (None, _) | Unit -> env in
          (* The target hides the kept members behind an abstract module
             type: treat every live member of the source as kept. *)
          let visited = ref Path.Set.empty in
          let rec every env source_path source =
            match coerced_type env source with
            | None -> () (* an abstract source exposes nothing to re-export *)
            | Some (Mty_functor (source_parameter, result)) ->
                every (parameter env source_parameter) None result
            | Some (Mty_signature signature) ->
                let env = Env.add_signature signature env in
                List.iter (function
                  | Types.Sig_value (id, d, _) -> check_source source_path (Ident.name id) d.Types.val_uid
                  | Sig_typext (id, d, _, _) -> check_source source_path (Ident.name id) d.Types.ext_uid
                  | Sig_class (id, d, _, _) -> check_source source_path (Ident.name id) d.Types.cty_uid
                  | Sig_class_type (id, d, _, _) -> check_source source_path (Ident.name id) d.Types.clty_uid
                  | Sig_module (id, _, d, _, _) ->
                      let name = Ident.name id in
                      let source_alias = module_alias env d in
                      check_source source_path name d.md_uid;
                      Option.iter (inspect loc) source_alias;
                      let child = child_path name source_alias source_path in
                      let restricted = match child with
                        | Some path -> Option.is_some (rule_for path)
                        | None -> false in
                      let seen = match child with
                        | Some path -> Path.Set.mem path !visited
                        | None -> false in
                      Option.iter (fun path -> visited := Path.Set.add path !visited) child;
                      if not (restricted || seen) then every env child d.md_type
                  | Sig_type _ | Sig_modtype _ -> ())
                  (live signature)
            | Some (Mty_alias _ | Mty_ident _) -> unexpected "a coercion source" in
          let rec walk env source_path source target =
            match coerced_type env source, coerced_type env target with
            | Some (Mty_functor (source_parameter, source)), Some (Mty_functor (target_parameter, target)) ->
                (* A functor's result is coerced too; its members have no path. *)
                walk (parameter (parameter env source_parameter) target_parameter) None source target
            | Some (Mty_signature source), Some (Mty_signature target) ->
                let env = Env.add_signature target (Env.add_signature source env) in
                let source = live source in
                let find select = List.find_map select source in
                let check name source_uid target_uid =
                  if not (Shape.Uid.equal source_uid target_uid) then
                    check_source source_path name source_uid in
                List.iter (function
                  | Types.Sig_value (id, target, _) ->
                      let name = Ident.name id in
                      Option.iter (fun (source : Types.value_description) ->
                        check name source.val_uid target.Types.val_uid)
                        (find (function
                           | Types.Sig_value (id, d, _) when Ident.name id = name -> Some d
                           | _ -> None))
                  | Sig_typext (id, target, _, _) ->
                      let name = Ident.name id in
                      Option.iter (fun (source : Types.extension_constructor) ->
                        check name source.ext_uid target.Types.ext_uid)
                        (find (function
                           | Types.Sig_typext (id, d, _, _) when Ident.name id = name -> Some d
                           | _ -> None))
                  | Sig_class (id, target, _, _) ->
                      let name = Ident.name id in
                      Option.iter (fun (source : Types.class_declaration) ->
                        check name source.cty_uid target.Types.cty_uid)
                        (find (function
                           | Types.Sig_class (id, d, _, _) when Ident.name id = name -> Some d
                           | _ -> None))
                  | Sig_class_type (id, target, _, _) ->
                      let name = Ident.name id in
                      Option.iter (fun (source : Types.class_type_declaration) ->
                        check name source.clty_uid target.Types.clty_uid)
                        (find (function
                           | Types.Sig_class_type (id, d, _, _) when Ident.name id = name -> Some d
                           | _ -> None))
                  | Sig_module (id, _, target, _, _) ->
                      let name = Ident.name id in
                      Option.iter (fun (source : Types.module_declaration) ->
                        let source_alias = module_alias env source in
                        let identical = match source_alias, target.Types.md_type with
                          | Some source, Mty_alias path ->
                              Path.same source (Env.normalize_module_path None env path)
                          | Some _, (Mty_ident _ | Mty_signature _ | Mty_functor _)
                          | None, (Mty_alias _ | Mty_ident _ | Mty_signature _ | Mty_functor _) -> false in
                        if not identical then begin
                          if not (Shape.Uid.equal source.md_uid target.md_uid) then begin
                            check name source.md_uid target.md_uid;
                            Option.iter (inspect loc) source_alias
                          end;
                          walk env (child_path name source_alias source_path) source.md_type target.md_type
                        end)
                        (find (function
                           | Types.Sig_module (id, _, d, _, _) when Ident.name id = name -> Some d
                           | _ -> None))
                  | Sig_type _ | Sig_modtype _ -> ()) target
            | Some (Mty_signature _ | Mty_functor _) as source, None ->
                (* An abstract target re-exports whatever the source holds. *)
                Option.iter (every env source_path) source
            | None, (None | Some (Mty_signature _ | Mty_functor _)) ->
                () (* an abstract source exposes nothing to re-export *)
            | Some (Mty_signature _), Some (Mty_functor _)
            | Some (Mty_functor _), Some (Mty_signature _)
            | Some (Mty_alias _ | Mty_ident _), _
            | _, Some (Mty_alias _ | Mty_ident _) -> unexpected "a signature coercion" in
          walk (environment env) source_path source target in
        let module_source env (expression : Typedtree.module_expr) =
          match expression.mod_desc with
          | Tmod_ident (path, _) -> Some (Env.normalize_module_path None (environment env) path)
          | _ -> None in
        let base = Tast_iterator.default_iterator in
        let iterator = { base with
          structure_item = (fun self item ->
            (match item.Typedtree.str_desc with
             | Tstr_typext ext -> type_extension item.str_env ext
             | Tstr_exception exn -> rebind item.str_env exn.tyexn_constructor
             | Tstr_include inclusion ->
                 include_aliases item.str_env inclusion.incl_loc inclusion.incl_type
             | _ -> ());
            base.structure_item self item);
          signature_item = (fun self item ->
            (match item.Typedtree.sig_desc with
             | Tsig_attribute attribute -> self.attribute self attribute
             | Tsig_modsubst sub ->
                 (* As with a module alias, check the complete substitution target. *)
                 inspect sub.ms_txt.loc sub.ms_manifest;
                 inspect sub.ms_txt.loc
                   (Env.normalize_module_path None (environment item.sig_env) sub.ms_manifest)
             | Tsig_typext ext -> type_extension item.sig_env ext
             | Tsig_exception exn -> rebind item.sig_env exn.tyexn_constructor
             | Tsig_include inclusion ->
                 include_aliases item.sig_env inclusion.incl_loc inclusion.incl_type
             | _ -> ());
            base.signature_item self item);
          expr = (fun self expression ->
            (* OCaml 5.5's default visitor visits each extra's type and location
               but skips the attached attributes. *)
            List.iter (fun (_, _, attrs) -> self.attributes self attrs) expression.Typedtree.exp_extra;
            (match expression.exp_desc with
            | Texp_ident (path, _, description) ->
                inspect expression.exp_loc path;
                inspect ~uid:description.val_uid expression.exp_loc
                  (Env.normalize_value_path None (environment expression.exp_env) path)
            | Texp_construct (id, d, _) -> constructor expression.exp_env id d
            | Texp_extension_constructor (id, path) -> extension_path expression.exp_env id path
            | Texp_field (_, id, d) | Texp_atomic_loc (_, id, d) | Texp_setfield (_, id, d, _) -> label expression.exp_env id d
            | Texp_record {fields; _} -> Array.iter (function
                | d, Typedtree.Overridden (id, _) -> label expression.exp_env id d | _, Kept _ -> ()) fields
            | Texp_new (path, id, decl) ->
                class_like id.loc (environment expression.exp_env) path decl.cty_uid
            | Texp_letop {let_; ands; _} ->
                List.iter (binding_op expression.exp_env) (let_ :: ands)
            (* Effect cases name no Effect path, yet they can abandon framework
               fibers and skip their finalisers. Ordinary code may not handle effects. *)
            | Texp_match (_, _, _ :: _, _) -> add expression.exp_loc "effect-handler" "match"
            | Texp_try (_, _, _ :: _) -> add expression.exp_loc "effect-handler" "try"
            | _ -> ());
            base.expr self expression);
          pat = (fun (type k) self (pat : k Typedtree.general_pattern) ->
            (match pat.pat_desc with
             | Tpat_record (fields, _) -> List.iter (fun (id, d, _) -> label pat.pat_env id d) fields
             | Tpat_construct (id, d, _, _) -> constructor pat.pat_env id d
             | _ -> ());
            List.iter (function
              | Typedtree.Tpat_open (path, _, _), loc, _ -> inspect loc path
              | Tpat_type (path, id), _, _ ->
                  qualifier pat.pat_env id; type_path pat.pat_env id path
              | _ -> ()) pat.pat_extra;
            base.pat self pat);
          typ = (fun self ty ->
            (match ty.Typedtree.ctyp_desc with
             | Ttyp_constr (path, id, _) -> type_path ty.ctyp_env id path
             | Ttyp_open (path, id, _) -> inspect id.loc path
             | Ttyp_class (path, id, _) -> class_type_path ty.ctyp_env id.loc path
             | _ -> ());
            base.typ self ty);
          class_expr = (fun self expression ->
            (match expression.Typedtree.cl_desc with
             | Tcl_ident (path, id, _) -> class_path expression.cl_env id.loc path
             | Tcl_structure _ | Tcl_fun _ | Tcl_apply _ | Tcl_let _ | Tcl_constraint _
             | Tcl_open _ -> ());
            base.class_expr self expression);
          class_type = (fun self class_type ->
            (match class_type.Typedtree.cltyp_desc with
             | Tcty_constr (path, id, _) -> class_type_path class_type.cltyp_env id.loc path
             | Tcty_signature _ | Tcty_arrow _ | Tcty_open _ -> ());
            base.class_type self class_type);
          module_type = (fun self m ->
            (match m.Typedtree.mty_desc with
             | Tmty_ident (path, id) ->
                 inspect id.loc path; inspect id.loc (Env.normalize_modtype_path (environment m.mty_env) path)
             | Tmty_alias (path, id) ->
                 inspect id.loc path; inspect id.loc (Env.normalize_module_path None (environment m.mty_env) path)
             | _ -> ());
            base.module_type self m);
          package_type = (fun self p -> inspect p.Typedtree.tpt_txt.loc p.tpt_path; base.package_type self p);
          open_description = (fun self o ->
            let path, id = o.Typedtree.open_expr in inspect id.loc path; base.open_description self o);
          with_constraint = (fun self constraint_ ->
            (match constraint_ with Typedtree.Twith_module (path, id) | Twith_modsubst (path, id) ->
              inspect id.loc path | _ -> ());
            base.with_constraint self constraint_);
          module_expr = (fun self expression ->
            (match expression.Typedtree.mod_desc with
            | Typedtree.Tmod_ident (path, _) ->
                inspect expression.mod_loc path;
                inspect expression.mod_loc (Env.normalize_module_path None (environment expression.mod_env) path)
            | Tmod_constraint (source, target, _, _) ->
                (* Explicit constraints, constrained includes and the implicit
                   constraints the compiler wraps around packs and arguments. *)
                coercion expression.mod_loc expression.mod_env
                  ?source_path:(module_source expression.mod_env source) source.mod_type target
            | Tmod_apply (functor_, argument, _) ->
                let env = environment expression.mod_env in
                (* Fail closed: an applied functor whose parameter cannot be
                   resolved is an error, never an unchecked argument. *)
                let rec parameter = function
                  | Types.Mty_functor (Named (_, parameter), _) -> Some parameter
                  | Mty_functor (Unit, _) -> None
                  | Mty_alias path ->
                      let path = Env.normalize_module_path None env path in
                      (match Env.find_module path env with
                       | declaration -> parameter declaration.md_type
                       | exception Not_found -> raise (Envaux.Error (Envaux.Module_not_found path)))
                  | Mty_ident path as module_type ->
                      (match Mtype.scrape env module_type with
                       | Mty_ident _ -> raise (Envaux.Error (Envaux.Module_not_found path))
                       | Mty_signature _ | Mty_functor _ | Mty_alias _ as expanded -> parameter expanded)
                  | Mty_signature _ -> unexpected "an applied functor" in
                Option.iter (fun parameter ->
                  coercion argument.mod_loc expression.mod_env
                    ?source_path:(module_source expression.mod_env argument) argument.mod_type parameter)
                  (parameter functor_.mod_type)
            | _ -> ());
            base.module_expr self expression);
          value_description = (fun self description ->
            if description.Typedtree.val_prim <> [] then
              add description.val_loc "external-declaration" description.val_name.txt;
            base.value_description self description);
          attributes = (fun self -> List.iter (self.attribute self));
          attribute = (fun self attribute ->
            if List.mem attribute.Parsetree.attr_name.txt
              ["warning"; "warnerror"; "ocaml.warning"; "ocaml.warnerror"] then
              add attribute.attr_loc "warning-override" attribute.attr_name.txt;
            base.attribute self attribute)
        } in
        traverse iterator;
        (* The implementation is coerced to its compiled interface. Without
           a separate .mli the interface keeps every declaration UID and this
           check reports nothing; with one, kept members get the interface's
           UIDs and are checked here against their source declarations. *)
        Option.iter (fun (structure : Typedtree.structure) ->
          let sibling = Filename.remove_extension filename ^ ".cmi" in
          let interface =
            if Sys.file_exists sibling then Some sibling
            else match Load_path.find_normalized (String.uncapitalize_ascii info.cmt_modname ^ ".cmi") with
              | found -> Some found
              | exception Not_found -> None in
          match interface, info.cmt_interface_digest with
          | Some interface, recorded ->
              (* The .cmi must be the interface this .cmt was compiled
                 against: its own CRC must equal the recorded digest (no
                 separate interface) or the unit's own imported CRC. *)
              let cmi = Cmi_format.read_cmi interface in
              let own crcs = match List.assoc_opt info.cmt_modname crcs with
                | Some (Some crc) -> Some crc
                | Some None | None -> None in
              let expected = match recorded with
                | Some crc -> Some crc
                | None -> own info.cmt_imports in
              (match expected, own cmi.cmi_crcs with
               | Some expected, Some actual
                 when cmi.cmi_name = info.cmt_modname && Digest.BLAKE128.equal expected actual -> ()
               | Some _, (Some _ | None) | None, (Some _ | None) ->
                   failwith ("compiled interface " ^ interface ^ " does not match the interface "
                             ^ info.cmt_modname ^ " was compiled against"));
              let source = Option.value ~default:filename info.cmt_sourcefile in
              coercion (Location.in_file source) structure.str_final_env
                (Types.Mty_signature structure.str_type)
                (Types.Mty_signature cmi.cmi_sign)
          | None, Some _ -> () (* compiled without a separate interface *)
          | None, None -> raise (Envaux.Error (Envaux.Module_not_found
                                   (Path.Pident (Ident.create_persistent info.cmt_modname)))))
          implementation;
        let saved = Warnings.backup () in
        Fun.protect ~finally:(fun () -> Warnings.restore saved) (fun () ->
          ignore (Warnings.parse_options false Warnings.defaults_w);
          ignore (Warnings.parse_options true Warnings.defaults_warn_error);
          let rec flags = function
            | ("-w" as flag) :: value :: rest | ("-warn-error" as flag) :: value :: rest ->
                ignore (Warnings.parse_options (flag = "-warn-error") value); flags rest
            | ("-unsafe" | "-unsafe-string") as flag :: rest ->
                add Location.none "unsafe-build-flag" flag; flags rest
            | _ :: rest -> flags rest
            | [] -> () in
          flags (Array.to_list info.cmt_args);
          List.iter (fun (number, warning) ->
            if not (Warnings.is_active warning && Warnings.is_error warning) then
              add Location.none "required-warning" (string_of_int number))
            [8, Warnings.Partial_match Format_doc.Doc.empty; 74, Warnings.Degraded_to_partial_match]);
        Ok (List.sort_uniq Stdlib.compare !violations)
  with
  | Out_of_memory | Stack_overflow as error -> raise error
  | Envaux.Error (Envaux.Module_not_found path) ->
      Error ("cannot resolve compiled module " ^ Path.name path ^ "; provide the original interfaces and --build-root for relocated artifacts")
  | Failure message -> Error ("cannot inspect artifact: " ^ message)
  | error -> Error ("cannot inspect artifact: " ^ Printexc.to_string error)

let check_cmt ?build_root ?allow_roots ?siblings =
  check_artifact `Implementation ?build_root ?allow_roots ?siblings
let check_cmti ?build_root ?allow_roots ?siblings =
  check_artifact `Interface ?build_root ?allow_roots ?siblings
