(* Reviewed operator audit composition shared by the demo, generated
   applications and the scheduler example: settings, the private signing
   seed file, appends, the command gate, the fatal boundary and the operator
   commands. Only [eval] (the fatal line) and [record_outcome] (the fixed
   audit_incomplete line) print; callers render every other result. Every
   entry field is a typed label, a compiled name, an error code, the
   invocation trace or a decimal. *)
module A = Framework_audit
module G = Framework_grant
module S = Framework_audit_postgres
module C = Framework_crypto
module K = Framework_crypto_bootstrap
module P = Framework_db.Postgres
let ( let* ) = Result.bind

let key_file_setting = "FRAMEWORK_AUDIT_KEY_FILE"
let public_key_setting = "FRAMEWORK_AUDIT_PUBLIC_KEY_FILE"
let writer_setting = "FRAMEWORK_AUDIT_WRITER_DATABASE_URL"
let reader_setting = "FRAMEWORK_AUDIT_READER_DATABASE_URL"
let operator_public_key_setting = "FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE"

(* One active key per installation until rotation exists. *)
let key_id_text = "framework-audit-1"
let key_id () = Result.map_error ignore (C.Key_id.make key_id_text)

let canonical path =
  String.length path <= 1024 && String.is_valid_utf_8 path &&
  String.for_all (fun c -> c >= ' ' && c <> '\127') path &&
  match String.split_on_char '/' path with
  | "" :: (_ :: _ as parts) -> List.for_all (fun p -> p <> "" && p <> "." && p <> "..") parts
  | _ -> false

(* An owned 0700 directory (no group or world bits), reached without any
   symbolic link: lstat refuses a final link and realpath refuses a link in
   an earlier component. *)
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

let write_seed path seed =
  try
    with_fd path [Unix.O_WRONLY; Unix.O_CREAT; Unix.O_EXCL; Unix.O_CLOEXEC] 0o600 (fun fd ->
      let rec write offset =
        if offset < 32 then (
          let count = Unix.write fd seed offset (32 - offset) in
          if count = 0 then raise End_of_file;
          write (offset + count)) in
      Unix.fchmod fd 0o600;
      write 0; Unix.fsync fd);
    with_fd (Filename.dirname path) [Unix.O_RDONLY; Unix.O_CLOEXEC] 0 Unix.fsync;
    Ok ()
  with
  | Unix.Unix_error (Unix.EEXIST, _, _) -> Error Exists
  | Unix.Unix_error _ | End_of_file -> Error Write_failed

(* A public key file is integrity-relevant: a regular file with one link,
   owned by the operator and not writable by group or others, in a directory
   owned by the operator or root and not writable by group or others, at a
   canonical path without links. *)
let public_key_metadata s =
  Unix.(s.st_kind = S_REG && s.st_uid = geteuid () && s.st_perm land 0o022 = 0 && s.st_nlink = 1 &&
        s.st_size <= 8192)

let public_key_path path =
  canonical path &&
  try
    let file = Unix.lstat path and directory = Unix.lstat (Filename.dirname path) in
    public_key_metadata file &&
    directory.st_kind = Unix.S_DIR && directory.st_perm land 0o022 = 0 &&
    (directory.st_uid = Unix.geteuid () || directory.st_uid = 0) &&
    Unix.realpath (Filename.dirname path) = Filename.dirname path
  with Unix.Unix_error _ -> false

(* The raw public key bytes: the file is opened without following a link and
   must be the same inode that lstat checked (OCaml's Unix has no O_NOFOLLOW;
   a link swapped in after the check is a different inode), then read to at
   most 8192 bytes of unpadded base64url text with at most one trailing
   newline. *)
let read_public_key path =
  try
    let expected = Unix.lstat path in
    if not (public_key_path path) then Error () else
    with_fd path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 (fun fd ->
      let actual = Unix.fstat fd in
      if not (public_key_metadata actual && actual.st_dev = expected.st_dev && actual.st_ino = expected.st_ino)
      then Error () else
      let buffer = Bytes.create 8193 in
      let rec load offset =
        if offset = Bytes.length buffer then Error ()
        else
          let size = Unix.read fd buffer offset (Bytes.length buffer - offset) in
          if size > 0 then load (offset + size) else Ok (Bytes.sub_string buffer 0 offset) in
      match load 0 with
      | Error () -> Error ()
      | Ok text ->
          let text = if String.ends_with ~suffix:"\n" text then String.sub text 0 (String.length text - 1) else text in
          Result.map_error ignore (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text))
  with Unix.Unix_error _ -> Error ()

(* A grant file: a regular file with one link, owned by the invoking user,
   not writable by group or others, at most [Framework_grant.max_bytes], at
   a canonical absolute path, opened as the inode lstat checked. Its bytes
   are authenticated by the signature, not by custody. *)
let grant_file_admissible ~euid s =
  Unix.(s.st_kind = S_REG && s.st_uid = euid && s.st_perm land 0o022 = 0 && s.st_nlink = 1 &&
        s.st_size <= G.max_bytes)

let grant_metadata s = grant_file_admissible ~euid:(Unix.geteuid ()) s

let read_grant path =
  try
    let expected = Unix.lstat path in
    if not (canonical path && grant_metadata expected) then Error () else
    with_fd path [Unix.O_RDONLY; Unix.O_CLOEXEC; Unix.O_NONBLOCK] 0 (fun fd ->
      let actual = Unix.fstat fd in
      if not (grant_metadata actual && actual.st_dev = expected.st_dev && actual.st_ino = expected.st_ino)
      then Error () else
      let buffer = Bytes.create (G.max_bytes + 1) in
      let rec load offset =
        if offset = Bytes.length buffer then Error ()
        else
          let size = Unix.read fd buffer offset (Bytes.length buffer - offset) in
          if size > 0 then load (offset + size) else Ok (Bytes.sub_string buffer 0 offset) in
      load 0)
  with Unix.Unix_error _ -> Error ()

(* The invocation's argv after the command name, without the one [--grant]
   option and its value, as the grant binds it. Only options before the
   first [--] are stripped: Cmdliner reads every later token, including a
   [--grant] or [--grant=VALUE], as a positional value, so the rest is kept
   verbatim (with the separator) and bound by the grant. More than one
   [--grant] before the separator (Cmdliner refuses it too) or a [--grant]
   without a value binds nothing. [None] unless argv names [operation]. *)
let bound_arguments operation argv =
  let rec strip seen = function
    | "--" :: _ as rest -> Some rest
    | "--grant" :: _ :: _ when seen -> None
    | "--grant" :: _ :: rest -> strip true rest
    | ["--grant"] -> None
    | argument :: _ when seen && String.starts_with ~prefix:"--grant=" argument -> None
    | argument :: rest when String.starts_with ~prefix:"--grant=" argument -> strip true rest
    | argument :: rest -> Option.map (List.cons argument) (strip seen rest)
    | [] -> Some [] in
  match Array.to_list argv with
  | _ :: name :: rest when name = operation -> strip false rest
  | _ -> None

let invocation_arguments operation = bound_arguments operation Sys.argv

(* {1 Invocation reference and fatal boundary} *)

(* Drawn once by [eval] before evaluation. *)
let invocation : Framework_core.Trace_id.t option ref = ref None
let reference () = !invocation

let draw_reference () =
  try Eio_main.run (fun env ->
    let bytes = Cstruct.create 16 in
    Eio.Flow.read_exact (Eio.Stdenv.secure_random env) bytes;
    Framework_core.Trace_id.Adapter.of_bytes (Cstruct.to_string bytes))
  with Failure _ | Eio.Exn.Io _ | Unix.Unix_error _ | End_of_file -> None

let fatal_line = function
  | Some trace ->
      "internal_error: Command failed unexpectedly (reference " ^ Framework_core.Trace_id.to_string trace ^ ")"
  | None -> "internal_error: Command failed unexpectedly"

(* The reference is drawn first; without entropy (for example an unsupported
   EIO_BACKEND) the original fixed line is printed. *)
