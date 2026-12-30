(** Restricted run scopes for reviewed command registries (outbound-01 Task 9;
    D7, S3). Ordinary application code cannot name this module (policy root
    [Framework_outbound_grant]). A scope admits only the endpoint names it was
    built from; the client checks it before every call, retry and redirect hop
    and again before each helper is spawned. *)

(** The names a command run selected with [--outbound] and
    [--outbound-internal]. *)
type selection = { external_endpoints : string list; internal_endpoints : string list }
type refusal = Endpoint_not_declared | Endpoint_class_mismatch

(** The selected names, sorted and without repeats, when every one names a
    [declared] endpoint of its class. *)
val select : declared:Framework_outbound.Endpoint.t list -> selection -> (string list, refusal) result

(** The scope of a run without a grant. It admits [endpoints] in development
    and test; in production the client refuses every call under it
    ([Grant_required]). *)
val development : endpoints:string list -> Framework_outbound.Scope.t

(** [production unsigned ~endpoints] is the scope of the one run that consumed
    the grant [unsigned]: only [endpoints], and only until [unsigned]'s own
    expiry. [unsigned] must be the grant that the audit gate verified and
    consumed ([Framework_audit_command.granted_with_grant]), and [endpoints]
    the selection its bound argv names. A grant whose class is not [external]
    gives a scope that admits nothing. *)
val production : Framework_grant.unsigned -> endpoints:string list -> Framework_outbound.Scope.t
