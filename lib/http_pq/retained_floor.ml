(* Private control-plane storage. The operator provisions the file separately.
   Never infer a new floor from an empty, missing or damaged journal. *)
module C = Framework_custody
type error = Busy | Unavailable | Unconfirmed
type t = {
  directory : string;
  path : string;
  fd : Unix.file_descr;
  opened : Unix.stats;
  mutable contents : string;
  mutable previous : string;
  mutable through : int64;
}

let limit = 65536
let name = "revocations-v1"

(* POSIX record locks are process-wide. A second open followed by close in
   this process could release the first scope's lock. Limit this single-
   ingress profile to one retained scope, before opening any descriptor. *)
let in_use = Atomic.make false

let checked f =
  try Ok (f ()) with
  | C.Refused | Unix.Unix_error _ | Sys_error _ -> Error Unavailable

let require b = if not b then raise C.Refused

let record previous n =
  let payload = "v1 " ^ Int64.to_string n in
  let digest = C.sha256 (previous ^ "\n" ^ payload) in
  payload ^ " " ^ digest ^ "\n", digest

let parse anchor contents =
  let rec read previous last = function
    | [""] when last >= 0L -> previous, last
    | line :: rest ->
        let n = match String.split_on_char ' ' line with
          | ["v1"; number; _] when String.length number <= 19 ->
              (match Int64.of_string_opt number with Some n -> n | None -> raise C.Refused)
          | _ -> raise C.Refused in
        let expected, digest = record previous n in
        require (n > last && line ^ "\n" = expected);
        read digest n rest
    | [] -> raise C.Refused in
  read anchor (-1L) (String.split_on_char '\n' contents)

let admissible st =
  C.operator_file ~limit ~owners:[Unix.geteuid ()] st &&
  st.Unix.st_perm = 0o600 && st.st_size > 0

let current t size =
  let same st = admissible st && st.Unix.st_dev = t.opened.st_dev &&
    st.st_ino = t.opened.st_ino && st.st_size = size in
  require (C.private_directory t.directory && same (Unix.lstat t.path) && same (Unix.fstat t.fd))

let read_back t size =
  current t size;
  let buf = Bytes.create size in
  ignore (Unix.lseek t.fd 0 Unix.SEEK_SET);
  let rec read offset =
    if offset < size then (
      let count = Unix.read t.fd buf offset (size - offset) in
      require (count > 0);
      read (offset + count)) in
  read 0;
  current t size;
  Bytes.to_string buf

let lock fd =
  try
    ignore (Unix.lseek fd 0 Unix.SEEK_SET);
    Unix.lockf fd Unix.F_TLOCK 0;
    Ok ()
  with
  | Unix.Unix_error ((Unix.EACCES | Unix.EAGAIN), _, _) -> Error Busy
  | Unix.Unix_error _ -> Error Unavailable

let ( let* ) = Result.bind

let with_open ~directory ~anchor ~minimum run =
  if not (Atomic.compare_and_set in_use false true) then Error Busy else
  Fun.protect ~finally:(fun () -> Atomic.set in_use false) @@ fun () ->
    let path = Filename.concat directory name in
    let* opened, fd = checked (fun () ->
      require (C.absolute path && C.private_directory directory);
      let st = Unix.lstat path in
      require (admissible st);
      st, Unix.openfile path [Unix.O_RDWR; Unix.O_APPEND; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0) in
    let scope () =
      let* () = lock fd in
      let* t = checked (fun () ->
        let t = {directory; path; fd; opened; contents=""; previous=anchor; through=0L} in
        let contents = read_back t opened.st_size in
        let previous, through = parse anchor contents in
        require (through >= minimum);
        Unix.fsync fd;
        let parent = Unix.openfile directory [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 in
        Fun.protect (fun () -> Unix.fsync parent) ~finally:(fun () -> Unix.close parent);
        current t opened.st_size;
        {t with contents; previous; through}) in
      Ok (run t) in
    match scope () with
    | result -> (match checked (fun () -> Unix.close fd) with
        | Ok () -> result | Error _ -> Error Unconfirmed)
    | exception exn ->
        let trace = Printexc.get_raw_backtrace () in
        ignore (checked (fun () -> Unix.close fd));
        Printexc.raise_with_backtrace exn trace

(* A synchronous control-plane update. No yield between checking the old
   generation, making retirement durable and fencing the in-memory peer. *)
let advance t requested =
  checked (fun () ->
    require (read_back t (String.length t.contents) = t.contents);
    if requested > t.through then (
      let line, digest = record t.previous requested in
      let next = t.contents ^ line in
      require (String.length next <= limit);
      require (Unix.single_write_substring t.fd line 0 (String.length line) = String.length line);
      Unix.fsync t.fd;
      require (read_back t (String.length next) = next);
      t.contents <- next;
      t.previous <- digest;
      t.through <- requested))
