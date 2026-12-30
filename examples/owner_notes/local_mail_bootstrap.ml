(* Reviewed local starter wiring. Only the explicit worker opens a sender. *)
module C = Framework_crypto
module K = Framework_crypto_bootstrap
module P = Framework_db.Postgres
let ( let* ) = Result.bind

type error = Invalid | Unavailable

let local () = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("test" | "development") -> Ok ()
  | _ -> Error Invalid
let required setting = Option.to_result ~none:Invalid (Sys.getenv_opt setting)
let fixed result = Result.map_error (fun _ -> Unavailable) result
let input result = Result.map_error (fun _ -> Invalid) result

let canonical path =
  String.length path <= 1024 && String.is_valid_utf_8 path &&
  String.for_all (fun c -> c >= ' ' && c <> '\127') path &&
  match String.split_on_char '/' path with
  | "" :: (_ :: _ as parts) -> List.for_all (fun p -> p <> "" && p <> "." && p <> "..") parts
  | _ -> false

let private_directory path =
  canonical path &&
  try let s = Unix.lstat path in
    s.st_kind = Unix.S_DIR && s.st_uid = Unix.geteuid () && s.st_perm land 0o077 = 0
  with Unix.Unix_error _ -> false

let private_file_path path = canonical path && private_directory (Filename.dirname path)

let key_path setting =
  let* path = required setting in
  if private_file_path path then Ok path else Error Invalid

let with_fd path flags mode f =
  let fd = Unix.openfile path flags mode in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> f fd)

let key_metadata s =
  Unix.(s.st_kind = S_REG && s.st_uid = geteuid () && s.st_perm land 0o7777 = 0o600 &&
    s.st_nlink = 1 && s.st_size = 32)

let with_key purpose ~key_id path runtime run =
  let buffer = Bytes.create 33 in
  let read () =
    try
      let expected = Unix.lstat path in
      if not (private_file_path path && key_metadata expected) then Error Invalid else
      with_fd path [Unix.O_RDONLY;Unix.O_CLOEXEC;Unix.O_NONBLOCK] 0 (fun fd ->
        let actual = Unix.fstat fd in
        if not (key_metadata actual && actual.st_dev = expected.st_dev && actual.st_ino = expected.st_ino)
        then Error Invalid else
        let rec load offset =
          if offset = Bytes.length buffer then Error Invalid
          else
            let size = Unix.read fd buffer offset (Bytes.length buffer - offset) in
            if size > 0 then load (offset + size)
            else if offset = 32 then Ok (Bytes.sub buffer 0 32) else Error Invalid in
        load 0)
    with Unix.Unix_error _ -> Error Invalid in
  let* seed = Fun.protect ~finally:(fun () -> Bytes.fill buffer 0 33 '\000') read in
  let* key = Fun.protect ~finally:(fun () -> Bytes.fill seed 0 32 '\000') (fun () ->
    fixed (K.Provisioning.encryption_key_of_master runtime purpose ~id:key_id seed)) in
  Fun.protect ~finally:(fun () -> C.Encryption.destroy_key key) @@ fun () ->
  let* keys = fixed (C.Encryption.keyring ~current:key ~previous:[]) in
  run keys

let with_runtime env ?(max_waiting=0) run =
  let* result = fixed (K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env)
      ~workers:1 ~max_waiting (fun runtime -> Ok (run runtime))) in
  result

let with_pool env config run =
  let stdenv = (env :> Caqti_eio.stdenv) in
  let* result = fixed (P.with_pool ~stdenv config (fun pool ->
    let* () = P.use pool (fun _ -> Ok ()) in Ok (run pool))) in
  result

let write_key path seed =
  try
    with_fd path [Unix.O_WRONLY;Unix.O_CREAT;Unix.O_EXCL;Unix.O_CLOEXEC] 0o600 (fun fd ->
      let rec write offset =
        if offset < 32 then (
          let count = Unix.write fd seed offset (32-offset) in
          if count = 0 then raise End_of_file;
          write (offset + count)) in
      Unix.fchmod fd 0o600;
      write 0; Unix.fsync fd);
    with_fd (Filename.dirname path) [Unix.O_RDONLY;Unix.O_CLOEXEC] 0 Unix.fsync;
    Ok ()
  with Unix.Unix_error _ | End_of_file -> Error Unavailable

let capture ~directory_setting ~executable_setting =
  let* directory = required directory_setting in
  let* executable = required executable_setting in
  if not (private_directory directory && private_file_path executable) then Error Invalid else
  try
    let s = Unix.lstat executable in
    if s.st_kind <> Unix.S_REG || s.st_uid <> Unix.geteuid () ||
       s.st_perm land 0o7022 <> 0 || s.st_perm land 0o100 = 0
    then Error Invalid
    else
      let* config = input (Mail_bootstrap.config ~executable ~timeout_seconds:3.) in
      Ok (directory,config)
  with Unix.Unix_error _ -> Error Invalid
