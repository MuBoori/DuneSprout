type t = { version : string; name : string; checksum : string;
  up : Framework_db.Schema.action list; down : Framework_db.Schema.action list option }
type manifest = t list
let valid_version value =
  String.length value = 14 && String.for_all (function '0'..'9' -> true | _ -> false) value
let create ~version ~name ~up ~down =
  if not (valid_version version)
  then invalid_arg "migration version must be 14 ASCII digits";
  ignore (Framework_db.Identifier.make name);
  let check actions = if actions = [] || List.length actions > 128 then invalid_arg "migration needs 1..128 actions" in
  check up; Option.iter check down;
  let representation = ["framework-migration-v1"; version; name; "up"] @ List.map Framework_db.Schema.sql up @
    (match down with None -> ["irreversible"] | Some actions -> "down" :: List.map Framework_db.Schema.sql actions) in
  let checksum = Digestif.SHA256.(to_hex (digest_string (String.concat "\000" representation))) in
  {version; name; checksum; up; down}
let manifest entries =
  if List.length entries > 1024 then invalid_arg "manifest exceeds 1024 migrations";
  let rec check = function
    | a :: (b :: _ as rest) -> if a.version >= b.version then invalid_arg "migration versions must be unique and ascending"; check rest
    | _ -> () in
  check entries; entries
let entries x = x
let version x = x.version
let name x = x.name
let checksum x = x.checksum
let up x = x.up
let down x = x.down

type verification_error = Invalid_target | Not_compiled | Checksum_mismatch

let verify manifest ~version ~checksum =
  let valid_checksum value =
    String.length value = 64 && String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) value in
  match version, checksum with
  | None, None -> Ok None
  | Some version, expected when valid_version version && Option.fold ~none:true ~some:valid_checksum expected ->
      (match List.find_opt (fun entry -> entry.version = version) manifest with
       | None -> Error Not_compiled
       | Some entry when Option.fold ~none:false ~some:((<>) entry.checksum) expected -> Error Checksum_mismatch
       | Some entry -> Ok (Some entry))
  | _ -> Error Invalid_target

let verification_diagnostic = function
  | Invalid_target -> "invalid_verification_target", "Supply a 14-digit migration version and an optional lowercase checksum"
  | Not_compiled -> "migration_not_compiled", "Selected migration is absent from the compiled manifest"
  | Checksum_mismatch -> "migration_checksum_mismatch", "Selected migration checksum differs from the compiled manifest"
