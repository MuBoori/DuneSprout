module Key = Runtime.Key

type private_key = Key.key
type public_key = Key.key
type ciphertext = string
type shared_secret = Native.shared

let generate rt ~id = Key.generate rt Native.Kem768 ~id None
let private_key_of_seed rt ~id = Key.of_seed rt Native.Kem768 ~id ~length:64
let private_key_to_seed = Key.seed
let public_key_of_bytes rt ~id = Key.of_public rt Native.Kem768 ~id ~length:1184
let public_key_to_bytes = Key.public_bytes
let private_key_id = Key.id
let public_key_id = Key.id
let destroy_private_key = Key.destroy
let destroy_public_key = Key.destroy
let destroy_shared_secret = Native.shared_destroy

let ciphertext_of_bytes bytes =
  if String.length bytes = 1088 then Ok bytes else Error Error.Invalid_input
let ciphertext_to_bytes bytes = bytes

let encapsulate rt key =
  Key.use rt key ~dispose:(fun (_, shared) -> destroy_shared_secret shared) Native.encapsulate

let decapsulate rt key ciphertext =
  Key.use rt key ~dispose:destroy_shared_secret (fun ctx key -> Native.decapsulate ctx key ciphertext)

let equal_secret rt a b =
  let ( let* ) = Result.bind in
  let* () = Runtime.check rt in
  let ctx = Runtime.context rt in
  if Native.shared_owned ctx a && Native.shared_owned ctx b
  then Runtime.run rt (fun () -> Native.equal_shared ctx a b)
  else Error Error.Closed
