module I = Framework_outbound_internal
module E = I.Endpoint
module Er = I.Error
module M = I.Material
module C = Framework_custody

type settings = { helper : string; work_directory : string; trust_manifest : string;
                  max_resolutions : int; max_helpers : int }
type error = Invalid_settings

let settings ~helper ~work_directory ~trust_manifest ?(max_resolutions = 32) ?(max_helpers = 64) () =
  if C.absolute helper && C.absolute work_directory && C.absolute trust_manifest
     && max_resolutions >= 1 && max_resolutions <= 256 && max_helpers >= 1 && max_helpers <= 256
  then Ok { helper; work_directory; trust_manifest; max_resolutions; max_helpers } else Error Invalid_settings

let settings_of_environment ~read =
  match read "FRAMEWORK_OUTBOUND_HELPER", read "FRAMEWORK_OUTBOUND_WORK_DIRECTORY",
        read "FRAMEWORK_OUTBOUND_TRUST_FILE" with
  | None, None, None -> Ok None
  | Some helper, Some work_directory, Some trust_manifest ->
      Result.map Option.some (settings ~helper ~work_directory ~trust_manifest ())
  | _ -> Error Invalid_settings

type endpoint_state = { name : string; root_sha256 : string option;
                        revocation : [ `Crl of string | `No_revocation ]; disabled : Er.disabled_reason option }

let state_json states =
  `List (List.map (fun s ->
    `Assoc (("name", `String s.name) :: match s.disabled with
      | Some reason -> ["disabled", `String (Er.disabled_label reason)]
      | None ->
          (match s.root_sha256 with Some d -> ["root_sha256", `String d] | None -> [])
          @ ["revocation", (match s.revocation with
                            | `Crl d -> `Assoc ["crl", `String d] | `No_revocation -> `String "no_revocation")]))
    states)

type started = { executable : string option; material : string -> M.state; states : endpoint_state list;
                 max_resolutions : int; max_helpers : int }

(* E8: a snapshot that cannot be removed is reported, never ignored. *)
exception Cleanup_failed = C.Cleanup_failed

let helper_limit = 32 * 1024 * 1024
let material_limit = 32 * 1024
let manifest_limit = 16 * 1024
let manifest_lines = 64
(* Every helper run (the self-check and each --check-material) has its own
   deadline; on expiry its switch is released, which sends SIGKILL to the
   helper and reaps it. The helper has no deadline of its own in those modes. *)
let helper_deadline_s = 5.0
let helper_environment = [| "LC_ALL=C"; "OPENSSL_CONF=/dev/null" |]

let snapshot (settings : settings) ~expected_sha256 =
  C.snapshot ~admissible:(C.executable_file ~limit:helper_limit) ~work_directory:settings.work_directory
    ~prefix:"fw-outbound-helper-" ~name:"helper" settings.helper ~expected_sha256

(* E8 (U-3, fail fast): the first helper run that reaches its deadline stops
   startup; no further helper run is attempted. *)
exception Deadline

(* One helper run bounded by [helper_deadline_s]: its whole stdout (at most
   256 bytes) and exit status, or [None] on an I/O failure or longer output.
   On the deadline the helper is killed and reaped and [Deadline] is raised.
   Input and output run concurrently, so a helper that answers before reading
   cannot block the write. Should Eio still report [Eio.Exn.Multiple], it fails
   closed like any single failure (E8), unless this fiber itself is
   cancelled, which propagates. *)
let run_helper env executable args input =
  let clock = Eio.Stdenv.mono_clock env and mgr = Eio.Stdenv.process_mgr env in
  match Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock helper_deadline_s) @@ fun () ->
    Eio.Switch.run @@ fun sw ->
    let child_in, to_child = Eio_unix.pipe sw in
    let from_child, child_out = Eio_unix.pipe sw in
    (* Every stream is a real descriptor (E9): for any other flow Eio would
       add a copying fiber that this switch waits for after the helper ends. *)
    let child =
      Eio.Path.with_open_out ~create:`Never Eio.Path.(Eio.Stdenv.fs env / "/dev/null") @@ fun discard ->
      Eio.Process.spawn ~sw mgr ~executable ~stdin:child_in ~stdout:child_out ~stderr:discard
        ~env:helper_environment (executable :: args) in
    Eio.Flow.close child_in;
    Eio.Flow.close child_out;
    (* The writer reports its own I/O failure as a value, so only the reader
       can raise an ordinary exception: a write failure and an output failure
       together cannot make [Multiple] (E8). A failed write is a failed run. *)
    let written, output = Eio.Fiber.pair
        (fun () -> match Eio.Flow.copy_string input to_child; Eio.Flow.close to_child with
                   | () -> true | exception (Eio.Io _ | Unix.Unix_error _) -> false)
        (fun () -> Eio.Buf_read.(take_all (of_flow ~max_size:256 from_child))) in
    written, output, Eio.Process.await child
  with
  | true, output, status -> Some (output, status)
  | false, _, _ -> None
  | exception Eio.Time.Timeout -> raise Deadline
  | exception (Eio.Io _ | Unix.Unix_error _ | Eio.Buf_read.Buffer_limit_exceeded | End_of_file) -> None
  | exception Eio.Exn.Multiple _ -> Eio.Fiber.check (); None

let self_check env executable =
  run_helper env executable ["--self-check"] "" = Some ("PROFILE_READY\n", `Exited 0)

