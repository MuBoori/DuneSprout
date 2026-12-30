type registry_error = Invalid_declaration
type 'a codec = { entries : ('a * string) list; equal : 'a -> 'a -> bool }
module Uniqueness_scope = struct
  type t = string
  let make text =
    if String.length text >= 1 && String.length text <= 64 &&
       String.for_all (function 'a'..'z' | '0'..'9' | ':' | '.' | '_' | '-' -> true | _ -> false) text
    then Ok text else Error Invalid_declaration
  let to_string value = value
end

module Queue = struct
  type t = string
  let default = "default"
  let to_string queue = queue
  let make text =
    if String.length text >= 1 && String.length text <= 32 &&
       (match text.[0] with 'a' .. 'z' -> true | _ -> false) &&
       String.for_all (function 'a' .. 'z' | '0' .. '9' | '-' | '_' -> true | _ -> false) text
    then Ok text else Error Invalid_declaration
end

type routing = { default : Queue.t; allowed : Queue.t list }

type 'a job = {
  witness : unit ref; name : string; version : int; codec : 'a codec;
  slot : int option; execution_slot : int option; chain : bool; batch : bool;
  uniqueness : (string * Uniqueness_scope.t) list option;
  routing : routing option;
}

module Codec = struct
  let max_bytes = 32
  let codes codec = List.map snd codec.entries |> List.sort String.compare

  let valid_code code =
    let length = String.length code in
    length >= 1 && length <= max_bytes && String.for_all (fun c -> c >= ' ' && c <= '~') code

  let enum entries ~equal =
    let rec distinct = function
      | [] -> true
      | (value, code) :: rest ->
          valid_code code &&
          not (List.exists (fun (other, text) -> equal value other || String.equal code text) rest) &&
          distinct rest in
    if entries = [] || List.compare_length_with entries 32 > 0 || not (distinct entries) then
      Error Invalid_declaration
    else Ok {entries; equal}

  let encode codec value =
    List.find_map (fun (candidate, code) ->
      if codec.equal candidate value then Some code else None) codec.entries

  let decode codec text =
    if not (valid_code text) then None else
      List.find_map (fun (value, code) ->
        if String.equal code text then Some value else None) codec.entries
end

let valid_identity ~name ~version =
  let initial = function 'a' .. 'z' -> true | _ -> false in
  let allowed = function 'a' .. 'z' | '0' .. '9' | '_' | '.' | '-' -> true | _ -> false in
  String.length name >= 1 && String.length name <= 64 && initial name.[0] &&
  String.for_all allowed name && version >= 1 && version <= 65535

let make_job ?execution_slot ?(chain=false) ?(batch=false) slot ~name ~version ~codec =
  if valid_identity ~name ~version
  then Ok {witness = ref (); name; version; codec; slot; execution_slot; chain; batch; uniqueness=None; routing=None}
  else Error Invalid_declaration

let name job = job.name
let version job = job.version
let codec job = job.codec
let same_declaration left right = left.witness == right.witness

type occurrence_id = string
type delivery_key = occurrence_id * int

let lower_hex length text =
  String.length text = length &&
  String.for_all (function '0' .. '9' | 'a' .. 'f' -> true | _ -> false) text

let is_submission_key = lower_hex 32
let valid_delay delay = delay >= 0L && delay <= 2678400000L
let valid_submission_request ~operation_id ~delay_ms = is_submission_key operation_id && valid_delay delay_ms
let occurrence_id text = if lower_hex 24 text then Ok text else Error Invalid_declaration
let occurrence_text id = id
let valid_slot slot = slot >= 0 && slot <= 7
let make_delivery_key occurrence ~slot = if valid_slot slot then Some (occurrence, slot) else None
let delivery_key_text (occurrence, slot) = Printf.sprintf "event:%s%02x" occurrence slot
let delivery_identity key = key
let delivery_key occurrence ~slot = Option.map delivery_key_text (make_delivery_key occurrence ~slot)

let delivery_key_of_string text =
  if String.length text = 32 && String.starts_with ~prefix:"event:" text &&
     text.[30] = '0' && text.[31] >= '0' && text.[31] <= '7'
  then match occurrence_id (String.sub text 6 24) with
    | Ok occurrence -> Some (occurrence, Char.code text.[31] - Char.code '0')
    | Error _ -> None
  else None

let parse_delivery_key = delivery_key_of_string
let declare ~name ~version ~codec = make_job None ~name ~version ~codec
let declare_unique_job ~scope ~name ~version ~codec =
  Result.map (fun job ->
    {job with uniqueness=Some (List.map (fun (value,code) -> code,scope value) codec.entries)})
    (declare ~name ~version ~codec)

