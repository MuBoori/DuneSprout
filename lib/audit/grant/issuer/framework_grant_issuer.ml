(* Operator grant issuance: seed custody, grant:key-init and grant:issue.
   Restricted and offline: no database, no listener. The seed custody below
   mirrors Framework_audit_command's audit seed custody (canonical absolute
   path, owned 0700 directory reached without links, exclusive 0600 file of
   exactly 32 bytes, same inode on open). Nothing here prints; callers
   render the returned values, which never carry the seed, a signature,
   argument values or paths. *)
module G = Framework_grant
module C = Framework_crypto
module K = Framework_crypto_bootstrap
let ( let* ) = Result.bind

let key_file_setting = "FRAMEWORK_OPERATOR_KEY_FILE"

type failure = { status : int; code : string; message : string }
let fail status code message = Error {status; code; message}

let unavailable () = fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted"
let missing_key () = fail 2 "missing_configuration" "FRAMEWORK_OPERATOR_KEY_FILE is required"
let unusable_key_path () =
  fail 2 "invalid_configuration" "The operator key file must be a canonical absolute path in an owned 0700 directory"
let unusable_key () = fail 2 "invalid_configuration" "The operator key file is unusable"
let invalid_request () = fail 2 "invalid_grant_request" "Invalid grant request"
let invalid_output () =
  fail 2 "invalid_output"
    "The grant file must be a new canonical absolute path in an owned directory that group and others cannot write"

let key_id () = Result.map_error ignore (C.Key_id.make G.key_id_text)

(* {1 File custody} *)

let canonical path =
  String.length path <= 1024 && String.is_valid_utf_8 path &&
  String.for_all (fun c -> c >= ' ' && c <> '\127') path &&
  match String.split_on_char '/' path with
  | "" :: (_ :: _ as parts) -> List.for_all (fun p -> p <> "" && p <> "." && p <> "..") parts
  | _ -> false

(* The grant output directory: owned by the operator, not writable by group
   or others, and reached without any symbolic link (lstat refuses a final
   link and realpath refuses a link in an earlier component). Nobody else can
   then replace the directory entry between this check and the exclusive
   create. The check and the open are still separate path lookups: an
   ancestor directory that another user can rename is not detected (OCaml's
   Unix has no openat/O_NOFOLLOW). *)
let output_directory path =
  try
    let s = Unix.lstat path in
    s.st_kind = Unix.S_DIR && s.st_uid = Unix.geteuid () && s.st_perm land 0o022 = 0 &&
    Unix.realpath path = path
  with Unix.Unix_error _ -> false

(* An owned 0700 directory (no group or world bits), reached without links. *)
let private_directory path =
  canonical path &&
  try
    let s = Unix.lstat path in
    s.st_kind = Unix.S_DIR && s.st_uid = Unix.geteuid () && s.st_perm land 0o077 = 0 &&
    Unix.realpath path = path
  with Unix.Unix_error _ -> false

let private_file_path path = canonical path && private_directory (Filename.dirname path)

let seed_metadata s =
  Unix.(s.st_kind = S_REG && s.st_uid = geteuid () && s.st_perm land 0o7777 = 0o600 &&
        s.st_nlink = 1 && s.st_size = 32)

let with_fd path flags mode f =
  let fd = Unix.openfile path flags mode in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> f fd)

(* The caller owns the returned seed and must clear it. *)
let read_seed path =
  let buffer = Bytes.create 33 in
  let read () =
    try
      let expected = Unix.lstat path in
      if not (private_file_path path && seed_metadata expected) then Error () else
      with_fd path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 (fun fd ->
        let actual = Unix.fstat fd in
        if not (seed_metadata actual && actual.st_dev = expected.st_dev && actual.st_ino = expected.st_ino)
        then Error () else
        let rec load offset =
          if offset = Bytes.length buffer then Error ()
          else
            let size = Unix.read fd buffer offset (Bytes.length buffer - offset) in
            if size > 0 then load (offset + size)
            else if offset = 32 then Ok (Bytes.sub buffer 0 32) else Error () in
        load 0)
    with Unix.Unix_error _ -> Error () in
  Fun.protect ~finally:(fun () -> Bytes.fill buffer 0 33 '\000') read

type write_error = Exists | Write_failed

(* Exclusively create [path] with mode 0600 and write [bytes]; the file and
   its directory are synced. A file this call created but could not finish
   is removed. *)
