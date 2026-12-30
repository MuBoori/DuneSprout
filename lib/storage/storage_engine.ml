open Framework_storage_internal

type runner = {run:'a. (unit -> 'a) -> 'a; check:unit -> unit}
let synchronous = {run=(fun f -> f ());check=(fun () -> ())}

type t = {
  runner : runner;
  max_operations : int;
  root : Unix.file_descr;
  owner : Domain.id;
  max_bytes : int;
  mutable active : bool;
  mutable operations : int;
}

let max_bytes_supported = 1_048_576
let max_chunk = 65_536
let max_chunks = 256
let ( let* ) = Result.bind

external open_directory : Unix.file_descr -> string -> Unix.file_descr = "framework_storage_open_directory"
external open_reader : Unix.file_descr -> string -> Unix.file_descr = "framework_storage_open_reader"

(* What a reader has to find again at the end: whole seconds and nanoseconds, because a float would lose some. *)
type seen = {bytes:int64; seconds:int64; nanoseconds:int}
external inspect_object : Unix.file_descr -> seen = "framework_storage_inspect_object"
external open_temporary : Unix.file_descr -> string -> Unix.file_descr = "framework_storage_open_temporary"
external staging_name : unit -> string = "framework_storage_staging_name"
external synchronize : Unix.file_descr -> unit = "framework_storage_synchronize"

(* What a call that makes or ends a name did. A refusal, after which surely nothing changed, is a [Unix_error]. *)
type change = Changed | Unclear
external publish : Unix.file_descr -> string -> string -> change = "framework_storage_publish"
external unlink_temporary : Unix.file_descr -> string -> unit = "framework_storage_unlink_temporary"
external unlink_object : Unix.file_descr -> string -> change = "framework_storage_unlink_object"

(* For the calls of [Unix]: the native functions above do it themselves. *)
let rec uninterrupted f = try f () with Unix.Unix_error (Unix.EINTR,_,_) -> uninterrupted f

let close fd = try Unix.close fd with Unix.Unix_error _ -> ()
let with_fd fd f = Fun.protect ~finally:(fun () -> close fd) (fun () -> f fd)
let private_directory fd =
  let stats = Unix.LargeFile.fstat fd in
  stats.st_kind = Unix.S_DIR && stats.st_uid = Unix.geteuid () && stats.st_perm land 0o077 = 0

let io f =
  try f () with
  | Unix.Unix_error (Unix.ENOENT,_,_) -> Error Not_found
  | Unix.Unix_error ((Unix.EACCES | Unix.EPERM | Unix.ELOOP | Unix.ENOTDIR
                     | Unix.EISDIR | Unix.ENXIO),_,_) -> Error Forbidden
  | Unix.Unix_error _ -> Error Unavailable

(* For the content of a file that is open. An error there says nothing about the key or its rights. *)
let transfer f = try f () with Unix.Unix_error _ -> Error Unavailable

let with_state ~runner ~max_operations ~path ~max_bytes f =
  if max_bytes < 1 || max_bytes > max_bytes_supported ||
     max_operations < 1 || max_operations > 16 then Error Invalid_limit else
  if String.length path > 4096 then Error Forbidden else
  let valid component =
    String.length component >= 1 && String.length component <= 255 &&
    component <> "." && component <> ".." && not (String.contains component '\000') in
  match String.split_on_char '/' path with
  | "" :: (_ :: _ as components)
      when List.compare_length_with components 32 <= 0 && List.for_all valid components ->
      let rec descend fd = function
        | [] ->
            if not (private_directory fd) then Error Forbidden
            else Ok (Unix.dup ~cloexec:true fd)
        | component :: rest ->
            with_fd (open_directory fd component) (fun next -> descend next rest) in
      runner.check ();
      let* root = runner.run (fun () -> io (fun () ->
        with_fd (uninterrupted (fun () -> Unix.openfile "/" [Unix.O_RDONLY; Unix.O_CLOEXEC] 0)) (fun fd -> descend fd components))) in
      let store = {root;runner;max_operations;owner=Domain.self ();max_bytes;active=true;operations=0} in
      Fun.protect ~finally:(fun () ->
        store.active <- false;
        if store.operations = 0 then runner.run (fun () -> close root))
        (fun () -> runner.check (); Ok (f store))
  | _ -> Error Forbidden

let live store = Domain.self () = store.owner && store.active

let at_parent store key f =
  let rec descend fd = function
    | [name] -> Ok (Unix.dup ~cloexec:true fd, name)
    | component :: rest ->
        with_fd (open_directory fd component) (fun child ->
          if private_directory child then descend child rest else Error Forbidden)
    | [] -> Error Invalid_key in
  let* directory, name = store.runner.run (fun () -> io (fun () ->
    descend store.root (Key.segments key))) in
  Fun.protect ~finally:(fun () -> store.runner.run (fun () -> close directory))
    (fun () ->
      if not (live store) then Error Closed else
      let () = store.runner.check () in
      f directory name)

