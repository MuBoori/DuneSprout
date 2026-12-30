(** Strict, bounded UTF-8 JSON input. Paths run from the root to the failing value.
    Schema mappings and refinements must be pure. Execute effects after successful decoding. *)
type segment = Field of string | Index of int
type reason = Malformed | Byte_limit | Depth_limit | Node_limit | Width_limit | String_limit
  | Duplicate_field | Unknown_field | Missing | Wrong_type | Invalid_value | Unknown_tag
type error = { path : segment list; reason : reason }
type limits
val limits : ?bytes:int -> ?depth:int -> ?nodes:int -> ?width:int -> ?string_bytes:int -> unit -> limits

type 'a t
type 'a fields
val string : ?min_bytes:int -> max_bytes:int -> unit -> string t

(** Bound both UTF-8 bytes and Unicode scalar values. Preserves accepted text,
    including combining marks. *)
val utf8_string : ?min_scalars:int -> max_scalars:int -> max_bytes:int -> unit -> string t

(** Decode a JSON string through the same choice declaration used for forms. *)
val choice : 'a Validation.choices -> 'a t

val boolean : bool t
val int64 : min:int64 -> max:int64 -> int64 t
val number_lexeme : string t
(** The exact original JSON number spelling, including decimal and exponent.
    [int64] requires an integer spelling and a representable in-range value. *)

val nullable : 'a t -> 'a option t
val list : ?min_items:int -> max_items:int -> 'a t -> 'a list t

(** Decode the whole list, then reject the first repeated projected key with
    [Invalid_value] at its array index. [compare] must be a total order.
    Accepted values retain their input order. Bounds are the same as [list]. *)
val distinct_list : ?min_items:int -> max_items:int -> key:('a -> 'key) ->
  compare:('key -> 'key -> int) -> 'a t -> 'a list t

(** Decode an object with input-defined distinct keys and one value schema. *)
val dictionary : ?min_items:int -> max_items:int -> 'a t -> (string * 'a) list t

val refine : ('a -> 'b option) -> 'a t -> 'b t
val required : string -> 'a t -> 'a fields
val optional : string -> 'a t -> 'a option fields
val pure : 'a -> 'a fields
val map : ('a -> 'b) -> 'a fields -> 'b fields
val map2 : ('a -> 'b -> 'c) -> 'a fields -> 'b fields -> 'c fields

(** Run a pure cross-field rule after the component fields decode. On [None],
    report [Invalid_value] at the declared field in the current object. *)
val refine_field : field:string -> ('a -> 'b option) -> 'a fields -> 'b fields

val declares_field : 'a fields -> string -> bool

(** Follow explicitly declared object fields, including nullable and refined
    objects. The path is nonempty and contains field names only. *)
val declares_path : 'a fields -> string list -> bool

val object_ : 'a fields -> 'a t
val tagged : tag:string -> (string * 'a fields) list -> 'a t

(** Reject duplicate keys throughout the document and undeclared keys of each
    selected schema. Decode one complete JSON value. The maximum byte size is
    checked before tokenizing. Container, node, and width limits are checked
    while consuming tokens. Token buffering is bounded by the input byte cap.
    The default limits are 65536 bytes, 16 container levels, 1024 values,
    64 entries per container and 4096 decoded bytes per string or member name. *)
val decode : ?limits:limits -> 'a t -> string -> ('a, error) result

module Diagnostic : sig
  type t
  val path : t -> segment list
  val reason : t -> reason

  (** Encode the admitted path as a JSON Pointer. The root is the empty string. *)
  val pointer : t -> string
end

(** Decode with the same limits and rules as [decode]. The diagnostic contains
    declared field names and zero-based array positions only. Unknown names and
    dictionary keys are represented by their enclosing location. A structural
    error before a tagged branch resolves may stop at the enclosing object. *)
val decode_detailed : ?limits:limits -> 'a t -> string -> ('a, Diagnostic.t) result

(** Validate an arbitrary JSON value with the same structural limits. The
    supplied pure checks see decoded strings and member names and original
    number spellings. *)
val validate : ?limits:limits -> string:(string -> bool) -> number:(string -> bool) ->
  string -> (unit, error) result
