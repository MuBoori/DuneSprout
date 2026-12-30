type containment = Tree | Group

type program = { path : string; descriptor : Unix.file_descr; stats : Unix.stats }
let program ~path ~descriptor stats = { path; descriptor; stats }

let discard program = Unix.close program.descriptor

let same_place (a : Unix.stats) (b : Unix.stats) = a.st_dev = b.st_dev && a.st_ino = b.st_ino
let same_file (a : Unix.stats) (b : Unix.stats) =
  same_place a b && a.st_size = b.st_size && a.st_nlink = b.st_nlink && a.st_mtime = b.st_mtime
  && a.st_ctime = b.st_ctime

(* The system refused to look, for example because the process has no free
   descriptor. That says nothing about the file (Amendment 7). *)
exception Not_looked

(* [None]: there is nothing at that path, or not for this user any more. *)
let looked look = match look () with
  | seen -> Some seen
  | exception Unix.Unix_error ((Unix.ENOENT | Unix.ENOTDIR | Unix.ELOOP | Unix.EACCES | Unix.EPERM
                               | Unix.ENAMETOOLONG), _, _) -> None
  | exception Unix.Unix_error _ -> raise_notrace Not_looked

(* The path too: a directory above it may have been exchanged, which leaves the
   open file as it was. *)
let unchanged program =
  let same look = match looked look with Some seen -> same_file seen program.stats | None -> false in
  same (fun () -> Unix.fstat program.descriptor) && same (fun () -> Unix.lstat program.path)

type guard = { copy : string; as_made : Unix.stats }
let seen_guard copy =
  match looked (fun () -> Unix.lstat copy) with
  | Some st when st.st_kind = Unix.S_REG && st.st_uid = Unix.geteuid () && st.st_perm = 0o500 && st.st_nlink = 1 ->
      Some { copy; as_made = st }
  | Some _ | None -> None

let still_guard { copy; as_made } =
  match seen_guard copy with Some now -> same_file now.as_made as_made | None -> false

(* [Unix.readdir] raises [End_of_file] for an error too, so the end counts only
   once both of the entries that every directory has were seen. *)
let only_dots next =
  let rec from ~self ~parent = match next () with
    | "." -> from ~self:true ~parent
    | ".." -> from ~self ~parent:true
    | _ -> false
    | exception End_of_file -> if self && parent then true else raise_notrace Not_looked in
  from ~self:false ~parent:false

(* Not [Sys.readdir], whose exception holds the path and no error number. *)
let empty location =
  looked (fun () ->
    let entries = Unix.opendir location in
    Fun.protect ~finally:(fun () -> Unix.closedir entries) (fun () -> only_dots (fun () -> Unix.readdir entries)))
  = Some true

type directory = { location : string; made : Unix.stats }
let seen_directory location =
  match looked (fun () -> Unix.lstat location) with
  | Some st when st.st_kind = Unix.S_DIR && st.st_uid = Unix.geteuid () && st.st_perm = 0o500 && empty location ->
      Some { location; made = st }
  | Some _ | None -> None

let still { location; made } =
  match seen_directory location with Some now -> same_place now.made made | None -> false

(* At startup what cannot be looked at is refused. *)
let guard copy = try seen_guard copy with Not_looked -> None
let directory location = try seen_directory location with Not_looked -> None

type entry = { name : string; program : program option; disabled : Error.disabled_reason option Atomic.t }
type place = { guard : guard; directory : directory; containment : containment }
type t = { place : place option; entries : entry list }

let refused reason names =
  { place = None;
    entries = List.map (fun name -> { name; program = None; disabled = Atomic.make (Some reason) }) names }

let make ~guard directory containment programs =
  let entry (name, checked) = match checked with
    | Ok program -> { name; program = Some program; disabled = Atomic.make None }
    | Error reason -> { name; program = None; disabled = Atomic.make (Some reason) } in
  { place = Some { guard; directory; containment }; entries = List.map entry programs }

type launch = { guard : string; working_directory : string; containment : containment; path : string;
                base_name : string; descriptor : Unix.file_descr }

let disable_entry entry reason = ignore (Atomic.compare_and_set entry.disabled None (Some reason))
let disable_all t reason = List.iter (fun entry -> disable_entry entry reason) t.entries
let find t name = List.find_opt (fun entry -> entry.name = name) t.entries
let disable t name reason = Option.iter (fun entry -> disable_entry entry reason) (find t name)

(* Disables what has changed. *)
let look_again t place entry program =
  if not (still place.directory && still_guard place.guard) then disable_all t Error.Guard_refused
  else if not (unchanged program) then disable_entry entry Error.Changed

let admit t name =
  let disabled entry = Option.map (fun reason -> Error.Program_disabled reason) (Atomic.get entry.disabled) in
  match t.place, find t name with
  | Some place, Some ({ program = Some program; _ } as entry) ->
      (match if disabled entry = None then look_again t place entry program with
       | exception Not_looked -> Error Error.Guard_broken
       | () ->
           match disabled entry with
           | Some error -> Error error
           | None -> Ok { guard = place.guard.copy; working_directory = place.directory.location;
                          containment = place.containment; path = program.path;
                          base_name = Filename.basename program.path; descriptor = program.descriptor })
  | _, Some entry -> Error (Option.value (disabled entry) ~default:(Error.Program_disabled Error.Not_configured))
  | _, None -> Error (Error.Program_disabled Error.Not_configured)

let states t = List.map (fun entry -> entry.name, Atomic.get entry.disabled) t.entries
let containment t = Option.map (fun (place : place) -> place.containment) t.place

let close t =
  disable_all t Error.Guard_refused;
  List.iter (fun entry -> Option.iter discard entry.program) t.entries