let eval evaluate =
  invocation := draw_reference ();
  try evaluate () with _ ->
    close_out_noerr stdout;
    (try prerr_endline (fatal_line !invocation)
     with Sys_error _ -> close_out_noerr stderr);
    125

(* Cmdliner reads CMDLINER_LEGACY_PREFIXES through the environment it is
   given; hiding it keeps option and command names exact. *)
let command_environment name =
  if name = "CMDLINER_LEGACY_PREFIXES" then None else Sys.getenv_opt name

(* {1 Appends and the gate} *)

type session = {
  config : P.runtime P.Config.t;
  key_file : string;
  application : A.application;
  version : A.version;
  operation : A.operation;
  environment : A.environment;
  trace : Framework_core.Trace_id.t;
  effect_kind : A.effect_kind;
  granted : (A.grant_ref * S.consume) option;
}

type preparation = Not_configured | Unavailable | Ready of session

let configured () =
  List.exists (fun name -> Option.is_some (Sys.getenv_opt name)) [writer_setting; key_file_setting]

(* Production always requires the audit. Development and test run without
   entries only when no audit setting is present; any present setting makes
   the audit mandatory, so a partial or broken configuration fails closed. *)
let prepare ~environment ~application:(name, version) ~operation ~trace =
  if environment <> A.Production && not (configured ()) then Not_configured else
  let session =
    let* config = Result.map_error ignore
        (Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.writer_binding) in
    let* key_file = match Sys.getenv_opt key_file_setting with
      | Some path when private_file_path path -> Ok path
      | Some _ | None -> Error () in
    let* application = Option.to_result ~none:() (A.application name) in
    let* version = Option.to_result ~none:() (A.version version) in
    let* operation = Option.to_result ~none:() (A.operation operation) in
    let* trace = Option.to_result ~none:() trace in
    Ok {config; key_file; application; version; operation; environment; trace; effect_kind = A.Database_write;
        granted = None} in
  match session with Ok session -> Ready session | Error () -> Unavailable

(* Load the seed and run [run] with a signer pinned to the public key derived
   from it. Appends compare that pin with the store head's. *)
let with_signer runtime path run =
  let* seed = read_seed path in
  let* key_id = key_id () in
  let imported = Fun.protect ~finally:(fun () -> Bytes.fill seed 0 32 '\000') (fun () ->
    K.Provisioning.signing_private_key_of_seed runtime A.purpose ~id:key_id seed) in
  match imported with
  | Error _ -> Error ()
  | Ok (private_key, public_key) ->
      Fun.protect ~finally:(fun () ->
        C.Signing.destroy_private_key private_key; C.Signing.destroy_public_key public_key)
        (fun () -> match A.pinned_signer runtime private_key public_key with
           | Error _ -> Error ()
           | Ok signer -> run signer public_key)

let draft_of session event =
  Option.map (fun draft -> match session.granted with
    | Some (reference, _) -> A.granted reference draft
    | None -> draft)
    (A.draft ~application:session.application ~version:session.version ~operation:session.operation
       ~effect_kind:session.effect_kind ~environment:session.environment ~event ~trace:session.trace)

(* A granted intent consumes a use of its grant; its outcome carries it. *)
let use_of session event = match session.granted, (event : A.event) with
  | None, _ -> None
  | Some (_, consume), A.Intent -> Some (S.Consume consume)
  | Some (_, consume), A.Outcome _ -> Some (S.Carry consume)

type refusal = Audit_unavailable | Grant_unavailable | Grant_mismatch

(* In production a store that predates operator grants, or whose pins or
   installation environment do not admit the invocation, is reported as
   such; development and test keep the earlier audit_unavailable, which
   every gated command's contract already publishes. *)
let refusal_of environment (error : S.error) =
  match environment, error with
  | A.Production, Grant_unavailable -> Grant_unavailable
  | A.Production, Grant_mismatch -> Grant_mismatch
  | (A.Development | A.Test), (Grant_unavailable | Grant_mismatch)
  | _, (Full | Busy | Commit_unknown | Unsafe_role | Corrupt | Key_mismatch | Not_installed | Already_installed
        | Unavailable | Grant_expired | Grant_exhausted) -> Audit_unavailable

(* One append on its own scheduler, crypto runtime and pool. Signing runs
   outside every checkout (Framework_audit_postgres.append). Any failure,
   including Commit_unknown, is a definite error for the caller, which
   never retries; [None] when the store gave no reason. *)
let append_entry session event =
  match draft_of session event with
  | None -> Error None
  | Some draft ->
      try Eio_main.run @@ fun env ->
        let outcome = K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime ->
          Ok (with_signer runtime session.key_file (fun signer _public_key ->
            match P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) session.config (fun pool ->
                Ok (S.append ?use:(use_of session event) (S.writer pool) signer draft)) with
            | Ok (Ok _receipt) -> Ok (Ok ())
            | Ok (Error error) -> Ok (Error (Some error))
            | Error _ -> Ok (Error None)))) in
        match outcome with
        | Ok (Ok result) -> result
        | Ok (Error ()) | Error _ -> Error None
      with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> Error None

let append session event = Result.map_error ignore (append_entry session event)

let scope ~mutation ~production =
  if not mutation then None
  else match Sys.getenv_opt "FRAMEWORK_ENV" with
    | Some "development" -> Some A.Development
    | Some "test" -> Some A.Test
    | Some "production" | None -> if production then Some A.Production else None
    (* Every write command refuses this with invalid_environment before any
       effect; the audit CLI tests cover each one. *)
    | Some _ -> None

let command_failed = match A.code "command_failed" with
  | Some code -> code
  | None -> invalid_arg "command_failed"

let outcome last_failure status : A.outcome = match status with
  | 0 -> Succeeded
  | 130 -> Interrupted Sigint
  | 143 -> Interrupted Sigterm
  | _ -> Failed (Option.value ~default:command_failed (Option.bind !last_failure A.code))

let audit_incomplete () =
  try prerr_endline "audit_incomplete: Audit outcome not recorded" with Sys_error _ -> ()

(* Record the outcome. A definite failure or any ordinary exception from the
   append prints the fixed diagnostic and returns, so the caller keeps the
   body's exit status or re-raises its original exception. Every exception
   the console classifier treats as shutdown or fatal (Sys.Break,
   cancellation, Out_of_memory, Stack_overflow, also inside Eio.Exn.Multiple
   or Fun.Finally_raised) is re-raised after the diagnostic. *)
let record_outcome append event =
  match append event with
  | Ok () -> ()
  | Error () -> audit_incomplete ()
  | exception fatal when Framework_console_eio.is_shutdown fatal ->
      let backtrace = Printexc.get_raw_backtrace () in
      audit_incomplete ();
      Printexc.raise_with_backtrace fatal backtrace
  | exception _ -> audit_incomplete ()

(* An audited invocation appends [intent] before the body runs and refuses
   with audit_unavailable (exit 4) and no effect when it cannot; afterwards
   it appends the outcome. A failed outcome append keeps the body's exit
   status and prints a fixed diagnostic. *)
let gate ~application ~operation ~last_failure ~refuse environment run =
  match environment with
  | None -> run ()
  | Some environment ->
      match prepare ~environment ~application ~operation ~trace:!invocation with
      | Not_configured -> run ()
      | Unavailable -> refuse Audit_unavailable
      | Ready session ->
          match append_entry session A.Intent with
          | Error None -> refuse Audit_unavailable
          | Error (Some error) -> refuse (refusal_of environment error)
          | Ok () ->
              last_failure := None;
              let finish outcome exit_status =
                record_outcome (append session) (A.Outcome {outcome; exit_status}) in
              match run () with
              | status -> finish (outcome last_failure status) status; status
              | exception error ->
                  (* Recorded, then re-raised unchanged to the fatal boundary,
                     including cancellation and fatal runtime errors. *)
                  let backtrace = Printexc.get_raw_backtrace () in
                  finish A.Fatal 125;
                  Printexc.raise_with_backtrace error backtrace

