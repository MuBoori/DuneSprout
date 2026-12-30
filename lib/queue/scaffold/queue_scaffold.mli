(** Scaffold editable queue declaration source at a fixed workspace path. *)
type t

(** Lowercase ASCII snake-case job names contain 1–48 bytes and start with a
    letter. Versions are canonical decimal in 1–65535. Planning is pure. *)
val plan : name:string -> version:string -> (t, unit) result

(** Plan a chain-only declaration under the same versioned filename rules. *)
val chain_step : name:string -> version:string -> (t, unit) result

type error = Conflicting_modes | Invalid_declaration

(** Plan exactly one declaration mode using the same versioned filename. *)
val plan_with_mode : chain_step:bool -> batch_job:bool -> name:string -> version:string ->
  (t, error) result

type options_error =
  | Legacy_error of error
  | Missing_default_queue
  | Conflicting_queue_mode
  | Invalid_routing

(** An explicit [queue] opts a standalone declaration into named routing.
    [allow_queues] adds distinct destinations and requires [queue]. Planning
    validates the real typed declaration and renders its canonical routing. *)
val plan_with_options : chain_step:bool -> batch_job:bool -> queue:string option ->
  allow_queues:string list -> name:string -> version:string -> (t, options_error) result

val options_error_message : options_error -> string

(** CLI planning also supports an explicit routed chain member or callback.
    That mode requires [queue] and excludes [chain_step] and [batch_job].
    Errors contain fixed diagnostics suitable for the CLI envelope. *)
val plan_with_cli_options : chain_step:bool -> batch_job:bool -> routed_chain_step:bool ->
  queue:string option -> allow_queues:string list -> name:string -> version:string -> (t, string) result

(** Include the explicit named batch member or callback mode. It requires
    [queue] and excludes the other specialized job modes. *)
val plan_with_routed_modes : chain_step:bool -> batch_job:bool -> routed_chain_step:bool ->
  routed_batch_job:bool -> queue:string option -> allow_queues:string list ->
  name:string -> version:string -> (t, string) result

val source : t -> string
val fields : t -> (string * Yojson.Basic.t) list

(** Exclusively create the planned module below [cwd]. Review a retained
    partial file before retrying a failed write. *)
val write : cwd:_ Eio.Path.t -> t -> (unit, unit) result
