type category = Loopback | Private | Link_local | Cgnat | Metadata | Multicast | Reserved | Unspecified
  | Documentation | Benchmarking | Unique_local | Outside_declared_range
val category_label : category -> string
val classify_external : string -> category option   (* raw bytes; None = public unicast *)
(* [admit] takes a non-empty answer and returns the address to dial. For an
   internal endpoint an IPv4-embedded answer (mapped, compatible, SIIT, NAT64
   well-known or local-use, 6to4) is checked, and returned, as its 4-byte
   embedded IPv4 address. IPv6 ::1 is never unwrapped (admitted only under a
   declared ::1/128), and an internal answer whose IPv4 address, plain or
   embedded, is in 0.0.0.0/8 is refused as [Unspecified]. *)
val admit : Endpoint.endpoint_class -> string list -> (string, category) result
(* [to_text raw] is the one canonical text of an address: the inet_ntop form
   (RFC 5952 with ::ffff:a.b.c.d and ::a.b.c.d mixed notation). The native
   helper refuses any other spelling (E7), so the engine passes exactly this. *)
val to_text : string -> string
