type 'p key = { owner : Runtime.t; id : Key_id.t; purpose : 'p Purpose.t; native : Native.master }
type 'p keyring = { current : 'p key; previous : 'p key list }
type 'p envelope = { id : Key_id.t; wire : string }

let ( let* ) = Result.bind
let max_plaintext = 1048576
let max_context = 4096
let key_id (key : _ key) = key.id
let destroy_key key = Native.master_destroy key.native

let create owner purpose ~id snapshot =
  Runtime.run owner ~dispose:destroy_key (fun () ->
    match Native.master_create (Runtime.context owner) snapshot with
    | Error _ as e -> e
    | Ok native ->
      match Ok { owner; purpose; id; native } with
      | result -> result
      | exception ex -> Native.master_destroy native; raise ex)

let generate_key owner purpose ~id = create owner purpose ~id None

let encryption_key_of_master rt purpose ~id bytes =
  let* () = Runtime.check rt in
  if Bytes.length bytes <> 32 then Error Error.Invalid_input
  else create rt purpose ~id (Some (Bytes.to_string bytes))

let check_key rt key =
  if rt == key.owner && Native.master_owned (Runtime.context rt) key.native then Ok ()
  else Error Error.Closed

let encryption_key_to_master rt key =
  let* () = Runtime.check rt in
  let* () = check_key rt key in
  let erase bytes = Bytes.fill bytes 0 (Bytes.length bytes) '\000' in
  Runtime.run rt ~dispose:(fun (_, bytes) -> erase bytes) (fun () ->
    match Native.master_export (Runtime.context rt) key.native with
    | Error _ as e -> e
    | Ok bytes ->
      match Ok (key.id, bytes) with
      | result -> result
      | exception ex -> erase bytes; raise ex)

let keyring ~current ~previous =
  let rt = current.owner in
  let* () = Runtime.check rt in
  let* () = check_key rt current in
  let rec validate remaining ids = function
    | [] -> Ok { current; previous }
    | _ :: _ when remaining = 0 -> Error Error.Invalid_input
    | key :: rest ->
      let* () = check_key rt key in
      if List.mem key.id ids then Error Error.Invalid_input
      else validate (remaining - 1) (key.id :: ids) rest
  in
  validate 7 [current.id] previous

let envelope_to_bytes env = env.wire

let envelope_of_bytes _purpose wire =
  let length = String.length wire in
  if length < 5 || not (String.starts_with ~prefix:"FWC\001" wire) then Error Error.Authentication_failed
  else
    let id_length = Char.code wire.[4] in
    let overhead = 5 + id_length + 32 + 12 + 16 in
    if id_length < 1 || id_length > 32 || length < overhead || length - overhead > max_plaintext
    then Error Error.Authentication_failed
    else match Key_id.make (String.sub wire 5 id_length) with
      | Error _ -> Error Error.Authentication_failed
      | Ok id -> Ok { id; wire }

let metadata key context = Key_id.to_string (key_id key), Purpose.name key.purpose, context

let seal rt ring ~context plaintext =
  let* () = Runtime.check rt in
  let key = ring.current in
  let* () = check_key rt key in
  if String.length plaintext > max_plaintext || String.length context > max_context then Error Error.Invalid_input
  else Runtime.run rt (fun () ->
    let* wire = Native.envelope_seal (Runtime.context rt) key.native (metadata key context) plaintext in
    Ok { id = key.id; wire })

let open_ rt ring ~context envelope =
  let* () = Runtime.check rt in
  if rt != ring.current.owner then Error Error.Closed
  else
    let selected = if ring.current.id = envelope.id then Some ring.current
      else List.find_opt (fun key -> key_id key = envelope.id) ring.previous in
    match selected with
    | None -> Error Error.Authentication_failed
    | Some key ->
      let* () = check_key rt key in
      if String.length context > max_context then Error Error.Authentication_failed
      else Runtime.run rt (fun () ->
        Native.envelope_open (Runtime.context rt) key.native (metadata key context) envelope.wire)
