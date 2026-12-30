type violation = { filename : string; line : int; rule : string; symbol : string }
val check_cmt :
  ?build_root:string -> ?allow_roots:string list -> ?siblings:string list -> string ->
  (violation list, string) result
(** Inspects trusted build artifacts for the initial restricted-API rules.
    Ordinary code may name only Stdlib, the approved facades, sibling units
    and [allow_roots] (reviewed extra roots; each must satisfy
    {!approvable_root}).

    [siblings], when given, is the exact sibling root set (each must satisfy
    {!approvable_root}; a root [X] also approves wrapped [X__Y]); the
    artifact gate passes its verified library members. Without it,
    approval is per verified compilation unit, never per root: a [U.cmi]
    in the artifact's directory approves exactly the unit [U] only when
    [U]'s root component satisfies {!approvable_root}, the artifact imports
    [U] with the [.cmi]'s CRC, and a [.cmt]/[.cmti] of [U] in the same
    directory was compiled in the artifact's build directory against that
    interface's CRC; a wrapped [X__Y] additionally needs [X] to be such a
    verified unwrapped unit. A unit imported without a CRC (an alias-only
    reference under [-no-alias-deps]) is not approved. This is not a
    sandbox or a complete security-contract certification. *)

val check_cmti :
  ?build_root:string -> ?allow_roots:string list -> ?siblings:string list -> string ->
  (violation list, string) result
(** Applies the same policy to a complete compiled interface. *)

val approvable_root : string -> bool
(** Whether a name may be passed as an allowed root or explicit sibling: one
    capitalized unit root (no [__] component) that is not restricted,
    reserved or a known capability-bearing root. *)

val restricted_reference : Path.t -> bool
(** Whether the checker refuses a persistent path regardless of approval:
    a restricted unit or family, a private adapter
    ([Framework_core.Trace_id.Adapter], [Framework_core.Scoped_log.Adapter],
    [Framework_console.Prompt_adapter]) or a refused Stdlib module or value.
    This is the verdict the declaration-UID fallback applies to a path
    rebuilt from a declaration's compilation unit; the approved-facade
    surface sweep uses it for every exported declaration. *)
