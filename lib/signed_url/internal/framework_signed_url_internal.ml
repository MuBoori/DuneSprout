open Framework_http_internal
module Crypto = Framework_crypto
module Url = Framework_core.Safe_url
module Keys = Map.Make (String)

type error = Refused
type origin = string
type 'purpose authority = {
  runtime : Crypto.runtime;
  purpose : 'purpose Crypto.purpose;
  audience : string;
  origin : origin;
  clock : unit -> int64;
  floor : int64 Atomic.t;
}
type 'p issuer = { authority : 'p authority; private_key : 'p Crypto.Signing.private_key }
type 'p verifier = { authority : 'p authority; keys : 'p Crypto.Signing.public_key Keys.t }
type ('p,'i) endpoint = {
  name : string;
  path : 'i -> Url.t;
  bind : (Ingress.t -> 'i -> (unit,Contract.denial) result) -> (unit,'i) Contract.endpoint;
}
type envelope = { key_id : string; issued : int64; expires : int64; signature : string }

let ( let* ) = Result.bind
let refused = Error Refused
let checked result = Result.map_error (fun _ -> Refused) result
let maximum_time = 253402300799L
let lifetime = 900
let maximum_query = 4520

let loopback_origin ~port =
  if port < 1 || port > 65535 then refused else
  Ok (if port = 80 then "http://127.0.0.1" else "http://127.0.0.1:" ^ string_of_int port)

let authority ~runtime ~purpose ~audience ~origin ~clock =
  if audience = "" || String.length audience > 64 ||
     not (String.for_all (function 'a'..'z' | '0'..'9' | '.' | '-' | '_' -> true | _ -> false) audience)
  then refused else Ok {runtime;purpose;audience;origin;clock;floor=Atomic.make 0L}

let issuer ~runtime ~purpose ~audience ~origin ~clock private_key =
  let* authority = authority ~runtime ~purpose ~audience ~origin ~clock in
  Ok {authority;private_key}

let key_id key = Crypto.Signing.public_key_id key |> Crypto.Key_id.to_string

let verifier ~runtime ~purpose ~audience ~origin ~clock keys =
  let* authority = authority ~runtime ~purpose ~audience ~origin ~clock in
  if keys = [] || List.compare_length_with keys 8 > 0 then refused else
  let rec collect known = function
    | [] -> Ok known
    | key :: rest ->
        let id = key_id key in
        if Keys.mem id known then refused else collect (Keys.add id key known) rest in
  let* keys = collect Keys.empty keys in
  Ok {authority;keys}

let observe authority =
  let now = authority.clock () in
  let rec advance () =
    let floor = Atomic.get authority.floor in
    if now < floor || now > maximum_time then refused
    else if Atomic.compare_and_set authority.floor floor now then Ok now
    else advance () in
  advance ()

let get ~purpose:_ ~name ~path =
  let* declaration = checked (Declaration.protected_read ~meth:Get ~name ~path ~policy:"signed_url") in
  let bind verify = Contract.bind_signed declaration ~prepare:(fun _ ingress ->
    Result.map (fun () -> (),()) (verify ingress ())) in
  Ok {name;path=(fun () -> path);bind}

let terminal declaration ~name =
  let bind verify = Contract.bind_signed_terminal declaration ~prepare:(fun _ ingress value -> verify ingress value) in
  {name;path=Declaration.terminal_url declaration;bind}

let numeric_get ~purpose:_ ~name ~prefix ~parameter =
  let* declaration = checked (Declaration.protected_numeric_get ~name ~prefix ~parameter ~policy:"signed_url") in
  Ok (terminal declaration ~name)

let slug_get ~purpose:_ ~name ~prefix ~parameter =
  let* declaration = checked (Declaration.protected_slug_get ~name ~prefix ~parameter ~policy:"signed_url") in
  Ok (terminal declaration ~name)

let payload_v1 ~audience ~origin ~name ~path ~key_id ~issued ~expires =
  String.concat "\n" ["framework.signed_url.v1"; audience; origin;
    "GET"; name; path; key_id; Int64.to_string issued; Int64.to_string expires]

let payload authority ~name ~path key_id issued expires =
  payload_v1 ~audience:authority.audience ~origin:authority.origin ~name ~path ~key_id ~issued ~expires

let payload_v2 authority ~name ~path key_id jti issued expires =
  String.concat "\n" ["framework.signed_url.v2"; authority.audience; authority.origin; "GET"; name; path;
    "once"; key_id; jti; Int64.to_string issued; Int64.to_string expires]

