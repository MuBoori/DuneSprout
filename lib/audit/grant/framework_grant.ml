module Purpose = Framework_crypto.Purpose (struct let name = "framework.grant.v1" end) ()
module Signing = Framework_crypto.Signing
module Key_id = Framework_crypto.Key_id

type key = Purpose.t
let purpose = Purpose.value

let ( let* ) = Result.bind
let key_id_text = "framework-operator-1"
let max_bytes = 16384
let magic = "framework.grant.v1"
let signature_bytes = 3309
let max_time = 253402300799999L
let max_arguments = 32
let max_argument_bytes = 1024
let max_uses = 1440

type grant_class = Read | Write | Migration | External

let class_label = function
  | Read -> "read" | Write -> "write" | Migration -> "migration" | External -> "external"
let class_of_label = function
  | "read" -> Some Read | "write" -> Some Write | "migration" -> Some Migration | "external" -> Some External
  | _ -> None

type unsigned = {
  issuer : Key_id.t;
  grant : string;
  application : Framework_audit.application;
  version : Framework_audit.version;
  operation : Framework_audit.operation;
  grant_class : grant_class;
  installation : string option;
  not_before_ms : int64;
  expires_ms : int64;
  uses : int;
  arguments : string list;
}

type error = Malformed | Out_of_bounds | Wrong_key | Bad_signature | Unavailable

let error_code = function
  | Malformed -> "malformed" | Out_of_bounds -> "out_of_bounds" | Wrong_key -> "wrong_key"
  | Bad_signature -> "bad_signature" | Unavailable -> "unavailable"

let fifteen_minutes = 900_000L
let day = 86_400_000L

let bounds ~unattended grant_class =
  if unattended then max_uses, day
  else match grant_class with
    | Read -> 1024, day
    | Write | Migration | External -> 1, fifteen_minutes

let hex32 text =
  String.length text = 32 && String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) text

(* Argument bytes written verbatim; every other byte is uppercase %XX. *)
let safe = function
  | 'A'..'Z' | 'a'..'z' | '0'..'9' | '.' | '_' | ':' | '/' | '=' | '+' | '@' | '-' -> true
  | _ -> false

let encode_argument argument =
  let buffer = Buffer.create (String.length argument) in
  String.iter (fun c ->
    if safe c then Buffer.add_char buffer c
    else Buffer.add_string buffer (Printf.sprintf "%%%02X" (Char.code c))) argument;
  Buffer.contents buffer

let hex_value = function '0'..'9' as c -> Some (Char.code c - 48) | 'A'..'F' as c -> Some (Char.code c - 55)
  | _ -> None

(* Only the encoder's own form: safe bytes verbatim and %XX (uppercase) for
   every other byte. *)
let decode_argument text =
  let n = String.length text in
  let buffer = Buffer.create n in
  let rec go i =
    if i = n then Some (Buffer.contents buffer)
    else match text.[i] with
      | '%' when i + 2 < n ->
          (match hex_value text.[i + 1], hex_value text.[i + 2] with
           | Some high, Some low ->
               let c = Char.chr (high * 16 + low) in
               if safe c then None else (Buffer.add_char buffer c; go (i + 3))
           | _ -> None)
      | c when safe c -> Buffer.add_char buffer c; go (i + 1)
      | _ -> None in
  go 0

let names = ["issuer"; "grant"; "application"; "version"; "operation"; "class"; "environment";
             "installation"; "not_before_ms"; "expires_ms"; "uses"; "argc"]

let text u =
  let values = [Key_id.to_string u.issuer; u.grant; Framework_audit.application_to_string u.application;
                Framework_audit.version_to_string u.version; Framework_audit.operation_to_string u.operation;
                class_label u.grant_class; "production"; Option.value u.installation ~default:"-";
                Int64.to_string u.not_before_ms; Int64.to_string u.expires_ms; string_of_int u.uses;
                string_of_int (List.length u.arguments)] in
  String.concat "\n" (magic :: List.map2 (fun name value -> name ^ "=" ^ value) names values @
                      List.map (fun a -> "arg=" ^ encode_argument a) u.arguments)

let base64url text = Base64.encode_exn ~pad:false ~alphabet:Base64.uri_safe_alphabet text
let encoded_signature_bytes = (signature_bytes * 4 + 2) / 3
let signature_prefix = "\nsignature="

(* Field syntax: what the encoder can write at all. *)
let syntax u =
  hex32 u.grant && Option.fold ~none:true ~some:hex32 u.installation &&
  u.not_before_ms >= 0L && u.not_before_ms <= max_time && u.expires_ms >= 0L && u.expires_ms <= max_time &&
  List.compare_length_with u.arguments max_arguments <= 0 &&
  List.for_all (fun a -> String.length a <= max_argument_bytes && not (String.contains a '\000')) u.arguments

let fits u = String.length (text u) + String.length signature_prefix + encoded_signature_bytes <= max_bytes

(* The class bounds, and the bootstrap form only for the audit:install
   migration grant. *)
let within_bounds ~unattended u =
  let most_uses, longest = bounds ~unattended u.grant_class in
  let lifetime = Int64.sub u.expires_ms u.not_before_ms in
  u.uses >= 1 && u.uses <= most_uses && lifetime > 0L && lifetime <= longest &&
  (Option.is_some u.installation ||
   (Framework_audit.operation_to_string u.operation = "audit:install" && u.grant_class = Migration))

