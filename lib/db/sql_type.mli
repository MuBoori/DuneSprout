type epoch_ms
type 'a scalar
type 'a t
val int : int scalar
val int32 : int32 scalar
val int64 : int64 scalar
val bool : bool scalar

(** UTF-8 text without NUL, bounded in bytes for parameters, rows and cursors. *)
val text : ?max_bytes:int -> unit -> string scalar

(** A byte bound for input and the PostgreSQL-rendered JSONB value. *)
val jsonb : ?max_bytes:int -> unit -> Jsonb.t scalar
val json_key : Jsonb.key scalar

(** Opt-in finite application types stored as canonical PostgreSQL text.
    Names and labels are 1–64 lowercase ASCII letters, digits or underscores.
    Each declaration has 1–32 distinct labels and version 1–65535. *)
module Enum : sig
  type 'brand t
  type 'brand value
  val make : name:string -> version:int -> string -> string list -> ('brand t,Error.t) result
  val of_storage : 'brand t -> string -> ('brand value,Error.t) result
  val to_storage : 'brand value -> string
  val scalar : 'brand t -> 'brand value scalar
end

(** Allow SQL NULL. Raises [Invalid_argument] for an already nullable scalar. *)
val option : 'a scalar -> 'a option scalar
val scalar : 'a scalar -> 'a t
val unit : unit t
val pair : 'a t -> 'b t -> ('a * 'b) t
module Adapter : sig
  type descriptor
  val cursor_shape : 'a t -> (string, Error.t) result
  val cursor_encode : limit:int -> 'a t -> 'a -> (string, Error.t) result
  val cursor_decode : limit:int -> 'a t -> string -> ('a, Error.t) result
  val cursor_max_size : 'a t -> int
  val epoch_ms : epoch_ms scalar
  val of_epoch_ms : int64 -> (epoch_ms, Error.t) result
  val to_epoch_ms : epoch_ms -> int64
  val maximum_epoch_ms : int64
  val is_time : 'a scalar -> bool
  val accepts : 'a scalar -> 'a -> bool
  val caqti : 'a t -> 'a Caqti.Template.Row_type.t
  val width : 'a t -> int

  (** Checked DDL literal for a compiled migration. [None] denotes SQL NULL. *)
  val schema_literal : 'a scalar -> 'a -> string option
  val descriptor : 'a scalar -> descriptor
  val descriptors : 'a t -> descriptor list
  val wire_bytes : 'a scalar -> int
  val ddl : 'a scalar -> string
  val nullable : 'a scalar -> bool
  val jsonb_bound : 'a scalar -> int option
  val text_bound : 'a scalar -> int option
  val enum_literals : 'a scalar -> string list option
  val projection : 'a scalar -> string -> string
end