let routing job = job.routing

let routed_policy ~default ~allow =
  if List.compare_length_with allow 7 > 0 then Error Invalid_declaration else
  let allowed = List.sort String.compare (default :: allow) in
  if List.length (List.sort_uniq String.compare allowed) <> List.length allowed
  then Error Invalid_declaration else Ok {default;allowed}

let declare_routed_job ?scope ~default ~allow ~name ~version ~codec () =
  Result.bind (routed_policy ~default ~allow) (fun routing ->
    let declared = match scope with
      | None -> declare ~name ~version ~codec
      | Some scope -> declare_unique_job ~scope ~name ~version ~codec in
    Result.map (fun job -> {job with routing=Some routing}) declared)

let declare_routed_chain_job ~default ~allow ~name ~version ~codec =
  Result.bind (routed_policy ~default ~allow) (fun routing ->
    Result.map (fun job -> {job with routing=Some routing})
      (make_job ~chain:true None ~name ~version ~codec))

let declare_routed_batch_job ~default ~allow ~name ~version ~codec =
  Result.bind (routed_policy ~default ~allow) (fun routing ->
    Result.map (fun job -> {job with routing=Some routing})
      (make_job ~batch:true None ~name ~version ~codec))

module Storage = struct
  type cohort = Ordinary | Routed
  let ordinary_max = 65_535L
  let routed_max = 131_070L
  let routed_chain_max = 196_605L
  let routed_batch_max = 262_140L
  let version job =
    let logical = Int64.of_int job.version in
    match job.routing with
    | None -> logical
    | Some _ -> Int64.add (if job.batch then routed_chain_max else if job.chain then routed_max else ordinary_max) logical

  let decode_version physical =
    if physical < 1L || physical > routed_max then None
    else if physical <= ordinary_max then Some (Ordinary,Int64.to_int physical)
    else Some (Routed,Int64.to_int (Int64.sub physical ordinary_max))

  let decode_routed_chain_version physical =
    if physical <= routed_max || physical > routed_chain_max then None
    else Some (Int64.to_int (Int64.sub physical routed_max))

  let decode_routed_batch_version physical =
    if physical <= routed_chain_max || physical > routed_batch_max then None
    else Some (Int64.to_int (Int64.sub physical routed_chain_max))
end

let unique job = Option.is_some job.uniqueness
let uniqueness_scope job ~payload =
  Option.bind job.uniqueness (List.assoc_opt payload)

let declare_event_job ~slot ~name ~version ~codec =
  if valid_slot slot then make_job (Some slot) ~name ~version ~codec else Error Invalid_declaration
let declare_exclusive_job ~slot ~name ~version ~codec =
  if slot < 1 || slot > 64 then Error Invalid_declaration
  else make_job ~execution_slot:slot None ~name ~version ~codec

let declare_chain_job ~name ~version ~codec = make_job ~chain:true None ~name ~version ~codec
let chain_job job = job.chain

module Group_key (Layout : sig val prefix : string val positions : int end) = struct
  type id = string
  let id value = if lower_hex 24 value then Ok value else Error Invalid_declaration
  let text id = id
  let step id position =
    if position < 0 || position >= Layout.positions then None
    else Some (Printf.sprintf "%s%s%02x" Layout.prefix id position)
  let read text =
    if String.length text = 32 && String.starts_with ~prefix:Layout.prefix text
       && text.[30] = '0' && text.[31] >= '0' && text.[31] <= '9'
    then match id (String.sub text 6 24) with
      | Ok id ->
          let position = Char.code text.[31] - Char.code '0' in
          if position < Layout.positions then Some (id,position) else None
      | Error _ -> None
    else None
end

module Chain_key = struct
  let max_steps = 8
  let success = 8
  let failure = 9
  include Group_key (struct let prefix = "chain:" let positions = 10 end)
end

let declare_batch_job ~name ~version ~codec = make_job ~batch:true None ~name ~version ~codec
let batch_job job = job.batch

module Batch_key = struct
  let max_members = 8
  let success = 8
  let failure = 9
  include Group_key (struct let prefix = "batch:" let positions = 10 end)
end

let delivery_slot job = job.slot
let execution_slot job = job.execution_slot
let accepts_key job text =
  if chain_job job then Option.is_some (Chain_key.read text)
  else if batch_job job then Option.is_some (Batch_key.read text) else
  match job.slot with
  | None -> is_submission_key text
  | Some slot -> match delivery_key_of_string text with Some (_, n) -> n = slot | None -> false
