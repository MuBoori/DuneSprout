exception Refused

let absolute path =
  String.length path <= 1024 && String.for_all (fun c -> c > ' ' && c <> '\127') path &&
  match String.split_on_char '/' path with
  | "" :: (_ :: _ as parts) -> List.for_all (fun p -> p <> "" && p <> "." && p <> "..") parts
  | _ -> false

(* The same trusted-ancestor predicate as the reviewed PQ bootstraps
   (Framework_http_pq_bootstrap.trusted_directories, Operator.trusted_directories):
   every ancestor is a real directory owned by root or the effective user and
   not group- or world-writable (a root-owned sticky directory such as /tmp's
   target is allowed). A symlinked ancestor is refused. *)
let trusted_directories path =
  let rec loop dir =
    let st = Unix.lstat dir in
    st.st_kind = Unix.S_DIR && (st.st_uid = 0 || st.st_uid = Unix.geteuid ()) &&
    (st.st_perm land 0o022 = 0 || (st.st_uid = 0 && st.st_perm land 0o1000 <> 0)) &&
    (dir = "/" || loop (Filename.dirname dir)) in
  loop path

let private_directory path =
  let st = Unix.lstat path in
  st.st_kind = Unix.S_DIR && st.st_uid = Unix.geteuid () && st.st_perm land 0o077 = 0 &&
  trusted_directories (Filename.dirname path)

(* Operator files: a regular file with one link, owned by one of [owners], not
   group- or world-writable, at most [limit] bytes. *)
let operator_file ~limit ~owners (st : Unix.stats) =
  st.st_kind = Unix.S_REG && st.st_nlink = 1 && List.mem st.st_uid owners && st.st_perm land 0o022 = 0 &&
  st.st_size <= limit

(* An installed helper: the same predicate as the PQ HTTP helper. *)
let executable_file ~limit (st : Unix.stats) =
  st.st_kind = Unix.S_REG && (st.st_uid = 0 || st.st_uid = Unix.geteuid ()) &&
  st.st_perm land 0o022 = 0 && st.st_perm land 0o100 <> 0 && st.st_size > 0 && st.st_size <= limit

(* An operator's program that runs in place: nothing copies it, so another link
   or a changed identity matters here. *)
let program_file ~limit (st : Unix.stats) =
  executable_file ~limit st && st.st_nlink = 1 && st.st_perm land 0o6000 = 0

let with_fd path flags perm f =
  let fd = Unix.openfile path flags perm in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> f fd)

(* [path] is checked by lstat (so a symlink is refused), and the opened
   descriptor must still be the same admissible file (same device, inode and
   size): a path swapped for a link or another file between the two checks is
   refused. OCaml's Unix has no O_NOFOLLOW; this is the custody check of the
   reviewed PQ HTTP bootstrap. *)
let opened ~admissible path f =
  if not (absolute path && trusted_directories (Filename.dirname path)) then raise Refused;
  let before = Unix.lstat path in
  if not (admissible before) then raise Refused;
  with_fd path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 @@ fun fd ->
  let after = Unix.fstat fd in
  if not (admissible after) || after.st_dev <> before.st_dev || after.st_ino <> before.st_ino
     || after.st_size <> before.st_size then raise Refused;
  f fd after

let read_operator_file ~limit ~owners path =
  opened ~admissible:(operator_file ~limit ~owners) path @@ fun fd { st_size = size; _ } ->
  let buffer = Bytes.create (size + 1) in
  let rec go off =
    if off = Bytes.length buffer then off
    else match Unix.read fd buffer off (Bytes.length buffer - off) with 0 -> off | n -> go (off + n) in
  if go 0 <> size then raise Refused;
  Bytes.sub_string buffer 0 size

let sha256 s = Digestif.SHA256.(to_hex (digest_string s))

(* Reads exactly [size] bytes, passes them on and returns their SHA-256. *)
let digest source size each =
  let buffer = Bytes.create 65536 in
  let rec from digest remaining =
    let amount = Unix.read source buffer 0 (min (Bytes.length buffer) (remaining + 1)) in
    if amount > remaining || (amount = 0 && remaining <> 0) then raise Refused;
    if amount = 0 then Digestif.SHA256.(to_hex (get digest))
    else (each buffer amount; from (Digestif.SHA256.feed_bytes digest buffer ~len:amount) (remaining - amount)) in
  from Digestif.SHA256.empty size

let sha256_opened source size = digest source size (fun _ _ -> ())

(* Copy the installed executable into [target] while hashing exactly the bytes
   written; only a copy whose SHA-256 equals [expected_sha256] is made
   executable. *)
let copy_verified ~admissible path target ~expected_sha256 =
  opened ~admissible path @@ fun source { st_size = size; _ } ->
  with_fd target [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] 0o600 @@ fun destination ->
  let write buffer amount = if Unix.write destination buffer 0 amount <> amount then raise Refused in
  if digest source size write <> expected_sha256 then raise Refused;
  Unix.fchmod destination 0o500

exception Cleanup_failed

(* Only a missing executable (a copy that never started) is expected. *)
let remove_snapshot (directory, executable) =
  match (try Unix.unlink executable with Unix.Unix_error (Unix.ENOENT, _, _) -> ()); Unix.rmdir directory with
  | () -> ()
  | exception (Unix.Unix_error _ | Sys_error _) -> raise Cleanup_failed

let snapshot ~admissible ~work_directory ~prefix ~name source ~expected_sha256 =
  match private_directory work_directory with
  | exception Unix.Unix_error _ -> None
  | false -> None
  | true ->
      match Filename.temp_dir ~temp_dir:work_directory ~perms:0o700 prefix "" with
      | exception Sys_error _ -> None
      | directory ->
          let made = directory, Filename.concat directory name in
          match copy_verified ~admissible source (snd made) ~expected_sha256 with
          | () -> Some made
          | exception (Refused | Unix.Unix_error _ | Sys_error _) -> remove_snapshot made; None

let released ~release run =
  match run () with
  | result -> release (); result
  | exception error ->
      let backtrace = Printexc.get_raw_backtrace () in
      (try release () with Cleanup_failed -> ());
      Printexc.raise_with_backtrace error backtrace

let manifest ~header ~fields ~max_lines text =
  let value name field =
    let prefix = name ^ "=" in
    if String.starts_with ~prefix field
    then Some (String.sub field (String.length prefix) (String.length field - String.length prefix)) else None in
  let entry line =
    let given = String.split_on_char ' ' line in
    if List.compare_lengths given fields <> 0 then None
    else
      let values = List.map2 value fields given in
      if List.mem None values then None else Some (List.filter_map Fun.id values) in
  let key = function key :: _ -> key | [] -> "" in
  let rec ascending previous = function
    | [] -> true
    | values :: rest -> String.compare previous (key values) < 0 && ascending (key values) rest in
  (* Newline-terminated: the text after the last newline must be empty. *)
  match List.rev (String.split_on_char '\n' text) with
  | "" :: reversed ->
      (match List.rev reversed with
       | first :: lines when first = header && List.compare_length_with lines max_lines <= 0 ->
           let entries = List.filter_map entry lines in
           if List.compare_lengths entries lines = 0 && ascending "" entries then Some entries else None
       | _ -> None)
  | _ -> None
