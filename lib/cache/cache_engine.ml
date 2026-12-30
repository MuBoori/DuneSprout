let ( let* ) = Result.bind

type error = Invalid_input | Capacity | Overflow | Corrupt | Configuration | Unavailable | Commit_unknown
type limits = {entries:int;bytes:int}
type ttl = int64
type namespace = string
type tag = string
type row = {payload:string;expires:int64;tags:tag list}
type tx = {
  now:int64;
  lookup:string -> (row option,error) result;
  save:string -> row -> (unit,error) result;
  remove:string -> (unit,error) result;
  remove_rows:(string * row) list -> (unit,error) result;
  exchange:from:string -> into:string -> row -> (unit,error) result;
  all_rows:unit -> ((string * row) list,error) result;
  fresh_owner:unit -> (int64,error) result;
}
type t = {identity:unit ref;tagged:bool; run:'a. (tx -> ('a,error) result) -> ('a,error) result}
type scoped = {store:t; namespace:namespace}

let max_entries = 256
let max_bytes = 1_048_576
let max_value = 4096
let max_address = 163
let max_epoch = 253402300799999L

let limits ~entries ~bytes =
  if entries < 1 || entries > max_entries || bytes < 1 || bytes > max_bytes
  then Error Invalid_input else Ok {entries;bytes}
let ttl_ms ttl =
  if ttl < 1L || ttl > 604_800_000L then Error Invalid_input else Ok ttl

let validated_name maximum name =
  if String.length name >= 1 && String.length name <= maximum &&
     String.for_all (function 'a'..'z' | '0'..'9' | '-' | '_' -> true | _ -> false) name
  then Ok name else Error Invalid_input

let namespace = validated_name 64

module Tag = struct
  type t = tag
  let make = validated_name 48
end

let max_tags = 4
let max_tags_wire = max_tags * 49 - 1
let encode_tags = String.concat ","
let bounded_tags tags = List.compare_length_with tags max_tags <= 0
let canonical_tags tags =
  let sorted = List.sort_uniq String.compare tags in
  if List.length sorted = List.length tags then Ok sorted else Error Invalid_input
let decode_tags wire =
  if String.equal wire "" then Ok [] else
  let tags = String.split_on_char ',' wire in
  if bounded_tags tags && List.for_all (fun tag -> Result.is_ok (Tag.make tag)) tags &&
     canonical_tags tags = Ok tags then Ok tags else Error Corrupt

let checked_tags scope tags =
  if not (bounded_tags tags) then Error Invalid_input
  else if tags <> [] && not scope.store.tagged then Error Configuration
  else canonical_tags tags
let scope store namespace = {store;namespace}
let storage_address namespace tag name = namespace ^ ":" ^ tag ^ ":" ^ name
let weight address row = String.length address + String.length row.payload + String.length (encode_tags row.tags)
let expired tx row = row.expires <= tx.now
let live tx address =
  let* row = tx.lookup address in
  Ok (match row with Some row when not (expired tx row) -> Some row | _ -> None)

let make_row ?(tags=[]) tx ttl payload =
  if tx.now < 0L || tx.now > Int64.sub max_epoch ttl then Error Overflow
  else Ok {payload;expires=Int64.add tx.now ttl;tags}

module Key = struct
  type _ kind = Text : int -> string kind | Bool : bool kind | Counter : int64 kind
  type 'a t = {name:string;kind:'a kind}
  let make kind name = Result.map (fun name -> {name;kind}) (validated_name 96 name)
  let text ?(max_bytes=max_value) name =
    if max_bytes < 1 || max_bytes > max_value then Error Invalid_input else make (Text max_bytes) name
  let bool name = make Bool name
  let counter name = make Counter name
  let tag : type a. a t -> string = fun key ->
    match key.kind with Text _ -> "t" | Bool -> "b" | Counter -> "i"
  let address_in namespace key = storage_address namespace (tag key) key.name
  let address scope key = address_in scope.namespace key
  let fill_address scope key =
    storage_address scope.namespace (String.uppercase_ascii (tag key)) key.name
end

let text_valid limit text =
  String.length text <= limit && not (String.contains text '\000') && String.is_valid_utf_8 text
let integer payload =
  match Int64.of_string_opt payload with
  | Some value when Int64.to_string value = payload -> Ok value
  | _ -> Error Corrupt

let encode : type a. a Key.t -> a -> (string,error) result = fun key value ->
  match key.kind with
  | Text maximum -> if text_valid maximum value then Ok value else Error Invalid_input
  | Bool -> Ok (if value then "t" else "f")
  | Counter -> Ok (Int64.to_string value)

let decode : type a. a Key.t -> string -> (a,error) result = fun key payload ->
  match key.kind with
  | Text maximum -> if text_valid maximum payload then Ok payload else Error Corrupt
  | Bool -> (match payload with "t" -> Ok true | "f" -> Ok false | _ -> Error Corrupt)
  | Counter -> integer payload