(* What the configured audit store reports before a read: it admits work,
   it definitely does not admit work yet (a v1 store, or an upgraded store
   whose upgrade entry is not recorded; Framework_audit_postgres.admits), or
   it could not be checked. *)
type store_state = Admitting | Closed | Unchecked

let store_state config =
  try Eio_main.run @@ fun env ->
    match P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool -> Ok (S.admits (S.writer pool))) with
    | Ok (Ok ()) -> Admitting
    | Ok (Error S.Grant_unavailable) -> Closed
    | Ok (Error (S.Full | S.Busy | S.Commit_unknown | S.Unsafe_role | S.Corrupt | S.Key_mismatch
                 | S.Not_installed | S.Already_installed | S.Unavailable | S.Grant_mismatch
                 | S.Grant_expired | S.Grant_exhausted))
    | Error _ -> Unchecked
  with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> Unchecked

(* The ungranted read gate (generated applications and framework-scheduler
   until they present grants). A read is not audited here, but in
   production it runs only when the configured audit store admits work: a
   missing or invalid writer binding, a store that could not be checked and
   a store that does not admit work yet all refuse before any effect with
   grant_unavailable, as the write gate refuses. In development and test
   with an audit setting present, a store that does not admit work yet is
   audit_unavailable; without a usable binding or a definite answer the read
   runs as before. audit:verify is exempt: it is how the operator reads the
   installation an upgrade grant names. *)
let gate_read ~operation ~refuse run =
  if operation = "audit:verify" then run () else
  let environment = match Sys.getenv_opt "FRAMEWORK_ENV" with
    | Some "development" -> Some A.Development | Some "test" -> Some A.Test
    | Some "production" | None -> Some A.Production
    | Some _ -> None in
  match environment with
  | None -> run ()
  | Some environment ->
      if environment <> A.Production && not (configured ()) then run () else
      let state = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.writer_binding with
        | Error _ -> Unchecked
        | Ok config -> store_state config in
      match environment, state with
      | (A.Production | A.Development | A.Test), Admitting -> run ()
      | A.Production, (Closed | Unchecked) -> refuse Grant_unavailable
      | (A.Development | A.Test), Closed -> refuse Audit_unavailable
      | (A.Development | A.Test), Unchecked -> run ()

(* A closed allowlist: a new effect label is gated until it is reviewed. *)
let ungated_effect_permitted = function
  | "offline_read" | "workspace_write" | "listener" -> true
  | _ -> false

(* {1 Discovery: capabilities --json} *)

type admission =
  | Admitted
  | Granted of { grant_class : Framework_grant.grant_class; force : bool; audited : bool; unattended : bool }
  | Bootstrap
  | Refused

let admission_json admission : Yojson.Basic.t =
  let granted label ~grant_class ~force ~audited ~unattended =
    let uses, lifetime_ms = Framework_grant.bounds ~unattended grant_class in
    `Assoc ["admission", `String label; "class", `String (Framework_grant.class_label grant_class);
            "force", `Bool force; "audited", `Bool audited; "max_uses", `Int uses;
            "max_lifetime_s", `Int (Int64.to_int (Int64.div lifetime_ms 1000L)); "unattended", `Bool unattended] in
  match admission with
  | Admitted -> `Assoc ["admission", `String "none"]
  | Refused -> `Assoc ["admission", `String "refused"]
  | Granted {grant_class; force; audited; unattended} -> granted "grant" ~grant_class ~force ~audited ~unattended
  | Bootstrap ->
      granted "bootstrap" ~grant_class:Framework_grant.Migration ~force:true ~audited:true ~unattended:false

let local = admission_json Admitted

let capability ~name ~effect_kind ~production ~pretend =
  let variants = match pretend with
    | None -> []
    | Some preview ->
        [`Assoc ["flag", `String "--pretend"; "effect", `String "database_read"; "development", local;
                 "test", local; "production", admission_json preview]] in
  name, `Assoc ["name", `String name; "effect", `String effect_kind; "development", local; "test", local;
                "production", admission_json production; "variants", `List variants]

let external_capability ~name ~endpoints ~production =
  name, `Assoc ["name", `String name; "effect", `String "external_effect"; "development", local; "test", local;
                "production", admission_json production; "variants", `List [];
                "endpoints", `List (List.map (fun (name, cls) ->
                  `Assoc ["name", `String name; "class", `String cls]) endpoints)]

let external_process_capability ~name ~programs ~production =
  name, `Assoc ["name", `String name; "effect", `String "external_effect"; "development", local; "test", local;
                "production", admission_json production; "variants", `List []; "programs", `List programs]

let capabilities ~application:(name, version) rows =
  let rows = List.sort (fun (a, _) (b, _) -> String.compare a b) rows in
  let rec distinct = function
    | (first, _) :: ((second, _) :: _ as rest) -> first <> second && distinct rest
    | [] | [_] -> true in
  if rows = [] || List.length rows > 128 || not (distinct rows) then Error () else
  Ok (`Assoc [
    "application", `Assoc ["name", `String name; "version", `String version];
    "grant", `Assoc ["format", `String "framework.grant.v1"; "algorithm", `String "ml-dsa-65";
                     "option", `String "--grant"; "key_setting", `String operator_public_key_setting];
    "commands", `List (List.map snd rows)])

(* {1 Operator commands} *)

type failure = { status : int; code : string; message : string }
let fail status code message = Error {status; code; message}

let base64url = Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
let unavailable () = fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted"
let unusable_key_file () =
  fail 2 "invalid_configuration" "The audit key file must be a canonical absolute path in an owned 0700 directory"

let key_init () =
  let* path = match Sys.getenv_opt key_file_setting with
    | None -> fail 2 "missing_configuration" "FRAMEWORK_AUDIT_KEY_FILE is required"
    | Some path when private_file_path path -> Ok path
    | Some _ -> unusable_key_file () in
  let* key_id = Result.fold ~ok:Result.ok ~error:unavailable (key_id ()) in
  let generated =
    try Eio_main.run @@ fun env ->
      K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime ->
        let* private_key, public_key = C.Signing.generate runtime A.purpose ~id:key_id in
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
      match write_seed path seed with
      | Ok () -> Ok (`Assoc ["status", `String "created"; "key_id", `String key_id_text;
                             "public_key", `String (base64url public)])
      | Error Exists -> fail 4 "audit_key_exists" "The audit key file already exists"
      | Error Write_failed -> unavailable ()

let invalid_key () = fail 2 "invalid_configuration" "Invalid audit public key file"

let head_json (head : S.head) =
  `Assoc ["position", `Int (Int64.to_int head.position); "capacity", `Int (Int64.to_int head.capacity)]

let verify_error : S.verify_error -> _ = function
  | Store S.Unsafe_role -> fail 4 "unsafe_database_role" "The audit reader login holds unexpected privileges"
  | Store (S.Full | S.Busy | S.Commit_unknown | S.Corrupt | S.Key_mismatch | S.Not_installed | S.Already_installed
           | S.Unavailable | S.Grant_unavailable | S.Grant_mismatch | S.Grant_expired | S.Grant_exhausted) ->
      fail 4 "audit_unavailable" "Audit store unavailable"
  | Install_missing -> fail 4 "audit_install_missing" "Audit position 1 is not the install entry"
  | Installation_mismatch ->
      fail 4 "audit_installation_mismatch" "The audit head installation differs from its installation entry"
  | Grant_use_mismatch -> fail 4 "audit_grant_use_mismatch" "Audit grant uses do not match their entries"
  | Chain (A.Invalid {position; reason}) ->
      fail 4 ("audit_" ^ A.reason_code reason) (Printf.sprintf "Audit chain invalid at position %Ld" position)
  | Chain (A.Crypto _) -> fail 4 "audit_unavailable" "Audit store unavailable"
  | Truncated {head; expected} ->
      fail 4 "audit_truncated" (Printf.sprintf "Audit head %Ld is below the expected head %Ld" head expected)

let verify ~expect_head =
  let* expect_head = match expect_head with
    | None -> Ok None
    | Some text -> (match Int64.of_string_opt text with
      | Some value when value >= 0L && Int64.to_string value = text -> Ok (Some value)
      | _ -> fail 2 "invalid_expected_head" "Use a canonical non-negative decimal head position") in
  let* config = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.reader_binding with
    | Ok config -> Ok config
    | Error Framework_db.Connection_binding.Missing ->
        fail 2 "missing_configuration" "FRAMEWORK_AUDIT_READER_DATABASE_URL is required"
    | Error Framework_db.Connection_binding.Invalid ->
        fail 2 "invalid_configuration" "Invalid audit reader database configuration" in
  let* path = match Sys.getenv_opt public_key_setting with
    | None -> fail 2 "missing_configuration" "FRAMEWORK_AUDIT_PUBLIC_KEY_FILE is required"
    | Some path when public_key_path path -> Ok path
    | Some _ -> invalid_key () in
  let* raw = Result.fold ~ok:Result.ok ~error:invalid_key (read_public_key path) in
  let* key_id = Result.fold ~ok:Result.ok ~error:unavailable (key_id ()) in
  try Eio_main.run @@ fun env ->
    K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime ->
      match C.Signing.public_key_of_bytes runtime A.purpose ~id:key_id raw with
      | Error _ -> Ok (invalid_key ())
      | Ok public_key ->
          Fun.protect ~finally:(fun () -> C.Signing.destroy_public_key public_key) @@ fun () ->
          match P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
              Ok (S.verify ?expect_head (S.reader pool) runtime public_key)) with
          | Error _ -> Ok (fail 4 "audit_unavailable" "Audit store unavailable")
          | Ok (Error error) -> Ok (verify_error error)
          | Ok (Ok (v : S.verification)) ->
              Ok (Ok (`Assoc ["verified", `Int (Int64.to_int v.verified); "head", head_json v.head;
                              "installation", `String v.installation])))
    |> Result.fold ~ok:Fun.id ~error:(fun _ -> unavailable ())
  with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> unavailable ()

