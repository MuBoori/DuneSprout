(** Restricted test seam for outbound-01. Ordinary code cannot name it
    (policy root [Framework_outbound_testing]); it exists so tests can start
    an unpinned helper build and substitute DNS answers. *)

(** [static_resolver table] answers each host in [table] with its addresses
    (canonical text, converted to raw bytes) and fails for any other host. It
    raises [Invalid_argument] at construction if an address does not parse or
    a host has no address. *)
val static_resolver : (string * string list) list -> Framework_outbound_internal.Resolver.lookup

(** [with_started env ~helper_sha256 settings registry run] is
    [Framework_outbound_startup.with_started] with an explicit expected
    helper digest (the test build's, or a wrong one to prove refusal). *)
val with_started : Eio_unix.Stdenv.base -> helper_sha256:string -> Framework_outbound_startup.settings option ->
  Framework_outbound_internal.Registry.t -> (Framework_outbound_startup.started -> 'a) -> 'a

(** [with_client env ~helper_sha256 settings registry ~lookup ?observer run]
    is [Framework_outbound_bootstrap.with_client] with an explicit expected
    helper digest, the given lookup in place of the system resolver and an
    optional observer of helper spawns, profiles and reaps. The environment
    comes from [FRAMEWORK_ENV] (unset or invalid: production). *)
val with_client : Eio_unix.Stdenv.base -> helper_sha256:string -> Framework_outbound_startup.settings option ->
  Framework_outbound_internal.Registry.t -> lookup:Framework_outbound_internal.Resolver.lookup ->
  ?observer:Framework_outbound_internal.Client.observer ->
  (Framework_outbound_internal.Client.t -> Framework_outbound_startup.endpoint_state list -> 'a) -> 'a
