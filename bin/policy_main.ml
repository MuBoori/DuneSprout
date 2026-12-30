let check_files argv =
  let usage () =
    prerr_endline "Usage: framework-policy [--build-root DIR] [--interface] [--allow-root NAME ...] [--sibling NAME ...] FILE ...";
    prerr_endline "       framework-policy --library NAME --build-root DIR [--inputs PINS] --compiler OCAMLC [ALLOWED_CMI ...]";
    prerr_endline "       framework-policy verify-inputs [--root DIR] [--after-build]";
    prerr_endline "       framework-policy pin-inputs [--root DIR]";
    exit 2 in
  (* --allow-root is a reviewed extension of the persistent-root allowlist;
     --sibling names a unit of the same library explicitly and, when given,
     replaces sibling inference from the artifact's directory. Both take one
     capitalized unit root, never a restricted, reserved or known
     capability-bearing name. *)
  let valid name names = Framework_policy.Policy.approvable_root name && not (List.mem name names) in
  let rec options root interface roots siblings = function
    | "--build-root" :: dir :: rest when root = None && not (String.starts_with ~prefix:"-" dir) ->
        options (Some dir) interface roots siblings rest
    | "--interface" :: rest when not interface -> options root true roots siblings rest
    | "--allow-root" :: name :: rest when valid name roots ->
        options root interface (name :: roots) siblings rest
    | "--sibling" :: name :: rest when valid name (Option.value ~default:[] siblings) ->
        options root interface roots (Some (name :: Option.value ~default:[] siblings)) rest
    | files ->
        if files = [] || List.exists (String.starts_with ~prefix:"-") files then usage ();
        root, interface, List.rev roots, Option.map List.rev siblings, files in
  let build_root, interface, allow_roots, siblings, files = options None false [] None argv in
  let inspect = if interface then Framework_policy.Policy.check_cmti else Framework_policy.Policy.check_cmt in
  let failed = ref false in
  List.iter (fun filename ->
    match inspect ?build_root ~allow_roots ?siblings filename with
    | Error error -> failed := true; prerr_endline (filename ^ ": " ^ error)
    | Ok violations -> List.iter (fun (v : Framework_policy.Policy.violation) ->
        failed := true;
        Printf.eprintf "%s:%d: %s: %s\n" v.filename v.line v.rule v.symbol) violations) files;
  if !failed then exit 1

let () =
  match List.tl (Array.to_list Sys.argv) with
  | ["check-development-inputs"] -> Policy_inputs.check_development_inputs ()
  | "verify-inputs" :: rest -> Policy_inputs.run rest
  | "pin-inputs" :: rest -> Policy_inputs.pin_inputs rest
  | "--library" :: library :: "--build-root" :: build_root :: "--inputs" :: inputs :: "--compiler" :: compiler :: allowed_cmis ->
      Policy_provenance.run ~library ~build_root ~inputs:(Some inputs) ~compiler allowed_cmis
  | "--library" :: library :: "--build-root" :: build_root :: "--compiler" :: compiler :: allowed_cmis ->
      Policy_provenance.run ~library ~build_root ~inputs:None ~compiler allowed_cmis
  | args -> check_files args