let write_exclusive path bytes =
  let length = Bytes.length bytes in
  match Unix.openfile path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] 0o600 with
  | exception Unix.Unix_error (Unix.EEXIST, _, _) -> Error Exists
  | exception Unix.Unix_error _ -> Error Write_failed
  | fd ->
      let written =
        try
          Fun.protect ~finally:(fun () -> Unix.close fd) (fun () ->
            Unix.fchmod fd 0o600;
            let rec write offset =
              if offset < length then (
                let count = Unix.write fd bytes offset (length - offset) in
                if count = 0 then raise End_of_file;
                write (offset + count)) in
            write 0; Unix.fsync fd);
          with_fd (Filename.dirname path) [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 Unix.fsync;
          Ok ()
        with Unix.Unix_error _ | End_of_file -> Error Write_failed in
      (match written with
       | Ok () -> ()
       | Error _ -> (try Unix.unlink path with Unix.Unix_error _ -> ()));
      written

(* {1 grant:key-init} *)

let base64url = Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet

let key_init () =
  let* path = match Sys.getenv_opt key_file_setting with
    | None -> missing_key ()
    | Some path when private_file_path path -> Ok path
    | Some _ -> unusable_key_path () in
  let* key_id = Result.fold ~ok:Result.ok ~error:unavailable (key_id ()) in
  let generated =
    try Eio_main.run @@ fun env ->
      K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime ->
        let* private_key, public_key = C.Signing.generate runtime G.purpose ~id:key_id in
        Fun.protect ~finally:(fun () ->
          C.Signing.destroy_private_key private_key; C.Signing.destroy_public_key public_key) @@ fun () ->
        let* public = C.Signing.public_key_to_bytes runtime public_key in
        let* _, seed = K.Provisioning.signing_private_key_to_seed runtime private_key in
        Ok (seed, public))
      |> Result.map_error ignore
    with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> Error () in
  match generated with
  | Error () -> unavailable ()
  | Ok (seed, public) ->
      Fun.protect ~finally:(fun () -> Bytes.fill seed 0 (Bytes.length seed) '\000') @@ fun () ->
      match write_exclusive path seed with
      | Ok () -> Ok (`Assoc ["status", `String "created"; "key_id", `String G.key_id_text;
                             "public_key", `String (base64url public)])
      | Error Exists -> fail 4 "grant_key_exists" "The operator key file already exists"
      | Error Write_failed -> unavailable ()

(* {1 grant:issue} *)

type request = {
  application : string;
  version : string;
  operation : string;
  grant_class : string;
  installation : string;
  lifetime_s : string;
  uses : string;
  unattended : bool;
  arguments : string list;
}

(* A canonical decimal within [low, high]. *)
let decimal ~low ~high text =
  let n = String.length text in
  if n = 0 || n > 9 || not (String.for_all (function '0'..'9' -> true | _ -> false) text) ||
     (n > 1 && text.[0] = '0') then None
  else match int_of_string_opt text with
    | Some v when v >= low && v <= high -> Some v
    | Some _ | None -> None

(* The registry strips --grant and its value before the first -- separator,
   so a grant naming them there could never match; after the separator
   Cmdliner reads them as positional values, which no grant is issued for. *)
let grant_option argument = argument = "--grant" || String.starts_with ~prefix:"--grant=" argument

(* An abbreviation of --grant of at least three bytes ([--g] through
   [--grant], alone or with [=VALUE]): a Cmdliner with legacy option
   prefixes reads it as --grant, so it is refused before the separator too.
   The registries disable those prefixes; this keeps an issued grant from
   ever binding one. *)
let grant_abbreviation argument =
  let name = match String.index_opt argument '=' with
    | Some i -> String.sub argument 0 i
    | None -> argument in
  String.length name >= 3 && String.starts_with ~prefix:name "--grant"

let refused_arguments arguments =
  let rec before_separator = function
    | "--" :: rest -> List.exists grant_option rest
    | argument :: rest -> grant_abbreviation argument || before_separator rest
    | [] -> false in
  before_separator arguments

let hex32 text =
  String.length text = 32 && String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) text

let unsigned_of request ~grant ~now_ms =
  let field f value = Option.to_result ~none:() (f value) in
  let built =
    let* issuer = key_id () in
    let* application = field Framework_audit.application request.application in
    let* version = field Framework_audit.version request.version in
    let* operation = field Framework_audit.operation request.operation in
    let* grant_class = field G.class_of_label request.grant_class in
    let* installation = match request.installation with
      | "-" -> Ok None
      | value when hex32 value -> Ok (Some value)
      | _ -> Error () in
    let* lifetime_s = field (decimal ~low:1 ~high:86_400) request.lifetime_s in
    let* uses = field (decimal ~low:1 ~high:1440) request.uses in
    let* () = if refused_arguments request.arguments then Error () else Ok () in
    Result.map_error ignore
      (G.unsigned ~unattended:request.unattended ~issuer ~grant ~application ~version ~operation ~grant_class
         ~installation ~not_before_ms:now_ms ~expires_ms:(Int64.add now_ms (Int64.of_int (lifetime_s * 1000)))
         ~uses ~arguments:request.arguments) in
  Result.fold ~ok:Result.ok ~error:invalid_request built

let now_ms () = Int64.of_float (Unix.gettimeofday () *. 1000.)

