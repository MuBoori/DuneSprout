(** Bounded browser multipart admission for one file and one CSRF field. *)
type policy
type upload
type format = Utf8_text
type error = Bad_media | Malformed | Invalid_token | Over_limit

type location = Request | Csrf | File of string
type reason =
  | Unsupported_media | Invalid_framing | Part_limit | Unknown_part | Body_limit
  | Missing_token | Duplicate_token | Invalid_token_part
  | Missing_file | Duplicate_file | Invalid_file_part | Invalid_filename
  | Invalid_file_media | Empty_file | Invalid_file_content | File_limit
type diagnostic = private { location : location; reason : reason }


val policy : field:string -> format:format -> max_bytes:int -> policy option
(** An exact lowercase field identifier other than [_token], and one file
    limited to 1..65,536 bytes. [Utf8_text] requires a canonical ASCII
    [.txt] basename, [text/plain], and valid UTF-8. C0/C1 controls and DEL are
    disallowed except for tab, carriage return, and line feed. The aggregate
    65,536-byte body cap includes framing and reduces the maximum file size. *)

val field : policy -> string
val accept : policy -> string
(** HTML accept hint derived from the declared format. Admission is enforced
    independently when the submitted file is decoded. *)

val filename : upload -> string
val format : upload -> format
val size : upload -> int
val content : upload -> string

module Stream : sig
  (** A single caller feeds finite ordered body slices. Finish only at the verified
      request boundary. The decoder retains at most one bounded file and
      token, one part header line and the possible delimiter prefix. *)
  type t
  val create : policy -> content_type:string -> t
  val feed : t -> string -> unit
  val finish : t -> (string * upload, error) result
  val finish_detailed : t -> (string * upload, diagnostic) result
  (** Finishing consumes the decoder. A later feed or finish raises
      [Invalid_argument]. *)
end

val decode : policy -> content_type:string -> string -> (string * upload, error) result
(** Check the bounded body as received. Require one nonempty declared file
    and one bounded [_token] field with no extra parts. The returned token
    is submitted input and still needs session-bound verification. *)

val decode_detailed : policy -> content_type:string -> string -> (string * upload, diagnostic) result
(** Apply the same admission as [decode]. A [File] location contains the
    declared field name from the policy. Request and CSRF locations are
    fixed constructors. Diagnostics contain no submitted names or values.
    A third part fails at the request boundary before inspecting its name. *)
