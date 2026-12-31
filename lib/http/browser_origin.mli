(** One witness per bound listener. A rendering profile alone cannot admit
    requests. There is no constructor for a protected listener. *)
type t
type profile = Loopback | Protected

val loopback : Eio.Net.Sockaddr.stream -> t option
val name : t -> string
val profile : t -> profile
val same_listener : t -> t -> bool

(** Paired names for the writer and the account reader. Either reserved
    name from a different profile invalidates the entire incoming pair. *)
type cookie_kind = Session | Csrf | Wrong_profile | Other
val cookie_names : profile -> string * string
val cookie_kind : profile -> string -> cookie_kind
