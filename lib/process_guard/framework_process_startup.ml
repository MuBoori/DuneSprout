module I = Framework_process_internal
module E = I.Error
module N = I.Installation
module C = Framework_custody
module Configuration = Framework_core.Configuration

type settings = { guard : string; work_directory : string; program_file : string }
type error = Invalid_settings

let settings ~guard ~work_directory ~program_file =
  if C.absolute guard && C.absolute work_directory && C.absolute program_file
  then Ok { guard; work_directory; program_file } else Error Invalid_settings

let settings_of_environment ~read =
  match read "FRAMEWORK_PROCESS_GUARD", read "FRAMEWORK_PROCESS_WORK_DIRECTORY",
        read "FRAMEWORK_PROCESS_PROGRAM_FILE" with
  | None, None, None -> Ok None
  | Some guard, Some work_directory, Some program_file ->
      Result.map Option.some (settings ~guard ~work_directory ~program_file)
  | _ -> Error Invalid_settings

let guard_limit = 32 * 1024 * 1024
let program_limit = 256 * 1024 * 1024
let program_file_limit = 16 * 1024
let program_file_lines = 64

let sha256_syntax text =
  String.length text = 64 && String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) text

let parse_programs text =
  let entry = function
    | [name; path; sha256] when C.absolute path && sha256_syntax sha256 -> Some (name, path, sha256)
    | _ -> None in
  Option.bind (C.manifest ~header:"framework.process.programs.v1" ~fields:["program"; "path"; "sha256"]
                 ~max_lines:program_file_lines text) @@ fun lines ->
  let entries = List.filter_map entry lines in
  if List.compare_lengths entries lines = 0 then Some entries else None

(* {2 Files that have just changed}

   Change times move in steps of some milliseconds, so a write in the same step
   as the last one shows in no field of the file. A file is therefore trusted
   only when its change time is [settled_s] older than the start of its check:
   any later ordinary write then gets another one. The interface says what this
   does not find. *)

let settled_s = 1.0

(* What is left of the one second that a whole startup may wait. *)
type patience = { env : Eio_unix.Stdenv.base; mutable left_s : float }

let now patience = Eio.Time.now (Eio.Stdenv.clock patience.env)
let missing_s ~start (stats : Unix.stats) = stats.st_ctime +. settled_s -. start
let settled ~start stats = missing_s ~start stats <= 0.

(* Whether the file may be checked again, from the beginning. The 2 ms are for
   a wall clock that runs a little slower than the sleep. *)
let waited patience ~start stats =
  let missing = missing_s ~start stats in
  missing <= patience.left_s && (
    patience.left_s <- patience.left_s -. missing;
    Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock patience.env) (missing +. 0.002);
    true)

(* {2 The guard} *)

let rec snapshot patience (s : settings) ~expected_sha256 =
  let start = now patience and young = ref None in
  let admissible stats =
    C.executable_file ~limit:guard_limit stats && (settled ~start stats || (young := Some stats; false)) in
  match C.snapshot ~admissible ~work_directory:s.work_directory ~prefix:"fw-process-guard-" ~name:"guard" s.guard
          ~expected_sha256, !young with
  | None, Some stats when waited patience ~start stats -> snapshot patience s ~expected_sha256
  | made, _ -> made

let linux = String.starts_with ~prefix:"linux" Process_system.name
let containment, clean_word = if linux then N.Tree, "tree_clean" else N.Group, "group_clean"

type probe = Exited of int * string | Failed | Late

let judge environment = function
  | Exited (0, line) when line = "v1 probe " ^ clean_word ^ "\n" ->
      (match containment, environment with
       | N.Group, Configuration.Production -> Error E.Containment_unavailable
       | N.(Tree | Group), _ -> Ok containment)
  (* exit_containment and exit_unproved of guard.c *)
  | Exited ((13 | 20), _) -> Error E.Containment_unavailable
  | Exited _ | Failed | Late -> Error E.Guard_refused

