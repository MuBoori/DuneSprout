(* The shared custody checks on real files (outbound-02 Task 1). An owner that
   a test run by an ordinary user cannot give to a file is set in the stat
   record; for directories an existing one of another user is looked up. *)
module C = Framework_custody

let euid = Unix.geteuid ()
let owners = [0; euid]
let counter = ref 0
let base = lazy (Unix.realpath (Filename.temp_dir ~perms:0o700 "fw-custody-" ""))

let fresh name = incr counter; Filename.concat (Lazy.force base) (Printf.sprintf "%d-%s" !counter name)
let directory ?(mode = 0o700) ?parent name =
  let path = match parent with None -> fresh name | Some parent -> Filename.concat parent name in
  Unix.mkdir path 0o700; Unix.chmod path mode; path
let file ?(mode = 0o600) ?parent content =
  let path = match parent with None -> fresh "file" | Some parent -> Filename.concat parent "file" in
  Out_channel.with_open_bin path (fun out -> output_string out content);
  Unix.chmod path mode; path
let content path = In_channel.with_open_bin path In_channel.input_all
let mode path = (Unix.lstat path).st_perm

(* An operation that blocks fails its case after 5 s instead of hanging. *)
let bounded operation =
  let previous = Sys.signal Sys.sigalrm (Sys.Signal_handle (fun _ -> failwith "blocked for 5 s")) in
  ignore (Unix.alarm 5);
  Fun.protect operation ~finally:(fun () -> ignore (Unix.alarm 0); Sys.set_signal Sys.sigalrm previous)

let holds name expected got = Alcotest.(check bool) name expected got
let refused name operation = Alcotest.check_raises name C.Refused (fun () -> ignore (operation ()))
let read ?(limit = 64) path = C.read_operator_file ~limit ~owners path

let absolute () =
  List.iter (fun path -> holds path true (C.absolute path)) ["/a"; "/a/b.c"; "/..a"; "/" ^ String.make 1023 'a'];
  List.iter (fun path -> holds (String.escaped path) false (C.absolute path))
    [""; "a"; "a/b"; "/"; "//a"; "/a/"; "/a//b"; "/./a"; "/a/."; "/../a"; "/a/.."; "/a b"; "/a\nb"; "/a\000"; "/a\127";
     "/" ^ String.make 1024 'a']

(* A real directory of another user that only its owner makes inadmissible. *)
let foreign_directory admissible =
  if euid = 0 then (
    let path = directory "foreign" in
    Unix.chown path 12345 (-1); Some path)
  else
    let matches path = match Unix.lstat path with
      | st -> st.st_kind = Unix.S_DIR && admissible st && C.trusted_directories (Filename.dirname path)
      | exception Unix.Unix_error _ -> false in
    let below parent = match Sys.readdir parent with
      | names -> Array.sort compare names; List.map (Filename.concat parent) (Array.to_list names)
      | exception Sys_error _ -> [] in
    List.find_opt matches ("/root" :: List.concat_map below
      ["/private/var"; "/private/var/db"; "/var"; "/var/lib"; "/var/cache"; "/var/spool"; "/var/log"])

let trusted () =
  let ok = directory "ok" in
  holds "owned" true (C.trusted_directories ok);
  holds "root" true (C.trusted_directories "/");
  holds "world-readable" true (C.trusted_directories (directory ~mode:0o755 "readable"));
  List.iter (fun (name, mode) ->
    let writable = directory ~mode name in
    let below = directory ~parent:writable "below" in
    holds name false (C.trusted_directories writable);
    holds (name ^ " ancestor") false (C.trusted_directories below))
    (["group-writable", 0o720; "world-writable", 0o702]
     @ if euid = 0 then [] else ["sticky, not root's", 0o1777]);
  let link = fresh "link" in
  let inside = directory ~parent:ok "inside" in
  Unix.symlink ok link;
  holds "symlink" false (C.trusted_directories link);
  holds "symlinked ancestor" false (C.trusted_directories (Filename.concat link (Filename.basename inside)));
  holds "file" false (C.trusted_directories (file "x"))

let sticky () =
  let path = Unix.realpath "/tmp" in
  let st = Unix.lstat path in
  if st.st_uid = 0 && st.st_perm land 0o1002 = 0o1002 then holds path true (C.trusted_directories path)
  else Alcotest.skip ()

