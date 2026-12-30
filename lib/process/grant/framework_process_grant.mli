(** Restricted run scopes for reviewed command registries (outbound-02 Task 6;
    P8, spec 5). Ordinary application code cannot name this module (policy root
    [Framework_process_grant]). A scope admits only the program names it was
    built from; the runner checks it at the admission of each run and again
    immediately before the run starts. *)

type refusal = Program_not_declared

(** The names given with [--program], sorted and without repeats, when every one
    is exactly the name of a [declared] program. *)
val select : declared:Framework_process.Registry.t -> string list -> (string list, refusal) result

(** The scope of a run without a grant. It admits [programs] in development and
    test; in production every run under it is [Grant_required]. *)
val development : programs:string list -> Framework_process.Scope.t

(** [production unsigned ~programs] is the scope of the one command run that
    consumed the grant [unsigned]: only [programs], and only until [unsigned]'s
    own expiry. [unsigned] must be the grant that the audit gate verified and
    consumed ([Framework_audit_command.granted_with_grant]), and [programs] the
    selection its bound argv names. A grant whose class is not [external] gives
    a scope that admits nothing. *)
val production : Framework_grant.unsigned -> programs:string list -> Framework_process.Scope.t