let refuses_user environment euid = environment = Configuration.Production && euid = 0

(* The probe's own limits add up to 9 s. On expiry the switch is released,
   which sends SIGKILL to the guard and reaps it. *)
let probe_deadline_s = 10.0
let guard_environment = [| "LC_ALL=C" |]

let probe env ~guard ~directory =
  let clock = Eio.Stdenv.mono_clock env and mgr = Eio.Stdenv.process_mgr env in
  match Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock probe_deadline_s) @@ fun () ->
    Eio.Switch.run @@ fun sw ->
    (* Every stream is a real descriptor: for another flow Eio would add a
       copying fiber that this switch waits for (outbound-01 E9). *)
    let null = Eio_unix.Fd.of_unix ~sw ~close_unix:true (Unix.openfile "/dev/null" [Unix.O_RDWR; Unix.O_CLOEXEC] 0) in
    let control, _to_control = Eio_unix.pipe sw in
    let report, to_report = Eio_unix.pipe sw in
    let child = Eio_unix.Process.spawn_unix ~sw mgr ~cwd:Eio.Path.(Eio.Stdenv.fs env / directory)
        ~fds:[0, null, `Blocking; 1, null, `Blocking; 2, null, `Blocking;
              3, Eio_unix.Resource.fd control, `Blocking; 4, Eio_unix.Resource.fd to_report, `Blocking]
        ~env:guard_environment ~executable:guard [guard; "--probe"] in
    Eio.Flow.close to_report;
    let answer = Eio.Buf_read.(take_all (of_flow ~max_size:64 report)) in
    match Eio.Process.await child with
    | `Exited status -> Exited (status, answer)
    | `Signaled _ -> Failed
  with
  | answer -> answer
  | exception Eio.Time.Timeout -> Late
  (* Eio reports a failed start in several ways, one of them [Failure] with the
     system's text. None may leave; only the caller's cancellation goes on. *)
  | exception _ -> Eio.Fiber.check (); Failed

(* mkdir's mode passes through the umask, and on Linux a directory in a setgid
   one becomes setgid too. The guard accepts exactly 0500. *)
let working_directory path =
  match Unix.mkdir path 0o500; Unix.chmod path 0o500 with
  | () -> N.directory path
  | exception Unix.Unix_error _ -> None

(* {2 The programs} *)

(* ELF on Linux. On macOS Mach-O of 32 or 64 bits, or a universal file, whose
   magic is also that of a Java class: there the next number is a version of 45
   or more, here the number of architectures. *)
let native head =
  if linux then String.starts_with ~prefix:"\x7fELF" head
  else String.length head = 8 && match String.get_int32_be head 0 with
    | 0xCFFAEDFEl | 0xCEFAEDFEl -> true
    | 0xCAFEBABEl | 0xCAFEBABFl ->
        let architectures = String.get_int32_be head 4 in
        architectures > 0l && architectures < 45l
    | _ -> false

let head fd =
  let buffer = Bytes.create 8 in
  let rec fill off = match Unix.read fd buffer off (8 - off) with
    | 0 -> off
    | n -> if off + n = 8 then 8 else fill (off + n) in
  let size = fill 0 in
  ignore (Unix.lseek fd 0 Unix.SEEK_SET);
  Bytes.sub_string buffer 0 size

exception Young of Unix.stats

let rec check_program patience path sha256 =
  let start = now patience in
  if not (I.Program.valid_argv0 (Filename.basename path)) then Error E.Name_refused
  (* [stats] are the ones that were judged, from before the content is hashed,
     so that a later write is seen as a change. *)
  else match C.opened ~admissible:(C.program_file ~limit:program_limit) path @@ fun fd stats ->
    if not (settled ~start stats) then raise_notrace (Young stats)
    else if not (native (head fd)) then Error E.Not_native
    else if C.sha256_opened fd stats.st_size <> sha256 then Error E.Digest_mismatch
    else Ok (N.program ~path ~descriptor:(Unix.dup ~cloexec:true fd) stats)
  with
  | checked -> checked
  | exception Young stats -> if waited patience ~start stats then check_program patience path sha256 else Error E.Changed
  | exception (C.Refused | Unix.Unix_error _) -> Error E.Path_refused

(* Hashing holds the domain. Between two files other fibers run, and a
   cancelled startup stops there. A sleep and not a yield: the scheduler may
   resume a yielding fiber before it has looked at a due timer or a ready
   descriptor, and those are what cancels. *)
let each_program patience check names =
  let checked = ref [] in
  let next name =
    Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock patience.env) 0.001;
    checked := (name, check name) :: !checked in
  match List.iter next names with
  | () -> List.rev !checked
  | exception error ->
      let backtrace = Printexc.get_raw_backtrace () in
      List.iter (fun (_, state) -> Result.iter N.discard state) !checked;
      Printexc.raise_with_backtrace error backtrace

let check_programs patience names path =
  let entries = match C.read_operator_file ~limit:program_file_limit ~owners:[Unix.geteuid ()] path with
    | exception (C.Refused | Unix.Unix_error _) -> None
    | text -> parse_programs text in
  match entries with
  | Some entries when List.for_all (fun (name, _, _) -> List.mem name names) entries ->
      each_program patience (fun name ->
        match List.find_opt (fun (listed, _, _) -> listed = name) entries with
        | Some (_, path, sha256) -> check_program patience path sha256
        | None -> Error E.Not_configured) names
  | Some _ | None -> List.map (fun name -> name, Error E.Program_file_invalid) names

(* {2 The start} *)

type program_state = { name : string; state : (N.containment, E.disabled_reason) result }

let state_json states =
  `List (List.map (fun { name; state } ->
    `Assoc (("name", `String name) :: match state with
      | Error reason -> ["disabled", `String (E.disabled_label reason)]
      | Ok N.Tree -> ["cleanup", `String "tree_clean"; "address_space_limit", `Bool true]
      | Ok N.Group -> ["cleanup", `String "group_clean"; "address_space_limit", `Bool false])) states)

type started = { installation : N.t; states : program_state list }

exception Cleanup_failed = C.Cleanup_failed

let with_started env ~environment ~expected_sha256 settings registry run =
  let names = List.map (fun (I.Program.Program p) -> (I.Program.declaration p).name) (I.Registry.programs registry) in
  let finish installation =
    let state (name, disabled) =
      { name; state = match N.containment installation, disabled with
          | Some containment, None -> Ok containment
          | _, Some reason -> Error reason
          | None, None -> Error E.Not_configured } in
    run { installation; states = List.map state (N.states installation) } in
  let refused reason = finish (N.refused reason names) in
  match settings with
  | None -> refused E.Not_configured
  | Some _ when refuses_user environment (Unix.geteuid ()) -> refused E.Guard_refused
  | Some s ->
      let patience = { env; left_s = settled_s } in
      match snapshot patience s ~expected_sha256 with
      | None -> refused E.Guard_refused
      | Some (parent, guard as made) ->
          let path = Filename.concat parent "work" in
          let directory = ref None in
          (* A directory that was there and is gone may be somewhere else. *)
          let release () =
            let removed = match Unix.rmdir path with
              | () -> true
              | exception Unix.Unix_error (Unix.ENOENT, _, _) -> Option.is_none !directory
              | exception Unix.Unix_error _ -> false in
            C.remove_snapshot made;
            if not removed then raise Cleanup_failed in
          C.released ~release @@ fun () ->
          directory := working_directory path;
          match !directory, N.guard guard with
          | None, _ | _, None -> refused E.Guard_refused
          | Some directory, Some copy ->
              match judge environment (probe env ~guard ~directory:path) with
              | Error reason -> refused reason
              | Ok containment ->
                  let installation = N.make ~guard:copy directory containment (check_programs patience names s.program_file) in
                  Fun.protect ~finally:(fun () -> N.close installation) (fun () -> finish installation)
