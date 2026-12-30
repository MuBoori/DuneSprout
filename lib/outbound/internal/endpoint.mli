type meth = Get | Head | Post | Put | Patch | Delete | Options
val method_label : meth -> string
val idempotent_method : meth -> bool
type range
val parse_address : string -> string option   (* canonical text -> raw 4/16 bytes *)
val range : string -> range option            (* "10.0.0.0/8", "fd12:3456::/32" *)
val range_label : range -> string
val contains : range -> string -> bool        (* raw bytes *)
type endpoint_class = External | Internal of range list
type limits = { max_request_body : int; max_response_head : int; max_response_headers : int; max_response_body : int }
type timeouts = { resolve_ms : int; connect_ms : int; handshake_ms : int; idle_ms : int; total_ms : int }
type redirect_policy = Refuse_redirects | Follow_declared of { max_hops : int }
type retry_policy = No_retries
  | Retry of { attempts : int; base_backoff_ms : int; max_backoff_ms : int; retry_statuses : int list }
type declaration_error = Invalid_name | Invalid_host | Ip_literal_host | Invalid_port | Invalid_methods
  | Invalid_path_prefix | Invalid_credential_header | Invalid_limits | Invalid_timeouts
  | Invalid_redirect_policy | Invalid_retry_policy | Invalid_concurrency | Invalid_ranges
type t
val normalize_host : string -> (string, declaration_error) result
val declare : name:string -> endpoint_class:endpoint_class -> host:string -> port:int -> methods:meth list ->
  path_prefix:string -> ?credential_headers:string list -> limits:limits -> timeouts:timeouts ->
  ?redirects:redirect_policy -> ?retries:retry_policy -> max_concurrent:int -> unit -> (t, declaration_error) result
val name : t -> string
val endpoint_class : t -> endpoint_class
val host : t -> string
val port : t -> int
val methods : t -> meth list
val path_prefix : t -> string
val credential_headers : t -> string list
val limits : t -> limits
val timeouts : t -> timeouts
val redirects : t -> redirect_policy
val retries : t -> retry_policy
val max_concurrent : t -> int
val segment_char : char -> bool               (* RFC 3986 pchar minus '%' *)
val token_char : char -> bool                 (* RFC 9110 tchar, lowercase letters only *)
val framework_owned : string list             (* lowercase names only the framework writes *)
