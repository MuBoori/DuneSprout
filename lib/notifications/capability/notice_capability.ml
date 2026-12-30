type id = string
type request_id = string
type content = Summary_ready | Announcement_available
type filter = All | Unread_only | Read_only
type state = Unread | Read
type error = Denied | Invalid_input | Closed | Full | Conflict | Commit_unknown | Indeterminate | Unavailable
type item = { id : id; content : content; state : state }
type page = { items : item list; next : id option }

module Crypto = Framework_crypto
module Identity = Crypto.Purpose(struct let name = "notification.public_id.v1" end)()
let id_of_string wire =
  match Crypto.Token.digest_of_string Identity.value wire with Ok _ -> Some wire | Error _ -> None
let id_to_string id = id
let fresh_id runtime =
  let open Result in
  bind (Crypto.Token.create runtime Identity.value) (Crypto.Token.digest runtime)
  |> map Crypto.Token.digest_to_string |> map_error (fun _ -> Unavailable)
let request_id_of_string text =
  if String.length text = 32 && String.for_all (function '0'..'9' | 'a'..'f' -> true | _ -> false) text
  then Some text else None
let request_id_to_string key = key
let encode = function Summary_ready -> "summary_ready" | Announcement_available -> "announcement_available"
let decode = function "summary_ready" -> Some Summary_ready | "announcement_available" -> Some Announcement_available | _ -> None

type 'a scoped = { owner:Eio.Private.Fiber_context.t; domain:Domain.id; service:'a option Atomic.t }
type reads = { get:id -> (item option,error) result; list:filter -> before:id option -> limit:int -> (page,error) result }
type sends = { publish:request_id -> content -> (id,error) result;
               publication:request_id -> content -> (id option,error) result }
type inbox = reads scoped
type marker = (id -> (unit,error) result) scoped
type sender = sends scoped
let owner () = Effect.perform Eio.Private.Effects.Get_context
let scoped operations run =
  let value = {owner=owner (); domain=Domain.self (); service=Atomic.make (Some operations)} in
  Fun.protect ~finally:(fun () -> Atomic.set value.service None) (fun () -> run value)
let use value f =
  match Atomic.get value.service with
  | Some operations when value.domain = Domain.self () && value.owner == owner () -> f operations
  | _ -> Error Closed

let with_inbox ~get ~list run = scoped {get;list} run
let with_marker ~mark_read run = scoped mark_read run
let with_sender ~publish ~publication run = scoped {publish;publication} run
let list inbox filter ~before ~limit = use inbox (fun ops ->
  if limit < 1 || limit > 16 then Error Invalid_input else ops.list filter ~before ~limit)
let get inbox id = use inbox (fun ops -> ops.get id)
let mark_read marker id = use marker (fun mark -> mark id)
let publish sender key content = use sender (fun ops -> ops.publish key content)
let publication sender key content = use sender (fun ops -> ops.publication key content)
