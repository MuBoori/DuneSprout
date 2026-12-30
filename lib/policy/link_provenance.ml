(* Exact byte and native membership for a library produced by trusted Dune
   rules. The callers provide units already reviewed against their sources. *)
module Members = Map.Make (String)

type error = { rule:string; path:string }
type member = { unit:string; crc:Digest.BLAKE128.t; imports:(string * Digest.BLAKE128.t option) list }
exception Rejected of error

let require rule path matches = if not matches then raise (Rejected {rule;path})
let ( / ) = Filename.concat

let read_magic path expected read = In_channel.with_open_bin path (fun channel ->
  require "compiler-artifact" path (really_input_string channel (String.length expected) = expected);
  read channel)

let byte_object path =
  read_magic path Config.cmo_magic_number (fun channel ->
    let offset = input_binary_int channel in
    require "object-header" path (offset >= pos_in channel && offset < in_channel_length channel);
    seek_in channel offset;
    (input_value channel : Cmo_format.compilation_unit))

let byte_archive path =
  read_magic path Config.cma_magic_number (fun channel ->
    let offset = input_binary_int channel in
    require "archive-header" path (offset >= pos_in channel && offset < in_channel_length channel);
    seek_in channel offset;
    let (library:Cmo_format.library) = input_value channel in
    require "archive-native-input" path
      (not library.lib_custom && library.lib_ccobjs = [] && library.lib_ccopts = [] && library.lib_dllibs = []);
    library.lib_units)

let native_archive path =
  read_magic path Config.cmxa_magic_number (fun channel ->
    let (library:Cmx_format.library_infos) = input_value channel in
    require "archive-native-input" path (library.lib_ccobjs = [] && library.lib_ccopts = []);
    library.lib_units)

let native_object path =
  read_magic path Config.cmx_magic_number (fun channel ->
    let (unit:Cmx_format.unit_infos) = input_value channel in
    let crc = Digest.BLAKE128.input channel in
    unit,crc)

(* Verify the native archive payloads as well as the compiler's .cmxa
   descriptors. Darwin uses BSD extended names and Linux can use GNU tables. *)
let native_payloads path =
  read_magic path "!<arch>\n" (fun channel ->
    let length = in_channel_length channel in
    let drop_padding name = match String.index_opt name '\000' with
      | None -> name | Some finish -> String.sub name 0 finish in
    let number text =
      let digits = String.trim text in
      require "native-archive-header" path
        (digits <> "" && String.for_all (fun digit -> digit >= '0' && digit <= '9') digits);
      match int_of_string_opt digits with
      | Some value -> value
      | None -> raise (Rejected {rule="native-archive-header";path}) in
    let rec members digests =
      if pos_in channel = length then List.sort Stdlib.compare digests else
      let header = really_input_string channel 60 in
      require "native-archive-header" path (String.sub header 58 2 = "`\n");
      let size = number (String.sub header 48 10) in
      let start = pos_in channel in
      require "native-archive-header" path (size <= length - start);
      let name = String.trim (String.sub header 0 16) in
      let name, payload = if String.starts_with ~prefix:"#1/" name then
          let width = number (String.sub name 3 (String.length name - 3)) in
          require "native-archive-header" path (width <= size && width <= 4096);
          drop_padding (really_input_string channel width), size - width
        else name, size in
      let symbol_tables = ["/";"//";"/SYM64/";"__.SYMDEF";"__.SYMDEF SORTED";
                           "__.SYMDEF_64";"__.SYMDEF_64 SORTED"] in
      let digests = if List.mem name symbol_tables then digests
        else Digest.BLAKE128.channel channel payload :: digests in
      let next = start + size + size mod 2 in
      require "native-archive-header" path (next <= length);
      seek_in channel next;
      members digests in
    members [])

let files dir suffix =
  Sys.readdir dir |> Array.to_list |> List.filter (fun name -> Filename.check_suffix name suffix)

let index rule path key entries =
  List.fold_left (fun members entry ->
    let name = key entry in
    require rule path (not (Members.mem name members));
    Members.add name entry members) Members.empty entries

let names members = List.map fst (Members.bindings members)
let byte_name (unit:Cmo_format.compilation_unit) = let Cmo_format.Compunit name = unit.cu_name in name
let native_name (unit,_) = unit.Cmx_format.ui_name
let own_crc unit imports = Option.join (List.assoc_opt unit imports)

let check_byte_payload archive object_path linked compiled =
  let code path unit =
    In_channel.with_open_bin path (fun channel ->
      let offset = unit.Cmo_format.cu_pos and size = unit.cu_codesize in
      require "byte-object-size" path
        (offset >= 0 && size >= 0 && offset <= in_channel_length channel - size);
      seek_in channel offset;
      really_input_string channel size) in
  require "byte-object-mismatch" object_path
    (linked.Cmo_format.cu_reloc = compiled.Cmo_format.cu_reloc &&
     linked.cu_imports = compiled.cu_imports &&
     linked.cu_required_compunits = compiled.cu_required_compunits &&
     linked.cu_primitives = compiled.cu_primitives && code archive linked = code object_path compiled)