let trusted_owner () =
  match foreign_directory (fun st -> not (List.mem st.st_uid owners) && st.st_perm land 0o022 = 0) with
  | None -> Alcotest.skip ()
  | Some path -> holds "another user's directory" false (C.trusted_directories path)

let private_directory () =
  holds "private" true (C.private_directory (directory "private"));
  List.iter (fun mode -> holds (Printf.sprintf "%o" mode) false (C.private_directory (directory ~mode "shared")))
    [0o740; 0o720; 0o710; 0o704; 0o702; 0o701];
  let link = fresh "link" in
  Unix.symlink (directory "target") link;
  holds "symlink" false (C.private_directory link);
  holds "file" false (C.private_directory (file ~mode:0o700 "x"));
  let writable = directory ~mode:0o770 "writable" in
  holds "untrusted ancestor" false (C.private_directory (directory ~parent:writable "below"))

let private_owner () =
  match foreign_directory (fun st -> st.st_uid <> euid && st.st_perm land 0o077 = 0) with
  | None -> Alcotest.skip ()
  | Some path -> holds "another user's directory" false (C.private_directory path)

let rows check rows = List.iter (fun (name, expected, stats) -> holds name expected (check stats)) rows
let other = euid + 1

let operator_file () =
  let st = Unix.lstat (file "0123456789") in
  let check = C.operator_file ~limit:10 ~owners in
  rows check [
    "owned", true, st; "root's", true, {st with st_uid = 0}; "another user's", false, {st with st_uid = other};
    "readable by all", true, {st with st_perm = 0o644};
    "group-writable", false, {st with st_perm = 0o620}; "world-writable", false, {st with st_perm = 0o602};
    "two links", false, {st with st_nlink = 2}; "no link", false, {st with st_nlink = 0};
    "symlink", false, {st with st_kind = Unix.S_LNK}; "directory", false, {st with st_kind = Unix.S_DIR};
    "fifo", false, {st with st_kind = Unix.S_FIFO};
    "one over the limit", false, {st with st_size = 11}; "empty", true, {st with st_size = 0} ];
  holds "root is not a listed owner" false
    (C.operator_file ~limit:10 ~owners:[other] {st with st_uid = 0})

let executable_file () =
  let st = Unix.lstat (file ~mode:0o500 "0123456789") in
  rows (C.executable_file ~limit:10) [
    "owned", true, st; "root's", true, {st with st_uid = 0}; "another user's", false, {st with st_uid = other};
    "installed", true, {st with st_perm = 0o755}; "two links", true, {st with st_nlink = 2};
    "group-writable", false, {st with st_perm = 0o520}; "world-writable", false, {st with st_perm = 0o502};
    "not executable", false, {st with st_perm = 0o600}; "executable by others only", false, {st with st_perm = 0o611};
    "symlink", false, {st with st_kind = Unix.S_LNK}; "directory", false, {st with st_kind = Unix.S_DIR};
    "one over the limit", false, {st with st_size = 11}; "empty", false, {st with st_size = 0} ]

let program_file () =
  let st = Unix.lstat (file ~mode:0o500 "0123456789") in
  let with_perm st_perm = {st with st_perm} in
  rows (C.program_file ~limit:10) [
    "owned", true, st; "root's", true, {st with st_uid = 0}; "installed", true, with_perm 0o755;
    "another user's", false, {st with st_uid = other}; "two links", false, {st with st_nlink = 2};
    "no link", false, {st with st_nlink = 0}; "setuid", false, with_perm 0o4755; "setgid", false, with_perm 0o2755;
    "sticky", true, with_perm 0o1755; "group-writable", false, with_perm 0o520;
    "world-writable", false, with_perm 0o502; "not executable", false, with_perm 0o600;
    "symlink", false, {st with st_kind = Unix.S_LNK}; "directory", false, {st with st_kind = Unix.S_DIR};
    "one over the limit", false, {st with st_size = 11}; "empty", false, {st with st_size = 0} ];
  (* The rules of a copied helper are unchanged: it runs only as a copy with a mode of its own. *)
  rows (C.executable_file ~limit:10) ["setuid", true, with_perm 0o4755; "setgid", true, with_perm 0o2755]

