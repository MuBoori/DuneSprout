(** Opt-in JSON:API resource documents using explicit public projections. *)

type scalar = Null | Bool of bool | Int of int64 | String of string
type linkage = Unrequested | Absent | Present of string
type 'a related = Not_loaded | Loaded_none | Loaded of 'a
type 'a to_many = Many_unrequested | Many of 'a list
type error = Invalid_declaration | Invalid_fieldset | Invalid_value | Output_limit
type 'record member
type 'record resource
type 'record fieldset
type 'record includes
type 'record query
type query_contract = private {
  primary_type : string;
  fields_by_type : (string * string list) list;
  include_names : string list;
}
type links
type document

val attribute : string -> ('record -> scalar) -> 'record member

(** [Unrequested] omits the entire relationship and skips both link callbacks.
    [Absent] emits [data:null]. [Present] emits one identifier object. *)
val relationship : string -> type_:string ->
  ?self:('record -> Safe_url.t option) -> ?related:('record -> Safe_url.t option) -> ('record -> linkage) -> 'record member

(** One level of typed, opt-in inclusion. The target resource projects its
    own public attributes and identity. It must have a distinct type. *)
val include_to_one : string -> 'related resource ->
  ?self:('record -> Safe_url.t option) -> ?related:('record -> Safe_url.t option) -> ('record -> 'related related) -> 'record member

(** [Many_unrequested] omits the relationship and its links. [Many []]
    emits an empty linkage array. Loaded arrays preserve order and accept up
    to 100 distinct resource identifiers. *)
val relationship_to_many : string -> type_:string ->
  ?self:('record -> Safe_url.t option) -> ?related:('record -> Safe_url.t option) ->
  ('record -> string to_many) -> 'record member

(** Direct compound inclusion from the same loaded to-many records used to
    encode linkage. The target resource must have a distinct type. *)
val include_to_many : string -> 'related resource ->
  ?self:('record -> Safe_url.t option) -> ?related:('record -> Safe_url.t option) ->
  ('record -> 'related to_many) -> 'record member

(** Types and field names use lowercase ASCII letters, digits, internal
    hyphens or underscores, at most 64 bytes. Declarations accept up to 32
    distinct fields. [id] and [type] are reserved field names. Dotted include
    paths are opt-in, resolve through two or three typed include relationships,
    and count toward the 32-path limit with direct includes. Declare each
    supported dotted path explicitly. A path cannot revisit a resource type.
    All projections along admitted paths for a type must share one declaration. *)
val resource : type_:string -> id:('record -> string) ->
  ?self:('record -> Safe_url.t option) -> ?nested_includes:string list -> 'record member list ->
  ('record resource, error) result

(** Select fields declared by this exact resource. The empty list selects no
    attributes or relationships. Omitted callbacks are never invoked. *)
val fieldset : 'record resource -> string list -> ('record fieldset, error) result

(** Bind declared include paths to this resource instance. Requested
    relationships must remain selected by its fieldset. *)
val includes : 'record resource -> string list -> ('record includes, error) result

val query_max_bytes : int
val query_contract : 'record resource -> query_contract

(** Parse an optional request query without the question mark. Accepts
    percent encoding, declared sparse fieldsets and declared include paths.
    Unknown, malformed and repeated parameters are rejected. *)
val query : 'record resource -> string option -> ('record query, error) result

(** Return the requested paths in request order. A dotted path implies each
    of its relationship prefixes even if no prefix was individually requested. *)
val query_include_names : 'record query -> string list

module Paged : sig
  type bounds = private { maximum_page : int; maximum_size : int; default_size : int }
  type 'record admission
  type 'record t

  (** Maximum complete URL that can appear in a JSON:API document. *)
  val max_url_bytes : int

  (** Bind the resource, local static route and page limits in one declaration.
      The maximum size is 1 through 100, with a default in that range.
      Page numbers are 1 through 10,000 and default to 1. *)
  val make : path:Safe_url.t -> default_per_page:int -> max_per_page:int ->
    'record resource -> ('record admission, error) result
  val bounds : 'record admission -> bounds

  (** Admit sparse fields, includes and one occurrence each of [page[number]]
      and [page[size]]. Paging values are canonical positive decimals after
      percent decoding. Reject selections whose longest canonical link would
      exceed the request query or output URL budget. *)
  val admit : 'record admission -> string option -> ('record t, error) result
  val selection : 'record t -> 'record query
  val page : 'record t -> int
  val per_page : 'record t -> int

  (** Generate a canonical page link with the default resource selection.
      Validate both numbers against the original route's bounds. *)
  val initial_link : 'record admission -> page:int -> per_page:int -> (Safe_url.t, error) result

  (** Use the admitted declaration, page size and selection to link to a
      page within the declared range. *)
  val link : 'record t -> page:int -> (Safe_url.t, error) result
end

val links : ?self:Safe_url.t -> ?first:Safe_url.t -> ?last:Safe_url.t ->
  ?prev:Safe_url.t -> ?next:Safe_url.t -> unit -> links

(** Documents use at most [max_bytes] encoded bytes, capped at 262144.
    Collections accept up to 100 distinct identifiers. A nested compound
    document has an additional bound of 4096 included-target visits. *)
val one : ?max_bytes:int -> ?fields:'record fieldset -> ?include_:'record includes -> 'record resource ->
  'record -> (document, error) result
val collection : ?max_bytes:int -> ?fields:'record fieldset -> ?include_:'record includes -> ?links:links ->
  'record resource -> 'record list -> (document, error) result

val query_one : ?max_bytes:int -> 'record query -> 'record -> (document, error) result
val query_collection : ?max_bytes:int -> ?links:links -> 'record query -> 'record list -> (document, error) result

(** Opt-in initial buffer capacity in bytes. The hint is clamped to 1024–8192
    and then capped by [max_bytes]. It does not change the encoded output limit,
    validation, projector evaluation or independent ownership of the returned
    document. An underestimate grows normally within the output limit; an
    overestimate can waste allocation. Existing entry points start at 1024 bytes
    (or [max_bytes] when smaller) without computing a size estimate.

    Supply a cheap estimate from already-known application data; do not run
    projectors or render the document a second time just to compute a hint. *)
val one_with_size_hint : size_hint:int -> ?max_bytes:int -> ?fields:'record fieldset ->
  ?include_:'record includes -> 'record resource -> 'record -> (document, error) result
val collection_with_size_hint : size_hint:int -> ?max_bytes:int -> ?fields:'record fieldset ->
  ?include_:'record includes -> ?links:links -> 'record resource -> 'record list -> (document, error) result
val query_one_with_size_hint : size_hint:int -> ?max_bytes:int ->
  'record query -> 'record -> (document, error) result
val query_collection_with_size_hint : size_hint:int -> ?max_bytes:int -> ?links:links ->
  'record query -> 'record list -> (document, error) result

val body : document -> string
