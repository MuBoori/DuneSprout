type inline
type block
type document
val text : string -> inline
val a : Framework_core.Safe_url.t -> label:string -> inline
val p : inline list -> block
val h1 : inline list -> block
val div : block list -> block
val unordered_list : item:('a -> block list) -> 'a list -> block
val layout : title:string -> ?assets:Asset_manifest.entry -> ?header:block list -> ?footer:block list -> block list -> document
val page : title:string -> ?assets:Asset_manifest.entry -> block list -> document
val render : document -> string
val allows_modules : document -> bool
val contains_rich_text : document -> bool

(** Render at most [max_bytes] encoded bytes. Returns [None] on overflow. *)
val render_bounded : max_bytes:int -> document -> string option

module Rich_text : sig
  module V1 : sig
    type t
    type error = Byte_limit | Node_limit | Depth_limit | Invalid_markup | Unsafe_link

    (** Strict inline fragments support [em], [strong], [code], [br], and
        [a href="..."] with one canonical local path. Text supports the five
        named entities amp, lt, gt, quot and apos. Reject unsupported markup,
        malformed nesting and links nested inside anchors. Limits apply to
        4,096 input bytes, 128 nodes, and eight levels of paired elements. *)
    val sanitize : string -> (t, error) result
    val inline : t -> inline
  end
end

(** Validated form presentation. A reviewed browser route separately supplies
    the POST destination and delivers the session-bound CSRF control. *)
module Form : sig
  type control = private { name : string; label : string; value : string; error : string option }
  type field = private
    | Text of control
    | Textarea of control
    | Hidden of { name : string; value : string }
  type checkbox = private Checkbox of control * bool
  type file = private File of { policy : Framework_core.Multipart.policy; label : string; error : string option }
  type t

  (** Names are 1–32 lowercase ASCII letters or underscores. [_token] is
      reserved. Labels and messages are nonempty single lines of at most 160
      UTF-8 bytes. Values are at most 4,096 bytes. Textarea values may contain
      newlines and tabs. *)
  val text : name:string -> label:string -> ?value:string -> ?error:string -> unit -> field option
  val textarea : name:string -> label:string -> ?value:string -> ?error:string -> unit -> field option

  (** Single-line UTF-8 value of at most 64 bytes. *)
  val hidden : name:string -> value:string -> field option

  (** At most 16 fields are accepted, with distinct names. *)
  val make : submit:string -> field list -> t option

  (** A checked box submits ["1"]. An unchecked box is omitted by the browser.
      Boxes default to unchecked and follow the same name and label rules. *)
  val checkbox : name:string -> label:string -> ?checked:bool -> ?error:string -> unit -> checkbox option

  (** Render checkboxes after the supplied fields. The 16-control limit and
      unique names apply across both lists. *)
  val make_with_checkboxes : submit:string -> checkboxes:checkbox list -> field list -> t option

  (** One required file picker derived from the admission policy. Use the
      same policy in the reviewed POST route. Browser encoding and the
      named action's CSRF field are supplied by the browser renderer. *)
  val multipart : policy:Framework_core.Multipart.policy -> label:string ->
    ?error:string -> submit:string -> unit -> t option

  val file : t -> file option
  val checkboxes : t -> checkbox list
  val fields : t -> field list
  val submit : t -> string
  val has_errors : t -> bool
end