let live_value tx address key =
  let* row = live tx address in
  match row with
  | None -> Ok None
  | Some row -> Result.map (fun value -> Some (row,value)) (decode key row.payload)

let get scope key =
  scope.store.run (fun tx -> Result.map (Option.map snd) (live_value tx (Key.address scope key) key))

let write_value scope tx key row =
  let address = Key.address scope key in
  if not scope.store.tagged then tx.save address row else
  let fence = Key.fill_address scope key in
  let* pending = tx.lookup fence in
  match pending with
  | None -> tx.save address row
  | Some _ -> tx.exchange ~from:fence ~into:address row

let put ?(tags=[]) scope key ~ttl value =
  let* tags = checked_tags scope tags in
  let* payload = encode key value in
  scope.store.run (fun tx -> let* row = make_row ~tags tx ttl payload in write_value scope tx key row)

let add ?(tags=[]) scope key ~ttl value =
  let* tags = checked_tags scope tags in
  let* payload = encode key value in
  let address = Key.address scope key in
  scope.store.run (fun tx ->
    let* current = live_value tx address key in
    match current with
    | Some _ -> Ok false
    | None ->
        let* row = make_row ~tags tx ttl payload in
        let* () = write_value scope tx key row in Ok true)

let touch scope key ~ttl =
  let address = Key.address scope key in
  scope.store.run (fun tx ->
    let* current = live_value tx address key in
    match current with
    | None -> Ok false
    | Some (old,_) ->
        let* row = make_row ~tags:old.tags tx ttl old.payload in
        let* () = tx.save address row in Ok true)

let invalidate_addresses tx address fence =
  let* pending = tx.lookup fence in
  let* () = match pending with None -> Ok () | Some _ -> tx.remove fence in
  let* current = tx.lookup address in
  match current with
  | None -> Ok false
  | Some row ->
      let* () = tx.remove address in
      Ok (not (expired tx row))

let invalidate scope key =
  let address = Key.address scope key and fence = Key.fill_address scope key in
  scope.store.run (fun tx -> invalidate_addresses tx address fence)

let invalidate_tag scope tag =
  if not scope.store.tagged then Error Configuration else
  let prefix = scope.namespace ^ ":" in
  scope.store.run (fun tx ->
    let* rows = tx.all_rows () in
    let matching = List.filter (fun (address,row) ->
      String.length address > String.length prefix &&
      String.starts_with ~prefix address && List.mem tag row.tags) rows in
    let* () = tx.remove_rows matching in
    let live_value (address,row) =
      let value = match address.[String.length prefix] with 't' | 'b' | 'i' -> true | _ -> false in
      value && not (expired tx row) in
    Ok (List.length (List.filter live_value matching)))

let sum left right =
  if (right > 0L && left > Int64.sub Int64.max_int right) ||
     (right < 0L && left < Int64.sub Int64.min_int right) then Error Overflow
  else Ok (Int64.add left right)
let increment scope key ~initial ~delta ~ttl =
  let address = Key.address scope key in
  scope.store.run (fun tx ->
    let* current = live_value tx address key in
    match current with
    | Some (row,old) ->
        let* updated = sum old delta in
        let* () = tx.save address {row with payload=Int64.to_string updated} in
        Ok updated
    | None ->
        let* updated = sum initial delta in
        let* row = make_row tx ttl (Int64.to_string updated) in
        let* () = write_value scope tx key row in
        Ok updated)

type lock_key = string
type lease = {origin:unit ref;scope:namespace;address:string;owner:int64}

let lock_key = validated_name 96
let lease_owner payload =
  let* value = integer payload in if value > 0L then Ok value else Error Corrupt
let acquire scope key ~ttl =
  let address = storage_address scope.namespace "l" key in
  scope.store.run (fun tx ->
    let* current = live tx address in
    match current with
    | Some row -> let* _ = lease_owner row.payload in Ok None
    | None ->
        let* owner = tx.fresh_owner () in
        let* row = make_row tx ttl (Int64.to_string owner) in
        let* () = tx.save address row in
        Ok (Some {origin=scope.store.identity;scope=scope.namespace;address;owner}))

let with_owned_lease scope lease use =
  if scope.store.identity != lease.origin || scope.namespace <> lease.scope then Error Invalid_input
  else scope.store.run (fun tx ->
    let* current = live tx lease.address in
    match current with
    | None -> Ok false
    | Some row ->
        let* owner = lease_owner row.payload in
        if owner <> lease.owner then Ok false else use tx row)

let renew scope lease ~ttl =
  with_owned_lease scope lease (fun tx current ->
    let* proposed = make_row ~tags:current.tags tx ttl current.payload in
    if proposed.expires <= current.expires then Ok true else
    let* () = tx.save lease.address proposed in
    Ok true)

let release scope lease =
  with_owned_lease scope lease (fun tx _ ->
    let* () = tx.remove lease.address in
    Ok true)
