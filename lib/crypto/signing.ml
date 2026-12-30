module Key = Runtime.Key

type 'p private_key = Key.key
type 'p public_key = Key.key
type 'p signature = string

let generate rt _purpose ~id = Key.generate rt Native.Dsa65 ~id None
let private_key_of_seed rt _purpose ~id = Key.of_seed rt Native.Dsa65 ~id ~length:32
let private_key_to_seed = Key.seed
let public_key_of_bytes rt _purpose ~id = Key.of_public rt Native.Dsa65 ~id ~length:1952
let public_key_to_bytes = Key.public_bytes
let private_key_id = Key.id
let public_key_id = Key.id
let destroy_private_key = Key.destroy
let destroy_public_key = Key.destroy

let signature_of_bytes _purpose bytes =
  if String.length bytes = 3309 then Ok bytes else Error Error.Invalid_input
let signature_to_bytes bytes = bytes

let with_message rt key message operation =
  let ( let* ) = Result.bind in
  let* () = Runtime.check rt in
  if String.length message > 1048576 then Error Error.Invalid_input
  else Key.use rt key operation

let sign rt purpose key message =
  with_message rt key message (fun ctx key -> Native.sign_message ctx key (Purpose.name purpose) message)

let verify rt purpose key ~message signature =
  with_message rt key message (fun ctx key -> Native.verify_message ctx key (Purpose.name purpose) message signature)