type store = { manifest : Framework_migrate.Migration.manifest; pins : (string * string) list }
let store manifest ~pins = {manifest; pins}

(* Install the audit store: its pinned migrations under its own ledger, the
   fixed grants and the key pin in one migration transaction, then the
   signed install entry. It cannot be audited before the store exists; the
   install entry at position 1 is its evidence. *)
let store_error (e : S.error) = match e with
  | Unsafe_role -> fail 4 "unsafe_database_role" "The audit logins hold unexpected privileges or roles"
  | Grant_unavailable -> fail 4 "grant_unavailable" "Operator grants unavailable; the command was not run"
  | Grant_mismatch -> fail 3 "grant_mismatch" "The grant does not match this invocation"
  | Grant_expired -> fail 3 "grant_expired" "The grant is outside its validity window"
  | Grant_exhausted -> fail 3 "grant_exhausted" "The grant has no remaining use"
  | Full | Busy | Commit_unknown | Corrupt | Key_mismatch | Not_installed | Already_installed | Unavailable ->
      fail 4 "audit_unavailable" "Audit store unavailable"

(* In development and test the grant refusals render as audit_unavailable,
   as the gate renders them: the grant_* codes are production codes. *)
let store_refusal environment (e : S.error) = match environment, e with
  | (A.Development | A.Test), (Grant_unavailable | Grant_mismatch) ->
      fail 4 "audit_unavailable" "Audit store unavailable"
  | _, (Unsafe_role | Grant_unavailable | Grant_mismatch | Grant_expired | Grant_exhausted | Full | Busy
        | Commit_unknown | Corrupt | Key_mismatch | Not_installed | Already_installed | Unavailable) -> store_error e

let environment_mismatch = function
  | A.Production -> fail 3 "grant_mismatch" "The grant does not match this invocation"
  | A.Development | A.Test -> fail 4 "audit_unavailable" "Audit store unavailable"

let grant_expired () = fail 3 "grant_expired" "The grant is outside its validity window"

let incomplete () =
  fail 4 "audit_install_incomplete" "Audit store installed; the install entry was not recorded"

(* A lost commit acknowledgement: the entry may or may not exist. *)
let incomplete_unknown () =
  fail 4 "audit_install_incomplete" "Audit store installed; the install entry may not have been recorded"

(* Nothing was installed for any of these, except Commit_unknown, whose
   outcome must be reconciled (audit:verify, migrate:status) and never
   retried blindly. *)
let migrator_error ~failed : Framework_migrate.Migrator.error -> _ = function
  | Store_exists -> fail 4 "audit_store_exists" "The audit store is already installed"
  | Store_pins -> fail 4 "audit_store_pin_mismatch" "The compiled audit-store migrations differ from their reviewed pins"
  | Store_missing -> fail 4 "audit_store_missing" "No audit store is installed"
  | Store_current -> fail 4 "audit_store_current" "The audit store has no pending migration"
  | Store_unsupported ->
      fail 4 "audit_store_unsupported" "The audit store's pending migrations are not the ones this upgrade applies"
  | Unsafe_ledger -> fail 4 "unsafe_migration_ledger" "Migration ledger must be owned exclusively by the migration role"
  | Database Commit_unknown -> fail 4 "commit_unknown" "Commit outcome unknown. Inspect status before further action."
  | Database (Unsafe_role) -> fail 4 "unsafe_database_role" "The migration login holds unexpected privileges or roles"
  | Database (Invalid_config | Busy | Timeout | Closed | Concurrent_use | Nested_transaction | Rollback_only
              | Conflict | Not_found | Invalid_data | Database | Unsupported_version)
  | Drift _ | Unknown _ | History_order | Irreversible _ | Invalid_steps | Rollback_target_changed
  | Apply_target_changed | Snapshot_mismatch | Snapshot_target_not_empty -> failed ()

let install_error = migrator_error ~failed:(fun () -> fail 4 "audit_install_failed" "The audit store was not installed")
let upgrade_error = migrator_error ~failed:(fun () -> fail 4 "audit_upgrade_failed" "The audit store was not upgraded")

let migrations_json migrations =
  `List (List.map (fun (version, name, checksum) ->
    `Assoc ["version", `String version; "name", `String name; "checksum", `String checksum]) migrations)

let head_fields ~position ~capacity =
  `Assoc ["position", `Int (Int64.to_int position); "capacity", `Int (Int64.to_int capacity)]

(* The installation identity both commands report and pin. *)
type identity = { pin : string; operator_pin : string; installation : string; environment : A.environment }

(* [migrations] are (version, name, checksum) in order. *)
let installed_json ~status (id : identity) migrations ~position ~capacity =
  `Assoc [
    "status", `String status; "key_pin", `String id.pin; "operator_key_pin", `String id.operator_pin;
    "installation", `String id.installation; "environment", `String (S.environment_label id.environment);
    "migrations", migrations_json migrations; "head", head_fields ~position ~capacity]

let step_rows steps = List.map (fun (step : Framework_migrate.Migrator.step) ->
  step.version, step.name, step.checksum) steps