let encode = Base64.encode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet

let jti_length = 43
let signature_length = 4412
let maximum_query_v2 = maximum_query + String.length "&jti=" + jti_length

(* Mirrors [valid_wire] in lib/crypto/token.ml: the unpadded base64url encoding of a
   32-byte value, whose final character carries four zero trailing bits. Pure, so it
   screens attacker input without creating a native token handle. *)
let canonical_jti jti =
  String.length jti = jti_length
  && String.for_all (function 'A'..'Z' | 'a'..'z' | '0'..'9' | '-' | '_' -> true | _ -> false) jti
  && String.contains "AEIMQUYcgkosw048" jti.[jti_length - 1]

(* Signs one link. [jti = None] is the reusable [v=1] format, [Some jti] the
   single-use [v=2] format; [jti] is signed verbatim. *)
let sign_link (issuer : _ issuer) endpoint ~expires_in ~jti input =
  if expires_in < 1 || expires_in > lifetime then refused else
  let authority = issuer.authority in
  let* issued = observe authority in
  let expires = Int64.add issued (Int64.of_int expires_in) in
  if expires > maximum_time then refused else
  let key_id = Crypto.Signing.private_key_id issuer.private_key |> Crypto.Key_id.to_string in
  let path = Url.to_string (endpoint.path input) in
  let message, query = match jti with
    | None -> payload authority ~name:endpoint.name ~path key_id issued expires,
              Printf.sprintf "v=1&kid=%s&iat=%Ld&exp=%Ld" key_id issued expires
    | Some jti -> payload_v2 authority ~name:endpoint.name ~path key_id jti issued expires,
                  Printf.sprintf "v=2&kid=%s&jti=%s&iat=%Ld&exp=%Ld" key_id jti issued expires in
  let* signature = checked (Crypto.Signing.sign authority.runtime authority.purpose issuer.private_key message) in
  let signature = encode (Crypto.Signing.signature_to_bytes signature) in
  checked (Url.of_string (Printf.sprintf "%s?%s&sig=%s" path query signature))

let issue issuer endpoint ~expires_in input = sign_link issuer endpoint ~expires_in ~jti:None input

let field prefix value =
  if String.starts_with ~prefix value then
    Ok (String.sub value (String.length prefix) (String.length value - String.length prefix))
  else refused

let time prefix token =
  let* value = field prefix token in
  match Int64.of_string_opt value with
  | Some n when n >= 0L && n <= maximum_time && Int64.to_string n = value -> Ok n
  | _ -> refused

let envelope key issued expires signature =
  let* key_id = field "kid=" key in
  let* _ = checked (Crypto.Key_id.make key_id) in
  let* issued = time "iat=" issued in
  let* expires = time "exp=" expires in
  let* signature = field "sig=" signature in
  if String.length signature <> signature_length then refused
  else Ok {key_id;issued;expires;signature}

(* Accepts only [v=1]; single-use [v=2] links are refused by reusable routes. *)
let decode query =
  match query with
  | Some query when String.length query <= maximum_query ->
      (match String.split_on_char '&' query with
       | ["v=1"; key; issued; expires; signature] ->
           let* envelope = envelope key issued expires signature in
           Ok (envelope, ())
       | _ -> refused)
  | _ -> refused

(* Accepts only [v=2] with a canonical jti; reusable [v=1] links are refused by single-use routes. *)
let decode_v2 query =
  match query with
  | Some query when String.length query <= maximum_query_v2 ->
      (match String.split_on_char '&' query with
       | ["v=2"; key; jti; issued; expires; signature] ->
           let* jti = field "jti=" jti in
           if not (canonical_jti jti) then refused else
           let* envelope = envelope key issued expires signature in
           Ok (envelope, jti)
       | _ -> refused)
  | _ -> refused

