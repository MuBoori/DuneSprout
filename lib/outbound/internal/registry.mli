type t
type error = Empty | Too_many | Duplicate_name
val make : Endpoint.t list -> (t, error) result
val endpoints : t -> Endpoint.t list           (* bytewise name order *)
val find : t -> string -> Endpoint.t option
val registered : t -> Endpoint.t -> bool       (* physical identity with the registered value *)

(** [match_target t ~from ~host ~port ~path] is the endpoint a redirect
    answered by [from] to that place reaches: on the same host and port, the
    one with the longest path prefix of [path]; of equal prefixes, [from] if
    it is one of them (E12), otherwise the first name. [host] is
    normalized. *)
val match_target : t -> from:Endpoint.t -> host:string -> port:int -> path:string -> Endpoint.t option
val manifest : t -> Yojson.Basic.t             (* compiled declarations only, for inspect *)