(* The installation entry: its trace is the installation identity, so a
   resumed install appends it with the trace the installing transaction
   recorded, not this invocation's. *)
let install_draft ~application ~version ~environment ?grant trace =
  let* operation = Option.to_result ~none:() (A.operation "audit:install") in
  let* draft = Option.to_result ~none:() (A.draft ~application ~version ~operation ~effect_kind:A.Database_write
      ~environment ~event:(A.Outcome {outcome = A.Succeeded; exit_status = 0}) ~trace) in
  Ok (match grant with Some g -> A.granted g draft | None -> draft)

(* An existing store whose installing transaction committed but whose
   install entry is missing: every pinned audit-store migration is applied
   and the head is still at position 0. Only the install entry is appended,
   with the installation trace and pins the head already holds (another key
   is Key_mismatch and writes nothing). Any other existing store is refused
   unchanged. *)
let resume store ~stdenv ~migration ~writer_pool ~reader_pool ~signer ~(id : identity) ?use draft_for =
  let module M = Framework_migrate.Migrator in
  let exists () = install_error M.Store_exists in
  match M.Audit_store.status ~stdenv migration store.manifest with
  | Error _ -> exists ()
  | Ok rows ->
      let applied (row : M.status) = match row.state with M.Applied _ -> true | M.Pending -> false in
      let pinned = List.map (fun (row : M.status) -> row.version, row.checksum) rows in
      if not (List.for_all applied rows && pinned = store.pins) then exists ()
      else
        match S.read (S.reader reader_pool) ~after:0L with
        | Error e -> store_error e
        | Ok page when page.head.position <> 0L -> exists ()
        | Ok page ->
            match page.identity.installation with
            | None -> incomplete ()
            | Some installation ->
                match draft_for installation with
                | Error () -> unavailable ()
                | Ok draft ->
                    match S.append ?use (S.writer writer_pool) signer draft with
                    | Error (S.Key_mismatch | S.Already_installed) -> exists ()
                    | Error (S.Grant_mismatch | S.Grant_expired | S.Grant_exhausted | S.Grant_unavailable as e) ->
                        store_refusal id.environment e
                    | Error S.Commit_unknown -> incomplete_unknown ()
                    | Error (S.Full | S.Busy | S.Unsafe_role | S.Corrupt | S.Not_installed | S.Unavailable) ->
                        incomplete ()
                    | Ok receipt ->
                        let migrations = List.map (fun (row : M.status) -> row.version, row.name, row.checksum) rows in
                        Ok (installed_json ~status:"resumed" {id with installation} migrations
                              ~position:receipt.position ~capacity:page.head.capacity)

(* This invocation committed the store, but its install entry was refused
   as Already_installed: a concurrent [audit:install --force] resume appended
   it under the same pinned key (Already_installed is decided after the pin
   check). The store is reported [installed] only when the whole chain
   verifies with this key, so its position 1 is the signed install entry;
   otherwise the install stays incomplete. *)
let completed_by_other ~runtime ~reader_pool ~public_key ~id steps =
  match S.verify (S.reader reader_pool) runtime public_key with
  | Ok (v : S.verification) when v.verified >= 1L ->
      Ok (installed_json ~status:"installed" {id with installation = v.installation} (step_rows steps)
            ~position:v.head.position ~capacity:v.head.capacity)
  | Ok _ | Error _ -> incomplete ()

(* The grant's window, judged by database time on the installing or
   upgrading transaction. *)
let window_of (c : S.consume) = S.{not_before_ms = c.not_before_ms; expires_ms = c.expires_ms}

(* A finishing step for the migrator that records an Outside_window
   refusal in [outside] and rolls the transaction back. *)
let finishing outside step session =
  match step session with
  | Ok () -> Ok ()
  | Error S.Outside_window -> outside := true; Error Framework_db.Error.Rollback_only
  | Error S.Excess_privilege -> Error Framework_db.Error.Rollback_only
  | Error (S.Database e) -> Error e

(* The repair's finishing step: an excess writer privilege, found before or
   after the grants are applied, is recorded in [excess] and rolls the
   transaction back. *)
let repair_finishing excess step session =
  match step session with
  | Ok () -> Ok ()
  | Error S.Excess_privilege -> excess := true; Error Framework_db.Error.Rollback_only
  | Error S.Outside_window -> Error Framework_db.Error.Rollback_only
  | Error (S.Database e) -> Error e

let install_store store ~stdenv ~runtime ~migration ~writer_pool ~reader_pool ~signer ~public_key ~id ?consume
    draft_for =
  let* () = Result.fold ~ok:Result.ok ~error:store_error
      (S.ready_for_install ~writer:writer_pool ~reader:reader_pool) in
  let* draft = Result.fold ~ok:Result.ok ~error:unavailable (draft_for id.installation) in
  let use = Option.map (fun c -> S.Consume c) consume and window = Option.map window_of consume in
  let outside = ref false in
  match Framework_migrate.Migrator.Audit_store.install ~stdenv migration store.manifest ~pins:store.pins
          ~absent:S.absent
          ~finish:(finishing outside (S.seal ?window ~pin:id.pin ~operator_pin:id.operator_pin
                                        ~installation:id.installation ~environment:id.environment)) with
  | Error Store_exists ->
      resume store ~stdenv ~migration ~writer_pool ~reader_pool ~signer ~id ?use draft_for
  | Error _ when !outside -> grant_expired ()
  | Error e -> install_error e
  | Ok steps ->
      (* Committed. Check the reader login, then sign the install entry,
         which records the bootstrap grant's use in its own transaction. *)
      match S.read (S.reader reader_pool) ~after:0L with
      | Error _ -> incomplete ()
      | Ok page ->
          match S.append ?use (S.writer writer_pool) signer draft with
          | Error S.Already_installed -> completed_by_other ~runtime ~reader_pool ~public_key ~id steps
          | Error S.Commit_unknown -> incomplete_unknown ()
          | Error (S.Full | S.Busy | S.Unsafe_role | S.Corrupt | S.Key_mismatch
                   | S.Not_installed | S.Unavailable | S.Grant_unavailable | S.Grant_mismatch | S.Grant_expired
                   | S.Grant_exhausted) -> incomplete ()
          | Ok receipt ->
              Ok (installed_json ~status:"installed" id (step_rows steps) ~position:receipt.position
                    ~capacity:page.head.capacity)

(* {2 Operator grants for audit:install and audit:upgrade}

   These two commands check their own grant: the registry gate needs the
   store they create or upgrade. The order is the registry's (spec Decision
   10): the caller's production guard, the environment, a grant outside
   production (grant_invalid) or a missing one in production
   (grant_required), configuration, the operator key (operator_key_reused
   when it equals the audit key), the grant file, its decoding and signature
   (grant_invalid), its fields (grant_mismatch) and the local window with 60
   seconds of skew on not_before_ms (grant_expired). Database time decides
   the window again on the installing or upgrading transaction itself (so a
   grant that database time does not admit changes nothing) and when the
   use is consumed. *)

let operator_key_id () = Result.map_error ignore (C.Key_id.make G.key_id_text)
let skew_ms = 60_000L

let environment_of_setting () = match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some "development" -> Ok A.Development | Some "test" -> Ok A.Test | Some "production" | None -> Ok A.Production
  | Some _ -> fail 2 "invalid_environment" "FRAMEWORK_ENV must be development, test, or production"

let grant_presence environment grant =
  match environment, grant with
  | A.Production, Some path -> Ok (Some path)
  | A.Production, None -> fail 3 "grant_required" "This production command requires an operator grant"
  | (A.Development | A.Test), Some _ -> fail 3 "grant_invalid" "Grants apply only in production"
  | (A.Development | A.Test), None -> Ok None

let grant_invalid () = fail 3 "grant_invalid" "The grant is not a valid operator grant"
let grant_mismatch () = fail 3 "grant_mismatch" "The grant does not match this invocation"

let operator_key_path () = match Sys.getenv_opt operator_public_key_setting with
  | None -> fail 2 "missing_configuration" (operator_public_key_setting ^ " is required")
  | Some path when public_key_path path -> Ok path
  | Some _ -> fail 2 "invalid_configuration" "Invalid operator public key file"

(* A verified grant for [operation] with [installation], for these exact
   arguments, within the local window. *)
let checked_grant runtime operator_key ~application ~version ~operation ~installation ~arguments ~now path =
  let* bytes = Result.fold ~ok:Result.ok ~error:grant_invalid (read_grant path) in
  let* grant = match G.decode ~unattended:false bytes with
    | Ok grant -> Ok grant
    | Error (G.Malformed | G.Out_of_bounds | G.Wrong_key | G.Bad_signature | G.Unavailable) -> grant_invalid () in
  let* () = match G.verify runtime operator_key grant with
    | Ok () -> Ok ()
    | Error (G.Wrong_key | G.Bad_signature | G.Malformed | G.Out_of_bounds) -> grant_invalid ()
    | Error G.Unavailable -> unavailable () in
  let u = grant.unsigned in
  let fields_match =
    A.application_to_string u.application = application && A.version_to_string u.version = version &&
    A.operation_to_string u.operation = operation && u.grant_class = G.Migration &&
    u.installation = installation && Some u.arguments = arguments in
  if not fields_match then grant_mismatch ()
  else if Int64.add now skew_ms < u.not_before_ms || now >= u.expires_ms then
    fail 3 "grant_expired" "The grant is outside its validity window"
  else
    let* key_id = Result.fold ~ok:Result.ok ~error:unavailable (operator_key_id ()) in
    match A.grant_ref ~grant:u.grant ~key_id with
    | None -> grant_invalid ()
    | Some reference ->
        Ok (reference, S.{uses = u.uses; not_before_ms = u.not_before_ms; expires_ms = u.expires_ms;
                          operator_pin = ""; installation = u.installation})

let resolve_login setting binding = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt binding with
  | Ok config -> Ok config
  | Error Framework_db.Connection_binding.Missing -> fail 2 "missing_configuration" (setting ^ " is required")
  | Error Framework_db.Connection_binding.Invalid -> fail 2 "invalid_configuration" "Invalid audit database configuration"

(* What install and upgrade share: the checked configuration. *)
type setup = {
  environment : A.environment;
  grant_path : string option;
  migration_config : P.migration P.Config.t;
  writer_config : P.runtime P.Config.t;
  reader_config : P.runtime P.Config.t;
  key_file : string;
  operator_key_file : string;
}

let setup ~guard ~migration ~grant =
  let* () = guard () in
  let* environment = environment_of_setting () in
  let* grant_path = grant_presence environment grant in
  let* migration_config = migration () in
  let* writer_config = resolve_login writer_setting S.writer_binding in
  let* reader_config = resolve_login reader_setting S.reader_binding in
  let* () = if P.Config.same_database writer_config migration_config
               && P.Config.same_database reader_config migration_config then Ok ()
    else fail 2 "invalid_configuration" "The audit logins must use the migration database" in
  let* key_file = match Sys.getenv_opt key_file_setting with
    | None -> fail 2 "missing_configuration" "FRAMEWORK_AUDIT_KEY_FILE is required"
    | Some path when private_file_path path -> Ok path
    | Some _ -> unusable_key_file () in
  let* operator_key_file = operator_key_path () in
  Ok {environment; grant_path; migration_config; writer_config; reader_config; key_file; operator_key_file}

(* Run [f] with the pinned audit signer, the imported operator public key and
   both pins, refusing an operator key equal to the audit key. *)
let with_keys runtime setup f =
  match read_public_key setup.operator_key_file with
  | Error () -> fail 2 "invalid_configuration" "Invalid operator public key file"
  | Ok operator_raw ->
      let outcome = with_signer runtime setup.key_file (fun signer public_key ->
        match A.signer_pin signer, C.Signing.public_key_to_bytes runtime public_key with
        | None, _ | _, Error _ -> Error ()
        | Some _, Ok audit_raw when audit_raw = operator_raw ->
            Ok (fail 4 "operator_key_reused" "The operator key must differ from the audit key")
        | Some pin, Ok _ ->
            match operator_key_id () with
            | Error () -> Error ()
            | Ok id ->
            match C.Signing.public_key_of_bytes runtime G.purpose ~id operator_raw with
            | Error _ -> Ok (fail 2 "invalid_configuration" "Invalid operator public key file")
            | Ok operator_key ->
                Fun.protect ~finally:(fun () -> C.Signing.destroy_public_key operator_key) @@ fun () ->
                match G.key_pin runtime operator_key with
                | Error _ -> Error ()
                | Ok operator_pin -> Ok (f ~signer ~public_key ~pin ~operator_key ~operator_pin)) in
      match outcome with
      | Ok result -> result
      | Error () -> fail 2 "invalid_configuration" "The audit key file is unusable"

let now_ms env = Int64.of_float (Eio.Time.now (Eio.Stdenv.clock env) *. 1000.)

let with_runtime run =
  try Eio_main.run @@ fun env ->
    K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime -> Ok (run env runtime))
    |> Result.fold ~ok:Fun.id ~error:(fun _ -> unavailable ())
  with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> unavailable ()

