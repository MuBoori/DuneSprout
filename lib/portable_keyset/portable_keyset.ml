module Crypto = Framework_crypto
module Enc = Crypto.Encryption
module Brand = Crypto.Purpose(struct let name = "pagination.keyset.v1" end)()
module Url = Framework_core.Safe_url
module Token = Framework_core.Cursor_token
module Db = Framework_db.Postgres.Portable_adapter
module Account = Account_service

type purpose = Brand.t
let purpose = Brand.value
type error = Invalid_cursor | Invalid_configuration | Crypto_unavailable | Database of Framework_db.Error.t
type service = { runtime : Crypto.runtime; keys : purpose Enc.keyring; now : unit -> float;
                 dataset : string; ttl : int64 }
type public
type tenant
type shared
type ('scope,'p,'r) reader = {
  service : service;
  route : string;
  version : int;
  with_source : 'a. 'p -> ('r Db.source -> ('a, Framework_db.Error.t) result) ->
    ('a, Framework_db.Error.t) result;
}
type ('p,'r) shared_reader =
  (shared, Account.Recipient.read Account.Recipient.grant * int64 * 'p, 'r) reader
type 'r page = { items:'r list; next:Token.t option }
type 'r window = { items:'r list; previous:Token.t option; next:Token.t option }
let ( let* ) = Result.bind

let valid_label label =
  let safe = function 'a'..'z' | 'A'..'Z' | '0'..'9' | '-' | '_' | '.' -> true | _ -> false in
  String.length label > 0 && String.length label <= 64 && String.for_all safe label

let create ~runtime ~keys ~clock ~dataset ~ttl_seconds =
  if not (valid_label dataset) || ttl_seconds < 1 || ttl_seconds > 86400 then Error Invalid_configuration
  else Ok {runtime; keys; now=(fun () -> Eio.Time.now clock); dataset; ttl=Int64.of_int ttl_seconds}

let reader_configuration ~route ~version =
  let route = Url.to_string route in
  if version < 1 || version > 65535 || not (Url.is_static_path route) then Error Invalid_configuration
  else Ok route

let public service ~pool ~route ~version layout =
  let* route = reader_configuration ~route ~version in
  Ok {service;route;version;with_source=(fun params callback -> Db.public pool layout params callback)}

let tenant service ~binding ~route ~version layout =
  let* route = reader_configuration ~route ~version in
  Ok {service;route;version;with_source=(fun params callback -> Db.tenant binding layout params callback)}

let shared service ~binding ~route ~policy ~version layout =
  if not (valid_label policy) then Error Invalid_configuration else
  let* route = reader_configuration ~route ~version in
  let with_source (grant,tenant,params) callback =
    Account.Shared_tenant.cursor grant binding ~tenant ~policy layout params callback in
  Ok {service;route;version;with_source}

let context reader source =
  let fields = ["framework.keyset.v1"; reader.service.dataset; reader.route;
                string_of_int reader.version; Int64.to_string reader.service.ttl] @ Db.context source in
  let hash = List.fold_left (fun hash field ->
    let size = Bytes.create 4 in
    Bytes.set_int32_be size 0 (Int32.of_int (String.length field));
    Digestif.SHA256.feed_string (Digestif.SHA256.feed_bytes hash size) field)
    Digestif.SHA256.empty fields in
  Digestif.SHA256.(to_raw_string (get hash))

let latest = 253402300799L
let time service =
  let now = service.now () in
  if Float.is_finite now && now >= 0. && now <= Int64.to_float latest then Ok (Int64.of_float now)
  else Error Invalid_configuration

let open_error = function
  | Crypto.Error.Authentication_failed | Invalid_input -> Invalid_cursor
  | Closed | Busy | Provider_unavailable | Crypto_failure -> Crypto_unavailable

let forward_magic = "KSP\001"
let backward_magic = "KSB\001"
let fixed_header = 20
let digest_bytes = 32