let read_file () =
  Alcotest.(check string) "content" "a\000b\n" (read (file "a\000b\n"));
  Alcotest.(check string) "empty" "" (read (file ""));
  Alcotest.(check string) "at the limit" "12345678" (read ~limit:8 (file "12345678"));
  refused "one over the limit" (fun () -> read ~limit:8 (file "123456789"));
  refused "owner" (fun () -> C.read_operator_file ~limit:8 ~owners:[other] (file "x"));
  refused "group-writable" (fun () -> read (file ~mode:0o620 "x"));
  refused "world-writable" (fun () -> read (file ~mode:0o602 "x"));
  let linked = file "x" in
  Unix.link linked (fresh "second");
  refused "two links" (fun () -> read linked);
  let link = fresh "link" in
  Unix.symlink (file "x") link;
  refused "symlink" (fun () -> read link);
  refused "directory" (fun () -> read (directory "directory"));
  let fifo = fresh "fifo" in
  Unix.mkfifo fifo 0o600;
  refused "fifo" (fun () -> read fifo);
  let writable = directory ~mode:0o720 "writable" in
  refused "untrusted ancestor" (fun () -> read (file ~parent:writable "x"));
  let real = directory "real" in
  ignore (file ~parent:real "x");
  let alias = fresh "alias" in
  Unix.symlink real alias;
  refused "symlinked ancestor" (fun () -> read (Filename.concat alias "file"));
  let twisted = Printf.sprintf "%s/../%s/file" real (Filename.basename real) in
  refused "not canonical" (fun () -> read twisted);
  match read (fresh "missing") with
  | _ -> Alcotest.fail "a missing file was read"
  | exception Unix.Unix_error (Unix.ENOENT, _, _) -> ()

(* Linux reports size 0 for a /proc file that has content, and a whole page
   for a shorter /sys file. *)
let read_length path size () =
  match Unix.lstat path with
  | st when C.operator_file ~limit:65536 ~owners st && st.st_size = size ->
      refused "not its size" (fun () -> read ~limit:65536 path)
  | _ | exception Unix.Unix_error _ -> Alcotest.skip ()

(* [admissible] runs on the lstat result first and on the opened descriptor
   second, so [change] in its first call falls exactly between the checks. *)
let changed ~admissible change path =
  let calls = ref 0 in
  let result = try C.opened path (fun _ (st : Unix.stats) -> Ok st.st_size) ~admissible:(fun st ->
      incr calls;
      let accepted = admissible st in
      if !calls = 1 then change ();
      accepted) with C.Refused -> Error () in
  result, !calls

let any (_ : Unix.stats) = true
let executable limit = C.executable_file ~limit
let outcome = Alcotest.(pair (result int unit) int)
let same_file () =
  Alcotest.check outcome "unchanged" (Ok 3, 2) (changed ~admissible:any ignore (file "abc"));
  Alcotest.check outcome "refused before it is opened" (Error (), 1)
    (changed ~admissible:(fun _ -> false) ignore (file "abc"));
  let path = file "abc" in
  let descriptor = C.opened ~admissible:any path (fun fd (st : Unix.stats) ->
    Alcotest.(check int) "size" 3 st.st_size;
    let reopened = Unix.lstat path and held = Unix.fstat fd in
    holds "the checked file" true (reopened.st_ino = held.st_ino); fd) in
  match Unix.fstat descriptor with
  | _ -> Alcotest.fail "the descriptor was left open"
  | exception Unix.Unix_error (Unix.EBADF, _, _) -> ()

(* What the caller keeps as the file's identity is what was judged, also when
   the file is made setuid right after. *)
let judged_stats () =
  let path = file ~mode:0o500 "abc" in
  let judged = ref None in
  let admissible st = let accepted = C.program_file ~limit:3 st in
    if !judged <> None then Unix.chmod path 0o4500;
    judged := Some st; accepted in
  C.opened ~admissible path (fun fd given ->
    Alcotest.(check int) "the file has changed since" 0o4500 (Unix.fstat fd).st_perm;
    holds "the judged stats" true (Some given = !judged);
    holds "admissible" true (C.program_file ~limit:3 given))

