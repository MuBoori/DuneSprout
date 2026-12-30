type error = { field : string; message : string }
type 'a decoder = string -> ('a, string) result
type 'a t

val string : ?min_length:int -> max_length:int -> string decoder
(** Length limits are byte counts. Invalid limits raise [Invalid_argument]. *)

(** Bound both UTF-8 bytes and Unicode scalar values. Preserves accepted text,
    including combining marks. *)
val utf8_string : ?min_scalars:int -> max_scalars:int -> max_bytes:int -> unit -> string decoder

type 'a choices

(** Declare 1–256 distinct, nonempty UTF-8 labels of at most 256 bytes each.
    Invalid declarations raise [Invalid_argument]. Matching is byte-exact. *)
val choices : (string * 'a) list -> 'a choices

val choice : 'a choices -> 'a decoder

val integer : min:int -> max:int -> int decoder
(** Strict decimal integers: no whitespace, plus sign, separators, or radix prefix. *)

(** Form boolean values are the exact strings ["1"] and ["0"]. *)
val boolean : bool decoder

(** Required form acknowledgment. Accepts ["yes"], ["on"], ["1"], or ["true"]. *)
val accepted : string -> unit t

(** Required negative acknowledgment. Accepts ["no"], ["off"], ["0"], or ["false"]. *)
val declined : string -> unit t

val required : string -> 'a decoder -> 'a t
val optional : string -> 'a decoder -> 'a option t
val map : ('a -> 'b) -> 'a t -> 'b t
val map2 : ('a -> 'b -> 'c) -> 'a t -> 'b t -> 'c t
(** Duplicate field declarations raise [Invalid_argument]. *)

(** Refine a decoded record using a pure cross-field rule. Rejection reports
    the configured message on a field declared in the supplied schema. *)
val refine_field : field:string -> message:string -> ('a -> 'b option) -> 'a t -> 'b t

(** Require two distinct fields with byte-identical submissions, then decode
    the primary value once. The second field defaults to the primary name
    followed by [_confirmation]. *)
val confirmed : ?confirmation:string -> string -> 'a decoder -> 'a t

val declares_field : 'a t -> string -> bool
val field_names : 'a t -> string list
(** Declared field names in schema order, including optional fields. *)

val decode : 'a t -> (string * string) list -> ('a, error list) result
(** Rejects unknown and repeated keys before decoding to the application type. *)