let with_operation store key f =
  if not (live store) then Error Closed
  else if store.operations >= store.max_operations then Error Busy
  else (
    store.runner.check ();
    store.operations <- store.operations + 1;
    Fun.protect ~finally:(fun () ->
      store.operations <- store.operations - 1;
      if not store.active && store.operations = 0 then store.runner.run (fun () -> close store.root))
      (fun () -> at_parent store key f))

(* Every check of an object that is read is made on its descriptor, first in [with_object] and at the end in [unchanged].
   So it is read to its end although its name is replaced, moved or removed meanwhile, and nothing is tried again. *)
let with_object directory name f = with_fd (open_reader directory name) (fun file -> f file (inspect_object file))

let unchanged file seen =
  match inspect_object file with
  | {bytes; seconds; nanoseconds} ->
      Int64.equal bytes seen.bytes && Int64.equal seconds seen.seconds && Int.equal nanoseconds seen.nanoseconds
  | exception Unix.Unix_error _ -> false

let read store key =
  with_operation store key (fun directory name ->
    let result = store.runner.run (fun () -> io (fun () -> with_object directory name (fun file seen ->
      if Int64.compare seen.bytes (Int64.of_int store.max_bytes) > 0 then Error Too_large
      else transfer (fun () ->
        let size = Int64.to_int seen.bytes in
        let bytes = Bytes.create (size + 1) in
        let rec fill offset =
          if offset > size then offset else
          let count = uninterrupted (fun () -> Unix.read file bytes offset (size + 1 - offset)) in
          if count = 0 then offset else fill (offset + count) in
        let observed = fill 0 in
        if observed = size && unchanged file seen then Ok (Bytes.sub_string bytes 0 size)
        else Error Unavailable)))) in
    store.runner.check ();
    if live store then result else Error Closed)

let staging_file directory =
  match let name = staging_name () in name, open_temporary directory name with
  | staged -> Ok staged
  | exception Unix.Unix_error _ -> Error Unavailable

(* Confirms a change of a name in this directory. *)
let confirm directory = function
  | Unclear -> Error Commit_unknown
  | Changed ->
      match synchronize directory with
      | () -> Ok ()
      | exception Unix.Unix_error _ -> Error Commit_unknown

let remove store key =
  with_operation store key (fun directory name ->
    store.runner.run (fun () ->
      let* change = io (fun () ->
        match unlink_object directory name with
        | change -> Ok change
        | exception Unix.Unix_error ((Unix.EAGAIN | Unix.EWOULDBLOCK),_,_) -> Error Busy) in
      confirm directory change))

let create_stream store key next =
  with_operation store key (fun directory name ->
    let* temporary,fd = store.runner.run (fun () -> staging_file directory) in
    let published = ref false in
    Fun.protect ~finally:(fun () -> store.runner.run (fun () ->
      close fd;
      if not !published then
        try unlink_temporary directory temporary with Unix.Unix_error _ -> ())) (fun () ->
      let rec write chunk offset =
        if offset = String.length chunk then Ok () else
        let count = uninterrupted (fun () ->
          Unix.single_write_substring fd chunk offset (String.length chunk - offset)) in
        if count = 0 then Error Unavailable else write chunk (offset + count) in
      let rec consume total chunks =
        if not (live store) then Error Closed else
        let () = store.runner.check () in
        let* part = next () in
        if not (live store) then Error Closed else
        let () = store.runner.check () in
        match part with
        | None -> Ok ()
        | Some chunk ->
            let size = String.length chunk in
            if size = 0 then Error Invalid_chunk
            else if size > max_chunk || size > store.max_bytes - total || chunks = max_chunks then Error Too_large
            else
              let* () = store.runner.run (fun () -> transfer (fun () -> write chunk 0)) in
              consume (total + size) (chunks + 1) in
      let* () = consume 0 0 in
      let* () = store.runner.run (fun () -> transfer (fun () -> synchronize fd; Ok ())) in
      if not (live store) then Error Closed else
      let () = store.runner.check () in
      store.runner.run (fun () ->
        match publish directory temporary name with
        | change ->
            published := change = Changed;
            confirm directory change
        | exception Unix.Unix_error (Unix.EEXIST,_,_) -> Error Exists
        | exception Unix.Unix_error _ -> Error Unavailable)))

let create store key data =
  if not (live store) then Error Closed
  else if String.length data > store.max_bytes then Error Too_large
  else
    let offset = ref 0 in
    create_stream store key (fun () ->
      if !offset = String.length data then Ok None else
      let count = min max_chunk (String.length data - !offset) in
      let chunk = String.sub data !offset count in
      offset := !offset + count;
      Ok (Some chunk))

let ordinary state =
  make ~read:(read state) ~create:(create state) ~create_stream:(create_stream state)

let with_root ~runner ~max_operations ~path ~max_bytes f =
  with_state ~runner ~max_operations ~path ~max_bytes (fun state -> f (ordinary state))

let with_provider ~runner ~max_operations ~path ~max_bytes f =
  with_state ~runner ~max_operations ~path ~max_bytes (fun state ->
    f (ordinary state) (remove state))