let application_fields (name, version) =
  match A.application name, A.version version with
  | Some application, Some version -> Ok (application, version)
  | None, _ | _, None -> unavailable ()

let install store ~guard ~migration ~application:(name, version) ~grant =
  let* setup = setup ~guard ~migration ~grant in
  let* application, app_version = application_fields (name, version) in
  let* trace = Option.to_result ~none:{status = 5; code = "operation_failed";
                                      message = "Operation failed; no confidential diagnostics are emitted"}
      !invocation in
  with_runtime @@ fun env runtime ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  with_keys runtime setup @@ fun ~signer ~public_key ~pin ~operator_key ~operator_pin ->
  let* granted = match setup.grant_path with
    | None -> Ok None
    | Some path ->
        let* reference, consume = checked_grant runtime operator_key ~application:name ~version
            ~operation:"audit:install" ~installation:None
            ~arguments:(invocation_arguments "audit:install") ~now:(now_ms env) path in
        Ok (Some (reference, {consume with operator_pin})) in
  let grant = Option.map fst granted and consume = Option.map snd granted in
  let id = {pin; operator_pin; installation = Framework_core.Trace_id.to_string trace;
            environment = setup.environment} in
  let draft_for installation =
    match Framework_core.Trace_id.Adapter.of_storage installation with
    | None -> Error ()
    | Some trace -> install_draft ~application ~version:app_version ~environment:setup.environment ?grant trace in
  match P.with_pool ~stdenv setup.writer_config (fun writer_pool ->
      P.with_pool ~stdenv setup.reader_config (fun reader_pool ->
        Ok (install_store store ~stdenv ~runtime ~migration:setup.migration_config ~writer_pool ~reader_pool
              ~signer ~public_key ~id ?consume draft_for))) with
  | Ok result -> result
  | Error _ -> fail 4 "audit_unavailable" "Audit store unavailable"

let upgrade_incomplete () =
  fail 4 "audit_upgrade_incomplete" "Audit store upgraded; the upgrade entry was not recorded"

(* A lost commit acknowledgement: the entry may or may not exist. *)
let upgrade_unknown () =
  fail 4 "audit_upgrade_incomplete" "Audit store upgraded; the upgrade entry may not have been recorded"

(* A repair of a current store's grants whose intent is recorded but whose
   outcome is not. *)
let repair_incomplete () =
  fail 4 "audit_upgrade_incomplete" "Audit store grants re-applied; the upgrade outcome was not recorded"

let repair_unknown () =
  fail 4 "audit_upgrade_incomplete" "Audit store grants re-applied; the upgrade outcome may not have been recorded"

let step_rows_of rows = List.map (fun (row : Framework_migrate.Migrator.status) ->
  row.version, row.name, row.checksum) rows

(* The only pending audit-store migration audit:upgrade applies. *)
let upgrade_pending = ["add_operator_grants"]

(* [audit:upgrade]: the store must be installed (audit_store_missing) and its
   whole chain must verify with the audit key; its position-1 trace and
   environment are the installation the grant must name. The pending pinned
   migrations must be exactly add_operator_grants (audit_store_unsupported)
   and the head must pin the audit key; they commit with the grants and the
   head's installation, environment and operator pin in one transaction,
   which first checks the grant's window against database time. Then the
   signed v2 audit:upgrade outcome is appended with the grant's use. Until
   it is, the store admits nothing else; when the store is upgraded but its
   head entry is still v1, a rerun with a fresh grant appends only that
   entry ([resumed]). Nothing pending otherwise is audit_store_current. *)
