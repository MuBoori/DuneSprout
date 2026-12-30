(** Disposable HTTP/1.1 fixtures on IPv4 loopback. Requests never follow
    redirects. Response and assertion failures contain only fixed categories. *)

type client
type session
type response
type error = Invalid_input | Closed | Busy | Timeout | Transport | Too_large | Invalid_response | Listener | Missing_cookie

val with_loopback : net:_ Eio.Net.t -> clock:_ Eio.Time.Mono.t -> port:int ->
  (client -> 'a) -> ('a, error) result
val with_app : net:_ Eio.Net.t -> clock:_ Eio.Time.Mono.t -> ?request_timeout:float ->
  Framework_http.Http.t -> (client -> 'a) -> ('a, error) result
(** Own a real framework listener on an ephemeral port. Existing listener
    startup guards apply. Closing either client callback revokes its sessions. *)

val session : client -> session
val get : ?json_api:bool -> session -> Framework_core.Safe_url.t -> (response, error) result
val head : session -> Framework_core.Safe_url.t -> (response, error) result
val post_form : ?csrf_cookie:string -> session -> Framework_core.Safe_url.t ->
  (string * string) list -> (response, error) result
(** Send the exact local Origin. If selected, an eligible cookie supplies
    the reserved [_token] field without exposing its value. *)

type same_site = Lax | Strict
type cookie = { http_only : bool; secure : bool; same_site : same_site option; cleared : bool }
val has_cookie : session -> string -> bool

type assertion = Status_mismatch | Redirect_mismatch | Cookie_mismatch | Body_mismatch | Media_mismatch | Invalid_json | Route_mismatch
val expect_status : response -> int -> (unit, assertion) result
val expect_redirect : response -> status:int -> Framework_core.Safe_url.t -> (unit, assertion) result
val expect_cookie : response -> name:string -> cookie option -> (unit, assertion) result
val expect_media_type : response -> string -> (unit, assertion) result
val expect_text : response -> string -> (unit, assertion) result
val expect_json : response -> Yojson.Basic.t -> (unit, assertion) result
val expect_route : Framework_http.Http.t -> name:string -> meth:Framework_http.Http.meth ->
  Framework_core.Safe_url.t -> (unit, assertion) result