let swapped_file () =
  let path = file "abc" in
  Alcotest.check outcome "another file of the same size" (Error (), 2)
    (changed ~admissible:any (fun () -> Unix.rename (file "xyz") path) path);
  let path = file "abc" in
  let target = file "xyz" in
  Alcotest.check outcome "a symlink to another file" (Error (), 2)
    (changed ~admissible:any (fun () -> Unix.unlink path; Unix.symlink target path) path);
  let path = file "abc" in
  Alcotest.check outcome "the same file, longer" (Error (), 2)
    (changed ~admissible:any (fun () ->
       Out_channel.with_open_gen [Open_append] 0 path (fun out -> output_string out "d")) path);
  let path = file "abc" in
  Alcotest.check outcome "the same file, now group-writable" (Error (), 2)
    (changed ~admissible:(C.operator_file ~limit:8 ~owners) (fun () -> Unix.chmod path 0o620) path)

let swapped_fifo () =
  let path = file "abc" in
  Alcotest.check outcome "a FIFO without a writer" (Error (), 2)
    (bounded (fun () -> changed ~admissible:any (fun () -> Unix.unlink path; Unix.mkfifo path 0o600) path))

(* An alarm does not carry over to a child, so each child sets its own. *)
let alarmed operation = ignore (Unix.alarm 5); exit (operation ())

(* This program started again: [--holds DEV INO] exits 3 when one of its
   descriptors above 2 is that file, [--copy SOURCE TARGET] is below. *)
external descriptor : int -> Unix.file_descr = "%identity"
let start arguments = Unix.create_process arguments.(0) arguments Unix.stdin Unix.stdout Unix.stderr
let finish pid = match Unix.waitpid [] pid with
  | _, Unix.WEXITED status -> status
  | _, (Unix.WSIGNALED signal | Unix.WSTOPPED signal) -> failwith (Printf.sprintf "child ended by signal %d" signal)
let inherited path =
  let st = Unix.stat path in
  finish (start [|Sys.executable_name; "--holds"; string_of_int st.st_dev; string_of_int st.st_ino|])
let holds_file dev ino =
  let same fd = match Unix.fstat (descriptor fd) with
    | st -> st.st_dev = dev && st.st_ino = ino
    | exception Unix.Unix_error _ -> false in
  if List.exists same (List.init 253 (fun i -> i + 3)) then 3 else 0

let source_not_inherited () =
  bounded @@ fun () ->
  let path = file "abc" in
  let shared = Unix.openfile path [Unix.O_RDONLY] 0 in
  Alcotest.(check int) "control: an inherited descriptor is seen" 3
    (Fun.protect ~finally:(fun () -> Unix.close shared) (fun () -> inherited path));
  Alcotest.(check int) "source" 0 (C.opened ~admissible:any path (fun _ _ -> inherited path))

(* With a file size limit of 0 the first write to the target raises SIGXFSZ.
   Its handler runs before the target is closed, at
   the latest when [Unix.close] is entered. *)
let copy_limited source target =
  let seen = ref 4 in
  Sys.set_signal Sys.sigxfsz (Sys.Signal_handle (fun _ -> seen := inherited target));
  match C.copy_verified ~admissible:(executable 3) source target ~expected_sha256:(C.sha256 "abc") with
  | () -> 5
  | exception Unix.Unix_error (Unix.EFBIG, _, _) -> !seen
  | exception _ -> 6

let target_not_inherited () =
  bounded @@ fun () ->
  let source = file ~mode:0o500 "abc" in
  Alcotest.(check int) "target" 0 (finish (start
    [|"/bin/sh"; "-c"; "ulimit -f 0 && exec \"$0\" \"$@\""; Sys.executable_name; "--copy"; source; fresh "target"|]))

let digest = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

let copy () =
  Alcotest.(check string) "sha256" digest (C.sha256 "abc");
  let target = fresh "target" in
  C.copy_verified ~admissible:(executable 3) (file ~mode:0o500 "abc") target ~expected_sha256:digest;
  Alcotest.(check string) "copied" "abc" (content target);
  Alcotest.(check int) "executable by its owner only" 0o500 (mode target);
  let large = String.init 200_000 (fun i -> Char.chr (i * 7 land 255)) in
  let target = fresh "target" in
  C.copy_verified ~admissible:(executable 200_000) (file ~mode:0o500 large) target ~expected_sha256:(C.sha256 large);
  holds "several blocks" true (content target = large)

