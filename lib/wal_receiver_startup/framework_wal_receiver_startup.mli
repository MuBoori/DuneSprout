(** Operator-owned, explicit startup composition for a physical receiver.
    The preflight verifies local authority and pins, and opens no WAL transport. *)

type t
type approval
type error = Configuration | Private_input | Receiver_directory | Floor_unavailable
  | Floor_binding_missing | Generation_refused

val read_private : Unix.file_descr -> (t, error) result
(** Read at most 8192 bytes from a caller-owned regular descriptor. The file
    must be mode 0600, singly linked and owned by the effective user. The
    descriptor stays with the caller. Its private contents must be immutable
    for the startup read. *)

val approve : stdenv:Caqti_eio.stdenv -> t -> (approval, error) result
(** Compose the typed policy using the current floor from the configured
    private read-only authority. Does not verify live bundle bytes or a peer. *)

val check_current : stdenv:Caqti_eio.stdenv -> approval -> (unit, error) result
(** Recheck the private receiver and authority directory identities and the current floor for this
    in-process approval. A point-in-time result is not a grant to another
    receiver process. *)

val error_code : error -> string

type session_result =
  | Finished | Admission_refused of error | Identity_refused | Socket_refused
  | Relay_unavailable | Relay_refused | Transport_refused | Relay_lost | Deadline
  | Cleanup_failed | Stopped | Observer_unavailable | Observer_binding_missing
  | Observer_required

val check_seed : env:Eio_unix.Stdenv.base -> t -> (unit, session_result) result
(** Check the initial approved version 2 floor snapshot and query the
    observer over its private Unix socket. The authenticated observer returns
    the provisioned cluster identifier, and PostgreSQL must report readable
    recovery. Inspect the seed's offline control identity independently.
    The physical handshake later checks the upstream cluster and timeline. The check binds no receiver PID, opens no
    upstream transport, and authenticates no backup files. *)

val serve_one : env:Eio_unix.Stdenv.base -> stop_requested:(unit -> bool) ->
  relay_path:string -> peer_pid:int ->
  socket:Unix.file_descr -> t -> session_result
(** Own one relay process over a borrowed connected Unix socket, already
    accepted by the trusted listener owner. The helper must have the built
    relay's digest under a trusted path. In library embedding, unrelated parent
    descriptors must be close-on-exec. This entry point requires version 1
    configuration. Version 2 requires [serve_observed]. No listener, retries
    or fallback. *)

val serve_observed : env:Eio_unix.Stdenv.base -> stop_requested:(unit -> bool) ->
  relay_path:string -> socket:Unix.file_descr -> t -> session_result
(** Requires a version 2 configuration and dedicated private PostgreSQL
    observer. Reads one current PID for the approved cluster, then starts
    the existing owner. The relay independently compares the PID and UID to
    the kernel peer on [socket] before opening upstream TCP. *)

type private_stage_result = Private_staging_disabled | Private_stage_session of session_result

val stage_private_observed : Framework_db_pq_operator.Private_pair.Receiver_admission.policy ->
  env:Eio_unix.Stdenv.base -> stop_requested:(unit -> bool) -> relay_path:string ->
  socket:Unix.file_descr -> t -> private_stage_result
(** Run one approved private-relay staging attempt on a borrowed observed Unix
    socket. The installed relay checks the bound bundle and exits before TCP.
    No stream or client credential is released. *)

val serve_private_observed : Framework_db_pq_operator.Private_pair.Receiver_admission.policy ->
  env:Eio_unix.Stdenv.base -> stop_requested:(unit -> bool) -> relay_path:string ->
  socket:Unix.file_descr -> t -> session_result
(** Serve one explicitly enrolled private session on an already accepted
    local observer-bound Unix socket. No retries, fallback or reseed. *)

type listener_result =
  | Session of session_result | Socket_occupied | Listener_unavailable
  | Listener_cleanup_failed | Retry_exhausted

val listen_observed : env:Eio_unix.Stdenv.base -> stop_requested:(unit -> bool) ->
  relay_path:string -> t -> listener_result
(** Own the fixed Unix socket name in the approved version 2 receiver
    directory. Recheck peer observation on every accepted connection.
    One finite lease and one retry budget cover the lifetime. An admitted
    stream is stopped if a periodic durable floor recheck refuses or times out.
    Only an
    initial refused transport or a proven clean local disconnect can retry. *)

type rotation_budget

type rotation_result = Listener_result of listener_result | Rotation_exhausted

val rotation_budget : int -> rotation_budget option
(** Admit one to four acknowledged rotations in the fixed listener lifetime. *)

val listen_rotating : rotation_budget -> env:Eio_unix.Stdenv.base ->
  stop_requested:(unit -> bool) -> relay_path:string -> t -> rotation_result
(** Enable acknowledged rotation for an owned cluster with 16 MiB WAL
    segments. Only exact durable feedback for the last delivered boundary
    spends this separate budget. At the next acknowledged boundary after
    exhausting the budget the listener closes with [Rotation_exhausted]. *)
