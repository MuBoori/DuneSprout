(** Run scopes for outbound calls (outbound-01; spec S3). A scope says which
    endpoints one command run may call. Ordinary code gets only [ambient];
    the privileged constructors are for reviewed command registries (the
    restricted grant library, Task 9) and tests. *)

type t

(** [ambient] admits every endpoint in development and test, and is
    [Grant_required] in production. *)
val ambient : t

(** [admits scope ~environment ~now_ms endpoint] checks [endpoint] (by name)
    against [scope] at wall-clock time [now_ms] (milliseconds since the Unix
    epoch). *)
val admits : t -> environment:Framework_core.Configuration.environment -> now_ms:int64 -> Endpoint.t ->
  (unit, Error.t) result

module Privileged : sig
  (** [declared names] admits only [names] ([Grant_refused] otherwise) in
      development and test runs, and is [Grant_required] in production. *)
  val declared : string list -> t

  (** [granted ~endpoints ~expires_ms] admits only [endpoints], and only while
      [now_ms < expires_ms] ([Grant_refused] otherwise), in every environment:
      a production run's single-use [external] grant. *)
  val granted : endpoints:string list -> expires_ms:int64 -> t
end
