type registry_error = Invalid_declaration
type 'a codec
type 'a job

module Codec : sig
  (** Codes contain 1 to 32 printable ASCII bytes suitable for PostgreSQL text.
      [equal] must be a stable equivalence relation on immutable job values. *)
  val enum : ('a * string) list -> equal:('a -> 'a -> bool) -> ('a codec, registry_error) result
  val codes : 'a codec -> string list
  val max_bytes : int
  val encode : 'a codec -> 'a -> string option
  val decode : 'a codec -> string -> 'a option
end

val declare : name:string -> version:int -> codec:'a codec -> ('a job, registry_error) result

module Queue : sig
  type t
  val default : t
  val make : string -> (t, registry_error) result
  val to_string : t -> string
end

module Uniqueness_scope : sig
  type t

  (** Bounded storage key. Use 1 to 64 ASCII letters in lowercase, digits,
      colons, dots, underscores or hyphens. Avoid sensitive values. *)
  val make : string -> (t,registry_error) result
  val to_string : t -> string
end

(** Opt into submission uniqueness for this standalone job name and version.
    Every declared codec case receives an explicit scope at registration. The
    choice is fixed for the release of that job identity. *)
val declare_unique_job : scope:('a -> Uniqueness_scope.t) -> name:string -> version:int ->
  codec:'a codec -> ('a job,registry_error) result
type routing = private { default : Queue.t; allowed : Queue.t list }

(** A standalone typed job with a default and up to seven other distinct
    destinations. Optional uniqueness is shared across all destinations. *)
val declare_routed_job : ?scope:('a -> Uniqueness_scope.t) -> default:Queue.t -> allow:Queue.t list ->
  name:string -> version:int -> codec:'a codec -> unit -> ('a job, registry_error) result

(** A routed ordered-chain member or terminal callback. Use only in an
    explicitly routed chain plan. *)
val declare_routed_chain_job : default:Queue.t -> allow:Queue.t list ->
  name:string -> version:int -> codec:'a codec -> ('a job, registry_error) result

(** A named independently runnable batch member or terminal callback. *)
val declare_routed_batch_job : default:Queue.t -> allow:Queue.t list ->
  name:string -> version:int -> codec:'a codec -> ('a job, registry_error) result

val routing : 'a job -> routing option

(** Framework PostgreSQL storage encoding. These numbers are independent of
    the logical version reported by [version] and discovery. *)
module Storage : sig
  type cohort = Ordinary | Routed
  val ordinary_max : int64
  val routed_max : int64
  val routed_chain_max : int64
  val routed_batch_max : int64
  val version : 'a job -> int64
  val decode_version : int64 -> (cohort * int) option
  val decode_routed_chain_version : int64 -> int option
  val decode_routed_batch_version : int64 -> int option
end

val unique : 'a job -> bool
val uniqueness_scope : 'a job -> payload:string -> Uniqueness_scope.t option

(** Opt in to a separately provisioned worker execution mutex. Use a distinct
    job identity for this policy when upgrading an existing deployment. *)
val declare_exclusive_job : slot:int -> name:string -> version:int -> codec:'a codec ->
  ('a job, registry_error) result
val execution_slot : 'a job -> int option
val valid_identity : name:string -> version:int -> bool
val name : 'a job -> string
val version : 'a job -> int
val codec : 'a job -> 'a codec
val same_declaration : 'a job -> 'b job -> bool

(** Standalone submission accepts exactly 32 lower-case hexadecimal bytes.
    An event delivery uses a separate 32-byte family and belongs to one fixed
    slot in 0..7. Occurrence identifiers contain 24 lower-case hex bytes. *)
type occurrence_id
type delivery_key
val is_submission_key : string -> bool
val valid_delay : int64 -> bool
val valid_submission_request : operation_id:string -> delay_ms:int64 -> bool
val occurrence_id : string -> (occurrence_id, registry_error) result
val occurrence_text : occurrence_id -> string
val make_delivery_key : occurrence_id -> slot:int -> delivery_key option
val delivery_key_text : delivery_key -> string
val delivery_key_of_string : string -> delivery_key option
val delivery_identity : delivery_key -> occurrence_id * int
val delivery_key : occurrence_id -> slot:int -> string option
val parse_delivery_key : string -> (occurrence_id * int) option
val declare_event_job : slot:int -> name:string -> version:int -> codec:'a codec ->
  ('a job, registry_error) result


(** A standalone chain step reserves a distinct operation-key family. *)
val declare_chain_job : name:string -> version:int -> codec:'a codec -> ('a job, registry_error) result
val chain_job : 'a job -> bool

module Chain_key : sig
  type id
  val max_steps : int
  val success : int
  val failure : int
  val id : string -> (id, registry_error) result
  val step : id -> int -> string option
  val read : string -> (id * int) option
end

(** An independently runnable batch member or terminal callback. *)
val declare_batch_job : name:string -> version:int -> codec:'a codec -> ('a job, registry_error) result
val batch_job : 'a job -> bool

module Batch_key : sig
  type id
  val max_members : int
  val success : int
  val failure : int
  val id : string -> (id, registry_error) result
  val text : id -> string
  val step : id -> int -> string option
  val read : string -> (id * int) option
end

val delivery_slot : 'a job -> int option
val accepts_key : 'a job -> string -> bool
