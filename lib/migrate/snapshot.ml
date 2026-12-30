type t = { name : string; checksum : string; through : string; prefix : (string * string) list;
           actions : Framework_db.Schema.action list }

let create ~name ~prefix ~actions =
  ignore (Framework_db.Identifier.make name);
  let within_limit items = items <> [] && List.compare_length_with items 1024 <= 0 in
  if not (within_limit prefix && within_limit actions) then invalid_arg "snapshot requires 1..1024 pins and actions";
  let decimal = function '0'..'9' -> true | _ -> false in
  let hex = function '0'..'9' | 'a'..'f' -> true | _ -> false in
  let rec validate previous = function
    | [] -> previous
    | (version,checksum) :: tail ->
        if String.length version <> 14 || not (String.for_all decimal version) || version <= previous ||
           String.length checksum <> 64 || not (String.for_all hex checksum) then invalid_arg "invalid snapshot prefix";
        validate version tail in
  let through = validate "" prefix in
  let representation = ["framework-snapshot-v1"; name; "prefix"] @
    List.concat_map (fun (version,checksum) -> [version;checksum]) prefix @
    ("actions" :: List.map Framework_db.Schema.sql actions) in
  let checksum = Digestif.SHA256.(to_hex (digest_string (String.concat "\000" representation))) in
  {name; checksum; through; prefix; actions}

let name s = s.name
let checksum s = s.checksum
let through s = s.through
let prefix s = s.prefix
let actions s = s.actions

let matches snapshot manifest =
  let rec compare_prefix pins migrations = match pins, migrations with
    | [], _ -> true
    | (version,checksum) :: rest, migration :: tail ->
        version = Migration.version migration && checksum = Migration.checksum migration &&
        compare_prefix rest tail
    | _ :: _, [] -> false in
  compare_prefix snapshot.prefix (Migration.entries manifest)

module Names = Map.Make (String)
type catalog = t Names.t

let catalog snapshots =
  if List.compare_length_with snapshots 64 > 0 then invalid_arg "snapshot catalog exceeds 64 entries";
  List.fold_left (fun entries snapshot ->
    if Names.mem snapshot.name entries then invalid_arg "duplicate snapshot name";
    Names.add snapshot.name snapshot entries) Names.empty snapshots

let registered catalog = List.map snd (Names.bindings catalog)
let find catalog ~name = Names.find_opt name catalog
