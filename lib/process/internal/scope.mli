(** Run scopes of the process runner (outbound-02; spec 5): which programs one
    command run may start. Ordinary code gets only [ambient]. The privileged
    constructors are for the restricted grant library [Framework_process_grant]
    and for tests: nothing else admits a run in production. *)

type t

(** Admits every program in development and test, and is [Grant_required] in
    production. *)
val ambient : t

(** [admits scope ~environment ~now_ms name] checks a program by its name at
    wall-clock time [now_ms], in milliseconds since the Unix epoch. *)
val admits : t -> environment:Framework_core.Configuration.environment -> now_ms:int64 -> string ->
  (unit, Error.t) result

module Privileged : sig
  (** Admits only these names ([Grant_refused] otherwise) in development and
      test, and is [Grant_required] in production. *)
  val declared : string list -> t

  (** Admits only [programs], and only while [now_ms < expires_ms], in every
      environment; otherwise [Grant_refused]. *)
  val granted : programs:string list -> expires_ms:int64 -> t
end
