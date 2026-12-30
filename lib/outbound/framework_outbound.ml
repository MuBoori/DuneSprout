module Endpoint = Framework_outbound_internal.Endpoint
module Registry = Framework_outbound_internal.Registry
module Request = Framework_outbound_internal.Request
module Error = struct
  include Framework_outbound_internal.Error
  type address_category = Framework_outbound_internal.Address.category =
    | Loopback | Private | Link_local | Cgnat | Metadata | Multicast | Reserved | Unspecified
    | Documentation | Benchmarking | Unique_local | Outside_declared_range
  type tls_reason = Framework_outbound_internal.Status_record.reason =
    | Wrong_name | Untrusted_root | Issuer_algorithm | Rsa_or_classical | Version | Group | Cipher
    | Resumption | Early_data | Helper_failed | Revoked | Alpn | Peer_aborted | Root_validity | Crl_stale
end
module Response = struct
  type profile = Framework_outbound_internal.Status_record.profile = {
    handshake_ms : int; wire_out : int; wire_in : int }
  type t = Framework_outbound_internal.Response.t = {
    status : int; headers : (string * string) list; body : string; profile : profile; attempts : int;
    redirects : int }
end
module Scope = struct
  type t = Framework_outbound_internal.Scope.t
  let ambient = Framework_outbound_internal.Scope.ambient
end
type client = Framework_outbound_internal.Client.t
let call = Framework_outbound_internal.Client.call