let check ~directory:cwd ~library ~units =
  let valid_name name =
    name <> "" && String.for_all (function
      | 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' -> true
      | _ -> false) name in
  require "archive-membership" cwd
    (valid_name library && units <> [] && List.for_all valid_name units);
  let implementations = index "archive-membership" cwd fst
    (List.map (fun name -> name,String.uncapitalize_ascii name) units)
    |> Members.map snd in
  let archive = cwd / (library ^ ".cma") in
  let byte = index "byte-membership" archive byte_name (byte_archive archive) in
  let native_path = cwd / (library ^ ".cmxa") in
  let native = index "native-membership" native_path native_name (native_archive native_path) in
  require "byte-membership" archive (names byte = names implementations);
  require "native-membership" native_path (names native = names implementations);
  let objects = cwd / ("." ^ library ^ ".objs") in
  let byte_dir = objects / "byte" and native_dir = objects / "native" in
  let exact_files rule directory suffix expected =
    let actual = files directory suffix |> List.map Filename.chop_extension in
    require rule directory (List.sort String.compare actual = List.sort String.compare expected) in
  (* The native directory holds exactly each member's .cmx and .o. Dune
     writes a member's native .cmt as an undeclared side output of its
     native compile and deletes it as stale on a later build (it is never
     restored from the cache), so exactly that file is optional and is
     never read. Anything else, including hidden files, is refused. *)
  let stems = List.map snd (Members.bindings implementations) in
  let required = List.concat_map (fun stem -> [stem ^ ".cmx"; stem ^ ".o"]) stems in
  let optional = List.map (fun stem -> stem ^ ".cmt") stems in
  let entries = Sys.readdir native_dir |> Array.to_list in
  require "native-object-membership" native_dir
    (List.for_all (fun name -> List.mem name entries) required &&
     List.for_all (fun name -> List.mem name required || List.mem name optional) entries);
  exact_files "byte-object-membership" byte_dir ".cmo" (List.map snd (Members.bindings implementations));
  exact_files "interface-membership" byte_dir ".cmi" (List.map snd (Members.bindings implementations));
  let native_payload = cwd / (library ^ ".a") in
  let expected_payloads = Members.bindings implementations |> List.map (fun (_,stem) ->
    Digest.BLAKE128.file (native_dir / (stem ^ ".o"))) |> List.sort Stdlib.compare in
  require "native-archive-payload" native_payload (native_payloads native_payload = expected_payloads);
  Members.bindings implementations |> List.map (fun (unit,stem) ->
    let cmi_path = byte_dir / (stem ^ ".cmi") in
    let info = Cmi_format.read_cmi cmi_path in
    require "interface-unit" cmi_path (info.cmi_name = unit);
    let crc = match own_crc unit info.cmi_crcs with
      | Some crc -> crc
      | None -> raise (Rejected {rule="interface-digest";path=cmi_path}) in
    let cmo = byte_dir / (stem ^ ".cmo") in
    let byte_unit = Members.find unit byte in
    let byte_compiled = byte_object cmo in
    require "byte-object-unit" cmo (byte_name byte_compiled = unit && own_crc unit byte_unit.cu_imports = Some crc);
    check_byte_payload archive cmo byte_unit byte_compiled;
    let cmx = native_dir / (stem ^ ".cmx") in
    let native_unit,native_crc = Members.find unit native in
    let compiled,compiled_crc = native_object cmx in
    require "native-object-unit" cmx (compiled.ui_name = unit && compiled.ui_for_pack = None &&
      compiled.ui_defines = [unit] && native_unit.ui_defines = [unit] && native_unit.ui_for_pack = None &&
      own_crc unit native_unit.ui_imports_cmi = Some crc &&
      compiled.ui_imports_cmi = native_unit.ui_imports_cmi &&
      compiled.ui_imports_cmx = native_unit.ui_imports_cmx && native_crc = compiled_crc);
    (* The native compile saw the same interfaces as the bytecode compile
       (names and CRCs) and requires the same implementations. A native-only
       flag such as -pp that makes the unit name another module is refused.
       An implementation CRC recorded for a member of this library must be
       that member's own .cmx; other units' CRCs are absent under -opaque. *)
    let sorted list = List.sort Stdlib.compare list in
    let required = List.map (fun (Cmo_format.Compunit name) -> name) byte_compiled.cu_required_compunits in
    require "native-imports" cmx
      (sorted compiled.ui_imports_cmi = sorted byte_compiled.cu_imports &&
       sorted (List.map fst compiled.ui_imports_cmx) = sorted required &&
       List.for_all (fun (name,import) -> match import, Members.find_opt name native with
         | Some import, Some (_,member_crc) -> import = member_crc
         | None, _ | Some _, None -> true) compiled.ui_imports_cmx);
    {unit; crc; imports = byte_compiled.cu_imports})

let members ~directory ~library ~units =
  try Ok (check ~directory ~library ~units) with
  | Rejected error -> Error error
  | Out_of_memory | Stack_overflow as error -> raise error
  | _ -> Error {rule="policy-artifact";path=directory}

let verify ~directory ~library ~units =
  Result.map (List.map (fun member -> member.unit,member.crc)) (members ~directory ~library ~units)
