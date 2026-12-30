(** Restricted production entry point for outbound-01. It pins the helper
    SHA-256 of this build's provenance record (a private module of this
    library); only a helper whose bytes have that digest is ever snapshotted
    and spawned. *)

val with_started : Eio_unix.Stdenv.base -> Framework_outbound_startup.settings option ->
  Framework_outbound_internal.Registry.t -> (Framework_outbound_startup.started -> 'a) -> 'a

(** [with_client env settings registry run] runs startup, then [run] with an
    open client and the endpoint states. The client uses the system resolver
    ([Eio.Net.getaddrinfo]) under the process-wide resolution cap, the
    process-wide helper cap from [settings], and the environment from
    [FRAMEWORK_ENV] (unset or invalid: production, where every call needs a
    granted scope). The client is closed, and the helper snapshot removed,
    when [run] returns or raises. *)
val with_client : Eio_unix.Stdenv.base -> Framework_outbound_startup.settings option ->
  Framework_outbound_internal.Registry.t ->
  (Framework_outbound_internal.Client.t -> Framework_outbound_startup.endpoint_state list -> 'a) -> 'a