(* The helper's --check-material labels (lib/outbound_pq/native/client.c),
   mapped exhaustively (E7): any other answer is [Helper_refused], never a
   guess at a material reason. *)
let material_reason = function
  | "root_algorithm" -> Some Er.Root_algorithm
  | "malformed" | "root_not_ca" | "root_self_signature" -> Some Er.Root_invalid
  | "root_validity" -> Some Er.Root_validity
  | "crl_malformed" | "crl_algorithm" -> Some Er.Crl_algorithm
  | "crl_signature" -> Some Er.Crl_signature
  | "crl_stale" -> Some Er.Crl_stale
  | _ -> None

let refused_prefix = "MATERIAL_REFUSED "

let check_material env executable ready =
  match run_helper env executable ["--check-material"] (M.frame ready) with
  | Some ("MATERIAL_OK\n", `Exited 0) -> M.Ready ready
  | Some (line, `Exited 1) when String.starts_with ~prefix:refused_prefix line && String.ends_with ~suffix:"\n" line ->
      let label = String.sub line (String.length refused_prefix) (String.length line - String.length refused_prefix - 1) in
      M.Disabled (Option.value (material_reason label) ~default:Er.Helper_refused)
  | _ -> M.Disabled Er.Helper_refused

let parse_manifest text =
  let entry = function
    | [name; root; crl] when C.absolute root && (crl = "-" || C.absolute crl) ->
        Some (name, root, if crl = "-" then None else Some crl)
    | _ -> None in
  Option.bind (C.manifest ~header:"framework.outbound.trust.v1" ~fields:["endpoint"; "root"; "crl"]
                 ~max_lines:manifest_lines text) @@ fun lines ->
  let entries = List.filter_map entry lines in
  if List.compare_lengths entries lines = 0 then Some entries else None

let read_material path =
  C.read_operator_file ~limit:material_limit ~owners:[0; Unix.geteuid ()] path

let validate env executable (root_path, crl_path) =
  match read_material root_path with
  | exception (C.Refused | Unix.Unix_error _) -> M.Disabled Er.Root_unreadable
  | root ->
      match Option.map read_material crl_path with
      | exception (C.Refused | Unix.Unix_error _) -> M.Disabled Er.Crl_unreadable
      | crl -> check_material env executable
                 M.{ root; root_sha256 = C.sha256 root; crl; crl_sha256 = Option.map C.sha256 crl }

let state_of name = function
  | M.Ready r -> { name; root_sha256 = Some r.root_sha256;
                   revocation = (match r.crl_sha256 with Some d -> `Crl d | None -> `No_revocation); disabled = None }
  | M.Disabled reason -> { name; root_sha256 = None; revocation = `No_revocation; disabled = Some reason }

let with_started env ~expected_sha256 settings registry run =
  let names = List.map E.name (I.Registry.endpoints registry) in
  let finish executable table ~max_resolutions ~max_helpers =
    let material name =
      if List.mem name names then Option.value (List.assoc_opt name table) ~default:(M.Disabled Er.Not_configured)
      else M.Disabled Er.Not_configured in
    run { executable; material; states = List.map (fun n -> state_of n (material n)) names;
          max_resolutions; max_helpers } in
  let all reason = List.map (fun n -> n, M.Disabled reason) names in
  match settings with
  | None -> finish None (all Er.Not_configured) ~max_resolutions:32 ~max_helpers:64
  | Some (s : settings) ->
      let finish = finish ~max_resolutions:s.max_resolutions ~max_helpers:s.max_helpers in
      match snapshot s ~expected_sha256 with
      | None -> finish None (all Er.Helper_refused)
      | Some (_, executable as made) ->
          let checked () =
            match self_check env executable with
            | exception Deadline -> `Disabled Er.Profile_unavailable
            | false -> `Disabled Er.Profile_unavailable
            | true ->
                let manifest =
                  match C.read_operator_file ~limit:manifest_limit ~owners:[Unix.geteuid ()] s.trust_manifest with
                  | exception (C.Refused | Unix.Unix_error _) -> None
                  | text -> parse_manifest text in
                match manifest with
                | Some entries when List.for_all (fun (n, _, _) -> List.mem n names) entries ->
                    (* List.map evaluates right to left; the checks run in
                       manifest order and stop at the first deadline. *)
                    (match List.rev (List.fold_left (fun acc (n, root, crl) ->
                                         (n, validate env executable (root, crl)) :: acc) [] entries) with
                     | table -> `Table table
                     | exception Deadline -> `Disabled Er.Helper_refused)
                | Some _ | None -> `Table (all Er.Trust_manifest_invalid) in
          C.released ~release:(fun () -> C.remove_snapshot made) @@ fun () ->
          match checked () with
          | `Disabled reason -> finish None (all reason)
          | `Table table -> finish (Some executable) table