let backward_binding source =
  let module H = Digestif.SHA256 in
  H.(to_raw_string (digest_string (Db.backward_statement source)))

let position_decoder ~backward clear =
  let length = String.length clear in
  let fits header = length >= header && length - header <= Db.max_position_bytes in
  if String.starts_with ~prefix:forward_magic clear && fits fixed_header then
    Ok (fixed_header, fun value -> Db.After value)
  else
    let header = fixed_header + digest_bytes in
    match backward with
    | Some expected when String.starts_with ~prefix:backward_magic clear && fits header &&
        String.sub clear fixed_header digest_bytes = expected ->
        Ok (header, fun value -> Db.Before value)
    | _ -> Error Invalid_cursor

let position service ~context ~backward token =
  let* bytes = Base64.decode ~pad:false ~alphabet:Base64.uri_safe_alphabet (Token.to_string token)
    |> Result.map_error (fun _ -> Invalid_cursor) in
  let* envelope = Enc.envelope_of_bytes purpose bytes |> Result.map_error open_error in
  let* clear = Enc.open_ service.runtime service.keys ~context envelope |> Result.map_error open_error in
  let* header, seek = position_decoder ~backward clear in
  let* now = time service in
  let issued = String.get_int64_be clear 4 and expires = String.get_int64_be clear 12 in
  if issued < 0L || issued > now || issued > Int64.sub latest service.ttl ||
     expires <> Int64.add issued service.ttl || now >= expires then Error Invalid_cursor
  else Ok (seek (String.sub clear header (String.length clear - header)))

let seal service ~context ~backward position =
  let* now = time service in
  if now > Int64.sub latest service.ttl then Error Invalid_configuration else
  let body = Buffer.create (fixed_header + digest_bytes + String.length position) in
  Buffer.add_string body (if Option.is_some backward then backward_magic else forward_magic);
  Buffer.add_int64_be body now;
  Buffer.add_int64_be body (Int64.add now service.ttl);
  Option.iter (Buffer.add_string body) backward;
  Buffer.add_string body position;
  let* envelope = Enc.seal service.runtime service.keys ~context (Buffer.contents body)
    |> Result.map_error (fun _ -> Crypto_unavailable) in
  Enc.envelope_to_bytes envelope |> Base64.encode_string ~pad:false ~alphabet:Base64.uri_safe_alphabet
  |> Token.of_string |> Result.map_error (fun _ -> Invalid_configuration)

let optional f = function None -> Ok None | Some value -> Result.map Option.some (f value)

let query reader params cursor ~allow_backward =
  let rejected = ref None in
  let read =
    reader.with_source params (fun source ->
      let context = context reader source in
      let backward = if allow_backward then Some (backward_binding source) else None in
      match optional (position reader.service ~context ~backward) cursor with
      | Error error ->
          rejected := Some error;
          Error Framework_db.Error.Invalid_data
      | Ok seek ->
          Result.map (fun window -> context,backward,window) (Db.navigate source seek)) in
  match read, !rejected with
  | Error Framework_db.Error.Invalid_data, Some error -> Error error
  | _ -> Result.map_error (fun error -> Database error) read

let page reader params ?after () =
  let* context,_,(items,_,next) = query reader params after ~allow_backward:false in
  let* next = optional (seal reader.service ~context ~backward:None) next in
  Ok ({items;next} : _ page)

let navigate reader params ?cursor () =
  let* context,backward,(items,previous,next) = query reader params cursor ~allow_backward:true in
  let* previous = optional (seal reader.service ~context ~backward) previous in
  let* next = optional (seal reader.service ~context ~backward:None) next in
  Ok {items;previous;next}

let shared_page reader ~grant ~tenant params ?after () =
  page reader (grant,tenant,params) ?after ()

let shared_navigate reader ~grant ~tenant params ?cursor () =
  navigate reader (grant,tenant,params) ?cursor ()
