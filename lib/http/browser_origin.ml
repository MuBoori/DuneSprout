type t = Http_loopback of { name : string; identity : unit ref }
type profile = Loopback | Protected

let loopback = function
  | `Tcp (ip, port) when ip = Eio.Net.Ipaddr.V4.loopback && port >= 1 && port <= 65535 ->
      let name = if port = 80 then "http://127.0.0.1" else Printf.sprintf "http://127.0.0.1:%d" port in
      Some (Http_loopback { name; identity = ref () })
  | `Tcp _ | `Unix _ -> None

let name (Http_loopback listener) = listener.name
let profile (Http_loopback _) = Loopback

(* Rebinding even the same address starts a new listener lifetime. *)
let same_listener (Http_loopback a) (Http_loopback b) = a.identity == b.identity

type cookie_kind = Session | Csrf | Wrong_profile | Other

let cookie_names = function
  | Loopback -> "fw-dev-session", "fw-dev-csrf"
  | Protected -> "__Host-fw-session", "__Host-fw-csrf"

let cookie_kind profile name =
  let session, csrf = cookie_names profile in
  let other_session, other_csrf = cookie_names (match profile with
    | Loopback -> Protected | Protected -> Loopback) in
  if String.equal name session then Session
  else if String.equal name csrf then Csrf
  else if String.equal name other_session || String.equal name other_csrf then Wrong_profile
  else Other