let upgrade store ~guard ~migration ~application:(name, version) ~grant =
  let module M = Framework_migrate.Migrator in
  let* setup = setup ~guard ~migration ~grant in
  let* application, app_version = application_fields (name, version) in
  let* trace = Option.to_result ~none:{status = 5; code = "operation_failed";
                                      message = "Operation failed; no confidential diagnostics are emitted"}
      !invocation in
  with_runtime @@ fun env runtime ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let* rows = Result.fold ~ok:Result.ok ~error:upgrade_error
      (M.Audit_store.status ~stdenv setup.migration_config store.manifest) in
  let batch (row : M.status) = match row.state with M.Applied batch -> Some batch | M.Pending -> None in
  let applied = List.filter (fun row -> Option.is_some (batch row)) rows in
  if applied = [] then upgrade_error M.Store_missing else
  with_keys runtime setup @@ fun ~signer ~public_key ~pin ~operator_key ~operator_pin ->
  match P.with_pool ~stdenv setup.writer_config (fun writer_pool ->
      P.with_pool ~stdenv setup.reader_config (fun reader_pool ->
        Ok (match S.verify (S.reader reader_pool) runtime public_key with
          | Error error -> verify_error error
          | Ok verification ->
              let installation = verification.installation in
              let* granted = match setup.grant_path with
                | None -> Ok None
                | Some path ->
                    let* reference, consume = checked_grant runtime operator_key ~application:name ~version
                        ~operation:"audit:upgrade" ~installation:(Some installation)
                        ~arguments:(invocation_arguments "audit:upgrade") ~now:(now_ms env) path in
                    Ok (Some (reference, {consume with operator_pin})) in
              if verification.environment <> S.environment_label setup.environment then
                environment_mismatch setup.environment else
              let use = Option.map (fun (_, c) -> S.Consume c) granted in
              let window = Option.map (fun (_, c) -> window_of c) granted in
              let draft =
                let* operation = Option.to_result ~none:() (A.operation "audit:upgrade") in
                let* draft = Option.to_result ~none:() (A.draft ~application ~version:app_version ~operation
                    ~effect_kind:A.Database_write ~environment:setup.environment
                    ~event:(A.Outcome {outcome = A.Succeeded; exit_status = 0}) ~trace) in
                Ok (match granted with Some (g, _) -> A.granted g draft | None -> draft) in
              let record ~resumed migrations =
                match draft with
                | Error () -> upgrade_incomplete ()
                | Ok draft ->
                    match S.append ?use (S.writer writer_pool) signer draft with
                    | Ok receipt ->
                        Ok (`Assoc [
                          "status", `String (if resumed then "resumed" else "upgraded");
                          "operator_key_pin", `String operator_pin;
                          "installation", `String installation; "migrations", migrations_json migrations;
                          "head", head_fields ~position:receipt.position ~capacity:verification.head.capacity])
                    | Error S.Commit_unknown -> upgrade_unknown ()
                    (* A resume changed nothing before this append: a
                       concurrent rerun recorded the entry, or the grant is
                       refused. *)
                    | Error S.Already_installed when resumed -> upgrade_error M.Store_current
                    | Error (S.Grant_unavailable | S.Grant_mismatch | S.Grant_expired | S.Grant_exhausted as e)
                      when resumed -> store_refusal setup.environment e
                    | Error (S.Full | S.Busy | S.Unsafe_role | S.Corrupt | S.Key_mismatch | S.Not_installed
                             | S.Already_installed | S.Unavailable | S.Grant_unavailable | S.Grant_mismatch
                             | S.Grant_expired | S.Grant_exhausted) -> upgrade_incomplete () in
              (* The repair: its intent consumes the grant first, on a
                 writer that holds nothing beyond the exact set; only then
                 are the fixed grants applied again, and its outcome carries
                 the grant. A refused intent changes nothing; a repair whose
                 grants fail leaves the store closed with its intent
                 recorded; applied grants are always preceded by their
                 recorded intent. *)
              let repair migrations =
                let draft_with event =
                  let* operation = Option.to_result ~none:() (A.operation "audit:upgrade") in
                  let* draft = Option.to_result ~none:() (A.draft ~application ~version:app_version ~operation
                      ~effect_kind:A.Database_write ~environment:setup.environment ~event ~trace) in
                  Ok (match granted with Some (g, _) -> A.granted g draft | None -> draft) in
                match draft_with A.Intent, draft with
                | Error (), _ | _, Error () -> store_error S.Unavailable
                | Ok intent, Ok outcome ->
                    match S.append_repair_intent ?use (S.writer writer_pool) signer intent with
                    | Error e -> store_refusal setup.environment e
                    | Ok _ ->
                        let excess = ref false in
                        match M.Audit_store.repair ~stdenv setup.migration_config store.manifest ~pins:store.pins
                                ~finish:(repair_finishing excess (S.repair ~pin ~operator_pin ~installation)) with
                        | Error _ when !excess -> store_error S.Unsafe_role
                        | Error e -> upgrade_error e
                        | Ok () ->
                            let carry = Option.map (fun (_, c) -> S.Carry c) granted in
                            match S.append_repair ?use:carry (S.writer writer_pool) signer outcome with
                            | Ok receipt ->
                                Ok (`Assoc [
                                  "status", `String "repaired"; "operator_key_pin", `String operator_pin;
                                  "installation", `String installation; "migrations", migrations_json migrations;
                                  "head", head_fields ~position:receipt.position
                                    ~capacity:verification.head.capacity])
                            | Error S.Commit_unknown -> repair_unknown ()
                            | Error (S.Full | S.Busy | S.Unsafe_role | S.Corrupt | S.Key_mismatch | S.Not_installed
                                     | S.Already_installed | S.Unavailable | S.Grant_unavailable | S.Grant_mismatch
                                     | S.Grant_expired | S.Grant_exhausted) -> repair_incomplete () in
              if List.length applied = List.length rows then
                if verification.upgraded && verification.head_version = 1 then
                  (* The migrations of the latest batch are the upgrade's. *)
                  let latest = List.fold_left (fun acc row -> max acc (Option.value ~default:0 (batch row))) 0 rows in
                  record ~resumed:true (List.filter_map (fun (row : M.status) ->
                    if batch row = Some latest then Some (row.version, row.name, row.checksum) else None) rows)
                else if not verification.upgraded then upgrade_error M.Store_current
                else
                  (* A current store whose writer privileges fail the exact
                     check (its grants predate a privilege the checkout now
                     requires): record the repair's intent with the grant's
                     use, re-apply the fixed grants, then append its
                     outcome. *)
                  match S.admits (S.writer writer_pool) with
                  | Ok () -> upgrade_error M.Store_current
                  | Error S.Unsafe_role -> repair (step_rows_of rows)
                  | Error (S.Full | S.Busy | S.Commit_unknown | S.Corrupt | S.Key_mismatch | S.Not_installed
                           | S.Already_installed | S.Unavailable | S.Grant_unavailable | S.Grant_mismatch
                           | S.Grant_expired | S.Grant_exhausted as e) -> store_refusal setup.environment e
              else
              let outside = ref false in
              match M.Audit_store.upgrade ~stdenv setup.migration_config store.manifest ~pins:store.pins
                      ~pending:upgrade_pending
                      ~finish:(finishing outside (S.upgrade ?window ~pin ~operator_pin ~installation)) with
              | Error _ when !outside -> grant_expired ()
              | Error e -> upgrade_error e
              | Ok steps -> record ~resumed:false (step_rows steps)))) with
  | Ok result -> result
  | Error _ -> fail 4 "audit_unavailable" "Audit store unavailable"

(* {1 The granted production gate (spec Decision 10, steps 5-10)}

   Steps 1-4 (parsing, FRAMEWORK_ENV, a grant outside production, local-only
   and listener refusals and a write without --force) are decided by the
   registry before this runs. Everything here up to the intent append is
   local: no database connection is opened before the grant is read,
   decoded, verified and its fields and local window checked. Messages are
   fixed text and never echo grant bytes, paths or argv. *)

let required_message = "This production command requires an operator grant"
let invalid_message = "The grant is not a valid operator grant"
let mismatch_message = "The grant does not match this invocation"
let expired_message = "The grant is outside its validity window"
let exhausted_message = "The grant has no remaining use"
let unavailable_message = "Operator grants unavailable; the command was not run"
let audit_message = "Operator audit unavailable; the command was not run"

let refused status code message = Error {status; code; message}

