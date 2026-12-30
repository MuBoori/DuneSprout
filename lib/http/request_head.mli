type error = [ `Bad_request | `Unsupported_version ]

val token_char : char -> bool

val parse : string list -> (Cohttp.Request.t * (string * string) list, error) result
(** Parse an already bounded request line and header lines, without their CRLF.
    Returns the request and its original ordered fields with lowercase names.
    Uses checked OCaml access; accepts empty field values and trims only OWS.
    Framing, Host policy and body limits are enforced separately by the server. *)

type framing = No_body | Fixed of int | Chunked
type rejection = [ error | `Expectation_failed | `Too_large ]

val parse_framed :
  host:string -> allow_default_host:bool -> max_body_bytes:int -> string list ->
  (string * string * (string * string) list * framing, rejection) result
(** Parse and validate a listener-bound request head in wire order. Returns the
    method, target and normalized fields for dispatch, and the admitted framing. *)

val is_head_line : string -> bool
(** Recognize HEAD before subsequent header or framing failures. *)