let opened_digest () =
  let of_size size text = C.opened ~admissible:any (file text) (fun fd _ -> C.sha256_opened fd size) in
  Alcotest.(check string) "whole" digest (of_size 3 "abc");
  let large = String.init 200_000 (fun i -> Char.chr (i * 7 land 255)) in
  Alcotest.(check string) "several blocks" (C.sha256 large) (of_size 200_000 large);
  refused "longer" (fun () -> of_size 3 "abcd");
  refused "shorter" (fun () -> of_size 3 "ab")

let copy_refused () =
  let copy ?(limit = 3) ?(expected_sha256 = digest) source target =
    C.copy_verified ~admissible:(executable limit) source target ~expected_sha256 in
  let target = fresh "target" in
  refused "another digest" (fun () -> copy (file ~mode:0o500 "abd") target);
  Alcotest.(check int) "a refused copy is not executable" 0o600 (mode target);
  refused "uppercase digest" (fun () ->
    copy ~expected_sha256:(String.uppercase_ascii digest) (file ~mode:0o500 "abc") (fresh "target"));
  let before name source =
    let target = fresh "target" in
    refused name (fun () -> copy source target);
    holds (name ^ ": nothing written") false (Sys.file_exists target) in
  before "one over the limit" (file ~mode:0o500 "abcd");
  before "empty" (file ~mode:0o500 "");
  before "not executable" (file "abc");
  before "group-writable" (file ~mode:0o520 "abc");
  let link = fresh "link" in
  Unix.symlink (file ~mode:0o500 "abc") link;
  before "symlink" link;
  before "untrusted ancestor" (file ~parent:(directory ~mode:0o702 "writable") ~mode:0o500 "abc");
  let existing = file "kept" in
  (match copy (file ~mode:0o500 "abc") existing with
   | () -> Alcotest.fail "an existing target was replaced"
   | exception Unix.Unix_error (Unix.EEXIST, _, _) -> ());
  Alcotest.(check string) "existing target" "kept" (content existing)

let entries directory = List.sort compare (Array.to_list (Sys.readdir directory))

let snapshots () =
  let work = directory "work" in
  let source = file ~mode:0o500 "abc" in
  let snapshot ?(work_directory = work) ?(source = source) ?(expected_sha256 = digest) () =
    C.snapshot ~admissible:(executable 3) ~work_directory ~prefix:"fw-x-" ~name:"helper" source ~expected_sha256 in
  (match snapshot () with
   | None -> Alcotest.fail "refused"
   | Some (made, executable as both) ->
       Alcotest.(check string) "in the work directory" work (Filename.dirname made);
       holds "named" true (String.starts_with ~prefix:"fw-x-" (Filename.basename made));
       Alcotest.(check int) "private" 0o700 (mode made);
       Alcotest.(check string) "the executable" (Filename.concat made "helper") executable;
       Alcotest.(check int) "its mode" 0o500 (mode executable);
       C.remove_snapshot both;
       Alcotest.(check (list string)) "removed" [] (entries work);
       Alcotest.check_raises "removed twice" C.Cleanup_failed (fun () -> C.remove_snapshot both));
  let none name result =
    holds name true (result = None);
    Alcotest.(check (list string)) (name ^ ": nothing left") [] (entries work) in
  none "another digest" (snapshot ~expected_sha256:(C.sha256 "x") ());
  none "a missing source" (snapshot ~source:(fresh "missing") ());
  none "a source that is not executable" (snapshot ~source:(file "abc") ());
  none "a missing work directory" (snapshot ~work_directory:(fresh "missing") ());
  let shared = directory ~mode:0o750 "shared" in
  none "a work directory that is not private" (snapshot ~work_directory:shared ());
  Alcotest.(check (list string)) "nothing was made in it" [] (entries shared);
  match snapshot () with
  | None -> Alcotest.fail "refused"
  | Some (made, executable as both) ->
      ignore (file ~parent:made "x");
      Alcotest.check_raises "something else is in it" C.Cleanup_failed (fun () -> C.remove_snapshot both);
      holds "the executable is removed all the same" false (Sys.file_exists executable)