(* Shared stateless admission: method, bound origin, path prefix, envelope decoding,
   validity window, key lookup, canonical signature bytes, signature check and final
   expiry. [message] builds the version's signed payload from the decoded envelope. *)
let screen verifier endpoint ingress input ~decode ~message =
  let authority = verifier.authority in
  let path = Url.to_string (endpoint.path input) in
  if Ingress.meth ingress <> "GET" ||
     Option.map Ingress.origin_name (Ingress.bound_origin ingress) <> Some authority.origin ||
     not (String.starts_with ~prefix:(path ^ "?") (Ingress.target ingress)) then refused else
  let* envelope, extra = decode (Ingress.request_query ingress) in
  let* now = observe authority in
  let {key_id;issued;expires;signature} = envelope in
  if issued > now || now >= expires || Int64.sub expires issued > Int64.of_int lifetime then refused else
  let* key = Keys.find_opt key_id verifier.keys |> Option.to_result ~none:Refused in
  let* bytes = checked (Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet signature) in
  if encode bytes <> signature then refused else
  let* signature = checked (Crypto.Signing.signature_of_bytes authority.purpose bytes) in
  let message = message authority ~name:endpoint.name ~path envelope extra in
  let* valid = checked (Crypto.Signing.verify authority.runtime authority.purpose key ~message signature) in
  if not valid then refused else
  let* admitted_at = observe authority in
  if admitted_at < expires then Ok (envelope, extra) else refused

let verify verifier endpoint ingress input =
  let* _ = screen verifier endpoint ingress input ~decode
    ~message:(fun authority ~name ~path {key_id;issued;expires;_} () ->
      payload authority ~name ~path key_id issued expires) in
  Ok ()

let route verifier endpoint handler =
  let admit ingress input =
    Result.map_error (fun Refused -> Contract.Forbidden) (verify verifier endpoint ingress input) in
  Contract.route (endpoint.bind admit) (fun () input -> handler input)

module Purpose_internal = Framework_crypto_internal.Purpose
module Bootstrap = Framework_crypto_bootstrap

type ('p,'i) once_endpoint = { once : ('p,'i) endpoint }
type 'p claim = {
  claim_runtime : Crypto.runtime;
  claim_purpose : 'p Crypto.purpose;
  claim_jti : string;
  claim_expires : int64;
}

let once_policy = "signed_url_once"

let once_get ~purpose:_ ~name ~path =
  let* declaration = checked (Declaration.protected_read ~meth:Get ~name ~path ~policy:once_policy) in
  let bind verify = Contract.bind_signed declaration ~prepare:(fun _ ingress ->
    Result.map (fun () -> (),()) (verify ingress ())) in
  Ok {once = {name;path=(fun () -> path);bind}}

let once_numeric_get ~purpose:_ ~name ~prefix ~parameter =
  let* declaration = checked (Declaration.protected_numeric_get ~name ~prefix ~parameter ~policy:once_policy) in
  Ok {once = terminal declaration ~name}

let once_slug_get ~purpose:_ ~name ~prefix ~parameter =
  let* declaration = checked (Declaration.protected_slug_get ~name ~prefix ~parameter ~policy:once_policy) in
  Ok {once = terminal declaration ~name}

let issue_once (issuer : _ issuer) {once = endpoint} ~expires_in input =
  if expires_in < 1 || expires_in > lifetime then refused else
  let authority = issuer.authority in
  let* token = checked (Crypto.Token.create authority.runtime authority.purpose) in
  let* jti = checked (Bootstrap.Provisioning.token_to_wire authority.runtime token) in
  if not (canonical_jti jti) then refused else
  sign_link issuer endpoint ~expires_in ~jti:(Some jti) input

(* Stateless only: the jti is checked syntactically in [decode_v2]; no token handle is
   created here. [claim_digest] is the single place that imports it. *)
let screen_once verifier {once = endpoint} ingress input =
  let* {expires;_}, jti = screen verifier endpoint ingress input ~decode:decode_v2
    ~message:(fun authority ~name ~path {key_id;issued;expires;_} jti ->
      payload_v2 authority ~name ~path key_id jti issued expires) in
  Ok {claim_runtime = verifier.authority.runtime; claim_purpose = verifier.authority.purpose;
      claim_jti = jti; claim_expires = expires}

let verifier_purpose_name (verifier : _ verifier) = Purpose_internal.name verifier.authority.purpose

let claim_digest claim =
  let* token = checked (Crypto.Token.parse claim.claim_runtime claim.claim_purpose claim.claim_jti) in
  let* digest = checked (Crypto.Token.digest claim.claim_runtime token) in
  Ok (Crypto.Token.digest_to_string digest, claim.claim_expires)

let route_once_with verifier ({once = endpoint} as once) ~consume handler =
  let admit ingress input =
    match screen_once verifier once ingress input with
    | Error Refused -> Error Contract.Forbidden
    | Ok claim -> consume claim in
  Contract.route (endpoint.bind admit) (fun () input -> handler input)

module Testing = struct
  let payload_v1 = payload_v1
  let canonical_jti = canonical_jti
  let issue_once_with_jti issuer {once = endpoint} ~expires_in ~jti input =
    sign_link issuer endpoint ~expires_in ~jti:(Some jti) input
end