let unsigned ~unattended ~issuer ~grant ~application ~version ~operation ~grant_class ~installation
    ~not_before_ms ~expires_ms ~uses ~arguments =
  let u = {issuer; grant; application; version; operation; grant_class; installation; not_before_ms;
           expires_ms; uses; arguments} in
  if not (syntax u && fits u) then Error Malformed
  else if not (within_bounds ~unattended u) then Error Out_of_bounds
  else Ok u

type t = { unsigned : unsigned; signature : string }

let signed unsigned signature =
  if String.length signature = signature_bytes then Ok {unsigned; signature} else Error Malformed

let encode t = text t.unsigned ^ signature_prefix ^ base64url t.signature

(* Canonical unpadded base64url of exactly [signature_bytes] bytes. *)
let of_base64url text =
  let alphabet = function 'A'..'Z' | 'a'..'z' | '0'..'9' | '-' | '_' -> true | _ -> false in
  if String.length text <> encoded_signature_bytes || not (String.for_all alphabet text) then None
  else match Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet text with
    | Ok raw when String.length raw = signature_bytes && base64url raw = text -> Some raw
    | Ok _ | Error _ -> None

(* A canonical decimal: 0 or a nonzero digit followed by digits, at most 19
   digits, within [low, high]. *)
let decimal ~low ~high text =
  let n = String.length text in
  if n = 0 || n > 19 || not (String.for_all (function '0'..'9' -> true | _ -> false) text) ||
     (n > 1 && text.[0] = '0') then None
  else match Int64.of_string_opt text with
    | Some v when v >= low && v <= high -> Some v
    | Some _ | None -> None

let field name line =
  let prefix = name ^ "=" in
  if String.starts_with ~prefix line
  then Some (String.sub line (String.length prefix) (String.length line - String.length prefix))
  else None

let malformed = function Some v -> Ok v | None -> Error Malformed

let rec split_at n = function
  | rest when n = 0 -> Some ([], rest)
  | [] -> None
  | x :: rest -> Option.map (fun (front, back) -> x :: front, back) (split_at (n - 1) rest)

let decode ~unattended bytes =
  if String.length bytes > max_bytes || String.contains bytes '\r' || String.contains bytes '\000'
  then Error Malformed
  else match String.split_on_char '\n' bytes with
    | first :: lines when first = magic ->
        let* head, rest = malformed (split_at (List.length names) lines) in
        let* values = malformed (List.fold_right2 (fun name line acc ->
          Option.bind acc (fun acc -> Option.map (fun v -> v :: acc) (field name line))) names head (Some [])) in
        (match values with
         | [issuer; grant; application; version; operation; grant_class; environment; installation;
            not_before_ms; expires_ms; uses; argc] ->
             let* argc = malformed (decimal ~low:0L ~high:(Int64.of_int max_arguments) argc) in
             let* encoded, tail = malformed (split_at (Int64.to_int argc) rest) in
             let* signature = match tail with
               | [line] -> malformed (Option.bind (field "signature" line) of_base64url)
               | _ -> Error Malformed in
             let* arguments = malformed (List.fold_right (fun line acc ->
               Option.bind acc (fun acc ->
                 Option.map (fun a -> a :: acc) (Option.bind (field "arg" line) decode_argument))) encoded (Some [])) in
             let* issuer = Result.map_error (fun _ -> Malformed) (Key_id.make issuer) in
             let* application = malformed (Framework_audit.application application) in
             let* version = malformed (Framework_audit.version version) in
             let* operation = malformed (Framework_audit.operation operation) in
             let* grant_class = malformed (class_of_label grant_class) in
             let* () = if environment = "production" then Ok () else Error Malformed in
             let* installation = match installation with
               | "-" -> Ok None
               | value when hex32 value -> Ok (Some value)
               | _ -> Error Malformed in
             let* not_before_ms = malformed (decimal ~low:0L ~high:max_time not_before_ms) in
             let* expires_ms = malformed (decimal ~low:0L ~high:max_time expires_ms) in
             let* uses = malformed (decimal ~low:0L ~high:(Int64.of_int max_uses) uses) in
             let u = {issuer; grant; application; version; operation; grant_class; installation;
                      not_before_ms; expires_ms; uses = Int64.to_int uses; arguments} in
             let t = {unsigned = u; signature} in
             (* Syntax, then canonical form (the bytes must be exactly what
                [encode] produces), and only then the class bounds: bytes the
                encoder never writes are Malformed whatever their bounds. *)
             if not (syntax u && fits u && encode t = bytes) then Error Malformed
             else if not (within_bounds ~unattended u) then Error Out_of_bounds
             else Ok t
         | _ -> Error Malformed)
    | _ -> Error Malformed

let verify ?(before_verify = ignore) runtime public_key t =
  if Key_id.to_string (Signing.public_key_id public_key) <> Key_id.to_string t.unsigned.issuer
  then Error Wrong_key
  else match Signing.signature_of_bytes purpose t.signature with
    | Error _ -> Error Malformed
    | Ok signature ->
        before_verify ();
        match Signing.verify runtime purpose public_key ~message:(text t.unsigned) signature with
        | Ok true -> Ok ()
        | Ok false -> Error Bad_signature
        | Error _ -> Error Unavailable

(* Domain-separated SHA-384 of the raw ML-DSA-65 public key, 96 lowercase hex
   digits: the operator pin, distinct from the audit key pin. *)
let key_pin runtime public_key =
  Result.map (fun raw -> Digestif.SHA384.(to_hex (digest_string ("framework.grant.v1.key\000" ^ raw))))
    (Signing.public_key_to_bytes runtime public_key)