let releases () =
  let calls = ref 0 in
  let quiet () = incr calls and failing () = incr calls; raise C.Cleanup_failed in
  Alcotest.(check int) "result" 7 (C.released ~release:quiet (fun () -> 7));
  Alcotest.check_raises "a failed release is reported" C.Cleanup_failed
    (fun () -> ignore (C.released ~release:failing (fun () -> 7)));
  Alcotest.check_raises "after an exception" Exit (fun () -> C.released ~release:quiet (fun () -> raise Exit));
  Alcotest.check_raises "the first exception wins" Exit (fun () -> C.released ~release:failing (fun () -> raise Exit));
  Alcotest.(check int) "once each" 4 !calls

let manifest () =
  let parse = C.manifest ~header:"h.v1" ~fields:["name"; "path"] ~max_lines:2 in
  let same name expected text = Alcotest.(check (option (list (list string)))) name expected (parse text) in
  same "two lines" (Some [["a"; "/x"]; ["b"; ""]]) "h.v1\nname=a path=/x\nname=b path=\n";
  same "no lines" (Some []) "h.v1\n";
  same "a value may hold =" (Some [["a=b"; "=c"]]) "h.v1\nname=a=b path==c\n";
  List.iter (fun text -> same (String.escaped text) None text)
    [""; "h.v1"; "\nh.v1\n"; "h.v2\n"; "h.v1 \n"; "h.v1\r\n"; "h.v1\nname=a path=/x"; "h.v1\nname=a path=/x\n\n";
     "h.v1\n\nname=a path=/x\n"; "h.v1\nname=a path=/x\r"; "h.v1\n# note\n"; "h.v1\n# two words\n"; "h.v1\nname=a\n";
     "h.v1\nname=a path=/x more=1\n"; "h.v1\npath=/x name=a\n"; "h.v1\nname=a  path=/x\n"; "h.v1\n name=a path=/x\n";
     "h.v1\nname=a path=/x \n"; "h.v1\nname=a\tpath=/x\n"; "h.v1\nNAME=a path=/x\n"; "h.v1\nname=a path\n";
     "h.v1\nname= path=/x\n"; "h.v1\nname=a path=/x\nname=a path=/y\n"; "h.v1\nname=b path=/x\nname=a path=/y\n";
     "h.v1\nname=a path=/x\nname=b path=/x\nname=c path=/x\n"]

let rec remove path =
  match (Unix.lstat path).st_kind with
  | Unix.S_DIR -> Array.iter (fun name -> remove (Filename.concat path name)) (Sys.readdir path); Unix.rmdir path
  | _ -> Unix.unlink path

let run () =
  let case name run = Alcotest.test_case name `Quick run in
  Fun.protect ~finally:(fun () -> remove (Lazy.force base)) @@ fun () ->
  Alcotest.run ~and_exit:false "custody" [
    "paths", [case "absolute" absolute];
    "directories", [case "modes, links and ancestors" trusted; case "root-owned sticky directory" sticky;
                    case "owner" trusted_owner; case "private" private_directory; case "private owner" private_owner];
    "files", [case "operator file" operator_file; case "executable file" executable_file; case "program file" program_file;
              case "manifest" manifest;
              case "read" read_file; case "longer than its size (Linux)" (read_length "/proc/version" 0);
              case "shorter than its size (Linux)" (read_length "/sys/devices/system/cpu/online" 4096);
              case "opened once and closed" same_file; case "the judged stats are handed on" judged_stats; case "changed between the checks" swapped_file;
              case "a FIFO between the checks" swapped_fifo; case "source not inherited" source_not_inherited];
    "snapshots", [case "made and removed" snapshots; case "released" releases];
    "copies", [case "verified" copy; case "digest of an opened file" opened_digest; case "refused" copy_refused;
               case "target not inherited" target_not_inherited] ]

let () = match Sys.argv with
  | [|_; "--holds"; dev; ino|] -> alarmed (fun () -> holds_file (int_of_string dev) (int_of_string ino))
  | [|_; "--copy"; source; target|] -> alarmed (fun () -> copy_limited source target)
  | _ -> run ()
