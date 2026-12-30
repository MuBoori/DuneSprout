module Path = Eio.Path

let with_directory parent name use =
  let path = Path.(parent / name) in
  let observe () = Path.stat ~follow:false path in
  let expected =
    try observe () with
    | Eio.Exn.Io (Eio.Fs.E (Eio.Fs.Not_found _), _) ->
        (try Path.mkdir ~perm:0o755 path with
         | Eio.Exn.Io (Eio.Fs.E (Eio.Fs.Already_exists _), _) -> ());
        observe () in
  if expected.kind <> `Directory then Error () else
  Path.with_subtree path (fun opened ->
    let actual = Path.stat ~follow:false opened in
    if actual.kind = `Directory && expected.dev = actual.dev && expected.ino = actual.ino
    then use opened else Error ())

(* All path components come from the enclosing generator's checked plan. *)
let write ~cwd ~parent ~directory ~filename source =
  try Path.with_subtree cwd (fun root ->
    with_directory root parent (fun parent ->
      with_directory parent directory (fun directory ->
        Path.save ~follow:false ~create:(`Exclusive 0o644) Path.(directory / filename) source;
        Ok ())))
  with Eio.Io _ | Sys_error _ | Unix.Unix_error _ -> Error ()
