(* The calling CLI provides reviewed path components and a completion marker.
   The newly reserved workspace is private to the creating operating-system user. *)
type error = Unsafe_parent | Exists | Interrupted | Unavailable

let sync_dir path =
  let fd = Unix.openfile path [Unix.O_RDONLY;Unix.O_CLOEXEC] 0 in
  Fun.protect ~finally:(fun () -> Unix.close fd) (fun () -> Unix.fsync fd)

let create path content =
  let fd = Unix.openfile path [Unix.O_WRONLY;Unix.O_CREAT;Unix.O_EXCL;Unix.O_CLOEXEC] 0o600 in
  let channel = Unix.out_channel_of_descr fd in
  Fun.protect ~finally:(fun () -> close_out_noerr channel) (fun () ->
    output_string channel content;
    flush channel;
    Unix.fsync fd)

let publish ~name ~marker files =
  let claimed = ref false in
  try
    let parent = Unix.stat "." in
    if parent.st_uid <> Unix.geteuid () || parent.st_perm land 0o022 <> 0 then
      Error Unsafe_parent
    else begin
      Unix.mkdir name 0o700;
      claimed := true;
      let rec directories path acc =
        let parent = Filename.dirname path in
        if parent = "." then acc else directories parent (parent :: acc) in
      let dirs = List.fold_left (fun acc (path,_) -> directories path acc) [] files
        |> List.sort_uniq String.compare in
      List.iter (fun dir -> Unix.mkdir (Filename.concat name dir) 0o700) dirs;
      List.iter (fun (path,contents) ->
        if path <> marker then create (Filename.concat name path) contents) files;
      List.iter (fun dir -> sync_dir (Filename.concat name dir)) (List.rev dirs);
      sync_dir name;
      (* A zero-byte file makes the final O_EXCL create the publication step. *)
      create (Filename.concat name marker) (List.assoc marker files);
      sync_dir name;
      sync_dir ".";
      Ok ()
    end
  with
  | Unix.Unix_error (Unix.EEXIST,_,_) when not !claimed -> Error Exists
  | Unix.Unix_error _ | Sys_error _ ->
      Error (if !claimed then Interrupted else Unavailable)