(* A fresh 16-byte nonce as 32 lowercase hex digits. *)
let nonce env =
  let bytes = Cstruct.create 16 in
  Eio.Flow.read_exact (Eio.Stdenv.secure_random env) bytes;
  let raw = Cstruct.to_string bytes in
  String.concat "" (List.init 16 (fun i -> Printf.sprintf "%02x" (Char.code raw.[i])))

let preview request =
  (* Validate the request before drawing a nonce. *)
  let* _ = unsigned_of request ~grant:(String.make 32 '0') ~now_ms:(now_ms ()) in
  match Eio_main.run (fun env -> nonce env) with
  | grant -> Result.map G.text (unsigned_of request ~grant ~now_ms:(now_ms ()))
  | exception (Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ | End_of_file) -> unavailable ()

let sign runtime private_key public_key (unsigned : G.unsigned) =
  let same a b = C.Key_id.to_string a = C.Key_id.to_string b in
  if not (same (C.Signing.private_key_id private_key) (C.Signing.public_key_id public_key) &&
          same (C.Signing.private_key_id private_key) unsigned.issuer)
  then Error C.Error.Invalid_input else
  let text = G.text unsigned in
  let* signature = C.Signing.sign runtime G.purpose private_key text in
  (* The signature must verify with the public key before it is returned. *)
  let* verified = C.Signing.verify runtime G.purpose public_key ~message:text signature in
  if not verified then Error C.Error.Invalid_input
  else Result.map_error (fun (_ : G.error) -> C.Error.Invalid_input)
      (G.signed unsigned (C.Signing.signature_to_bytes signature))

let summary (t : G.t) =
  let u = t.unsigned in
  `Assoc ["status", `String "issued"; "grant", `String u.grant;
          "issuer", `String (C.Key_id.to_string u.issuer);
          "application", `String (Framework_audit.application_to_string u.application);
          "version", `String (Framework_audit.version_to_string u.version);
          "operation", `String (Framework_audit.operation_to_string u.operation);
          "class", `String (G.class_label u.grant_class);
          "not_before_ms", `Int (Int64.to_int u.not_before_ms); "expires_ms", `Int (Int64.to_int u.expires_ms);
          "uses", `Int u.uses; "argc", `Int (List.length u.arguments)]

type signing = Signed of G.t | Unusable_key | Failed

(* Load the seed, sign on a dedicated runtime and clear the seed. Only a seed
   file that fails custody, or seed bytes the provider refuses as input, is
   an unusable key (invalid_configuration); every runtime or provider failure
   is Failed (operation_failed). *)
let sign_with_seed runtime path unsigned =
  match key_id () with
  | Error () -> Failed
  | Ok key_id ->
  match read_seed path with
  | Error () -> Unusable_key
  | Ok seed ->
      let imported = Fun.protect ~finally:(fun () -> Bytes.fill seed 0 32 '\000') (fun () ->
        K.Provisioning.signing_private_key_of_seed runtime G.purpose ~id:key_id seed) in
      match imported with
      | Error C.Error.Invalid_input -> Unusable_key
      | Error (C.Error.Closed | C.Error.Busy | C.Error.Provider_unavailable | C.Error.Crypto_failure
              | C.Error.Authentication_failed) -> Failed
      | Ok (private_key, public_key) ->
          Fun.protect ~finally:(fun () ->
            C.Signing.destroy_private_key private_key; C.Signing.destroy_public_key public_key) @@ fun () ->
          match sign runtime private_key public_key unsigned with
          | Ok t -> Signed t
          | Error _ -> Failed

let issue ~output request =
  let* output = match output with
    | Some output when canonical output && output_directory (Filename.dirname output) -> Ok output
    | Some _ | None -> invalid_output () in
  let* _ = unsigned_of request ~grant:(String.make 32 '0') ~now_ms:(now_ms ()) in
  let* key_file = match Sys.getenv_opt key_file_setting with
    | None -> missing_key ()
    | Some path when private_file_path path -> Ok path
    | Some _ -> unusable_key () in
  let signed =
    try Eio_main.run @@ fun env ->
      let grant = nonce env in
      match unsigned_of request ~grant ~now_ms:(now_ms ()) with
      | Error _ as e -> Ok e
      | Ok unsigned ->
          K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime ->
            Ok (match sign_with_seed runtime key_file unsigned with
              | Signed t -> Ok t
              | Unusable_key -> unusable_key ()
              | Failed -> unavailable ()))
    with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ | End_of_file -> Ok (unavailable ()) in
  match signed with
  | Error _ -> unavailable ()
  | Ok (Error _ as e) -> e
  | Ok (Ok t) ->
      match write_exclusive output (Bytes.of_string (G.encode t)) with
      | Ok () -> Ok (summary t)
      | Error Exists -> fail 4 "grant_file_exists" "The grant file already exists"
      | Error Write_failed -> unavailable ()