(* Steps 6 and 7: the grant file's custody, the operator public key file,
   decoding with the registry's [unattended], the signature (after
   [before_verify]), the fields and the local window with 60 seconds of
   issuer clock skew on not_before_ms only. Runs outside every database
   checkout on its own crypto runtime. *)
let local_grant ?before_verify ~unattended ~application:(name, version) ~operation ~grant_class ~arguments
    ~installation_rule path =
  let invalid () = refused 3 "grant_invalid" invalid_message in
  let* bytes = Result.fold ~ok:Result.ok ~error:invalid (read_grant path) in
  let* key_path = match Sys.getenv_opt operator_public_key_setting with
    | Some path when public_key_path path -> Ok path
    | Some _ | None -> invalid () in
  let* raw = Result.fold ~ok:Result.ok ~error:invalid (read_public_key key_path) in
  let* grant = match G.decode ~unattended bytes with
    | Ok grant -> Ok grant
    | Error (G.Malformed | G.Out_of_bounds | G.Wrong_key | G.Bad_signature | G.Unavailable) -> invalid () in
  let* key_id = Result.fold ~ok:Result.ok ~error:invalid (operator_key_id ()) in
  let checked =
    try Eio_main.run @@ fun env ->
      K.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) ~workers:1 (fun runtime ->
        match C.Signing.public_key_of_bytes runtime G.purpose ~id:key_id raw with
        | Error _ -> Ok (invalid ())
        | Ok operator_key ->
            Fun.protect ~finally:(fun () -> C.Signing.destroy_public_key operator_key) @@ fun () ->
            match G.verify ?before_verify runtime operator_key grant with
            | Error (G.Wrong_key | G.Bad_signature | G.Malformed | G.Out_of_bounds) -> Ok (invalid ())
            | Error G.Unavailable -> Ok (refused 4 "grant_unavailable" unavailable_message)
            | Ok () ->
                match G.key_pin runtime operator_key with
                | Error _ -> Ok (refused 4 "grant_unavailable" unavailable_message)
                | Ok pin -> Ok (Ok (pin, now_ms env)))
      |> Result.fold ~ok:Fun.id ~error:(fun _ -> refused 4 "grant_unavailable" unavailable_message)
    with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> refused 4 "grant_unavailable" unavailable_message in
  let* operator_pin, now = checked in
  let u = grant.unsigned in
  let fields_match =
    A.application_to_string u.application = name && A.version_to_string u.version = version &&
    A.operation_to_string u.operation = operation && u.grant_class = grant_class &&
    installation_rule u.installation && Some u.arguments = arguments in
  if not fields_match then refused 3 "grant_mismatch" mismatch_message
  else if Int64.add now skew_ms < u.not_before_ms || now >= u.expires_ms then
    refused 3 "grant_expired" expired_message
  else
    match A.grant_ref ~grant:u.grant ~key_id with
    | None -> invalid ()
    | Some reference ->
        Ok (u, reference, S.{uses = u.uses; not_before_ms = u.not_before_ms; expires_ms = u.expires_ms;
                             operator_pin; installation = u.installation})

(* An append refusal of a granted intent, by the store's reason. *)
let granted_refusal : S.error option -> failure = function
  | Some S.Grant_unavailable -> {status = 4; code = "grant_unavailable"; message = unavailable_message}
  | Some S.Grant_mismatch -> {status = 3; code = "grant_mismatch"; message = mismatch_message}
  | Some S.Grant_expired -> {status = 3; code = "grant_expired"; message = expired_message}
  | Some S.Grant_exhausted -> {status = 3; code = "grant_exhausted"; message = exhausted_message}
  | Some (S.Full | S.Busy | S.Commit_unknown | S.Unsafe_role | S.Corrupt | S.Key_mismatch | S.Not_installed
          | S.Already_installed | S.Unavailable)
  | None -> {status = 4; code = "audit_unavailable"; message = audit_message}

let granted_with_grant ?before_verify ?(unattended = false) ~application ~operation ~grant_class ~grant ~arguments
    ~last_failure ~fail run =
  match grant with
  | None -> fail {status = 3; code = "grant_required"; message = required_message}
  | Some path ->
      match local_grant ?before_verify ~unattended ~application ~operation ~grant_class ~arguments
              ~installation_rule:Option.is_some path with
      | Error failure -> fail failure
      | Ok (unsigned, reference, consume) ->
          match prepare ~environment:A.Production ~application ~operation ~trace:!invocation with
          | Not_configured | Unavailable -> fail (granted_refusal None)
          | Ready session ->
              let effect_kind = match grant_class with
                | G.Read -> A.Database_read
                | G.Write | G.Migration -> A.Database_write
                | G.External -> A.External_effect in
              let session = {session with effect_kind; granted = Some (reference, consume)} in
              match append_entry session A.Intent with
              | Error reason -> fail (granted_refusal reason)
              | Ok () ->
                  last_failure := None;
                  let finish outcome exit_status =
                    record_outcome (append session) (A.Outcome {outcome; exit_status}) in
                  (* The body gets the unsigned part whose signature, fields and
                     window were checked above, never the file again. *)
                  match run unsigned with
                  | status -> finish (outcome last_failure status) status; status
                  | exception error ->
                      let backtrace = Printexc.get_raw_backtrace () in
                      finish A.Fatal 125;
                      Printexc.raise_with_backtrace error backtrace

let granted ?before_verify ?unattended ~application ~operation ~grant_class ~grant ~arguments ~last_failure ~fail run =
  granted_with_grant ?before_verify ?unattended ~application ~operation ~grant_class ~grant ~arguments ~last_failure
    ~fail (fun _ -> run ())

(* [audit:verify] with its read grant (spec Decision 11, Amendment 2). *)
let verify_granted ?before_verify ~application ~grant ~expect_head () =
  let* environment = environment_of_setting () in
  (* A missing grant is decided only after the head is read (below). *)
  let* grant = match environment, grant with
    | (A.Development | A.Test), Some _ -> grant_presence environment grant
    | (A.Development | A.Test), None -> Ok None
    | A.Production, grant -> Ok grant in
  let* local = match grant with
    | None -> Ok None
    | Some path ->
        Result.map Option.some (local_grant ?before_verify ~unattended:false ~application ~operation:"audit:verify"
          ~grant_class:G.Read ~arguments:(invocation_arguments "audit:verify") ~installation_rule:Option.is_some path) in
  match environment with
  | A.Development | A.Test -> verify ~expect_head
  | A.Production ->
      let* config = match Framework_db.Connection_binding.resolve ~read:Sys.getenv_opt S.reader_binding with
        | Ok config -> Ok config
        | Error Framework_db.Connection_binding.Missing ->
            fail 2 "missing_configuration" "FRAMEWORK_AUDIT_READER_DATABASE_URL is required"
        | Error Framework_db.Connection_binding.Invalid ->
            fail 2 "invalid_configuration" "Invalid audit reader database configuration" in
      (* The head's identity on the reader login: a store with an
         installation needs a grant bound to it; one without (a v1 store
         awaiting audit:upgrade) is exempt, and a presented grant was
         verified above but is neither bound nor consumed. *)
      let identity =
        try Eio_main.run @@ fun env ->
          match P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
              Ok (S.read (S.reader pool) ~after:0L)) with
          | Ok (Ok page) -> Ok page.identity
          | Ok (Error S.Unsafe_role) ->
              fail 4 "unsafe_database_role" "The audit reader login holds unexpected privileges"
          | Ok (Error _) | Error _ -> fail 4 "audit_unavailable" "Audit store unavailable"
        with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> fail 4 "audit_unavailable" "Audit store unavailable" in
      let* identity = identity in
      match identity.installation, local with
      | None, _ -> verify ~expect_head
      | Some _, None -> refused 3 "grant_required" required_message
      | Some installation, Some (_, _, consume) ->
          if identity.operator_pin <> Some consume.operator_pin then
            refused 4 "grant_unavailable" unavailable_message
          else if consume.installation <> Some installation
               || identity.environment <> Some (S.environment_label A.Production) then
            refused 3 "grant_mismatch" mismatch_message
          else verify ~expect_head
