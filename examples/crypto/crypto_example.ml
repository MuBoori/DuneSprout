open Framework_crypto

module Example = Purpose (struct let name = "example.record" end) ()

let ( let* ) = Result.bind

(* Application logic receives an existing runtime and uses typed operations. *)
let round_trip rt =
  let* id = Key_id.make "example-1" in
  let* key = Encryption.generate_key rt Example.value ~id in
  Fun.protect ~finally:(fun () -> Encryption.destroy_key key) @@ fun () ->
  let* ring = Encryption.keyring ~current:key ~previous:[] in
  let context = "record:42" in
  let payload = "example data" in
  let* sealed = Encryption.seal rt ring ~context payload in
  let* received = Encryption.envelope_of_bytes Example.value (Encryption.envelope_to_bytes sealed) in
  let* opened = Encryption.open_ rt ring ~context received in
  let* password = Password.input "development fixture" in
  let* verifier = Password.hash rt password in
  let* valid = Password.verify rt password verifier in
  Ok (String.equal opened payload && valid)

(* Only the reviewable composition root constructs the runtime. *)
let () =
  Eio_main.run (fun env ->
    match Framework_crypto_bootstrap.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) round_trip with
    | Ok true -> print_endline "Crypto example passed"
    | Ok false -> failwith "crypto example did not round trip"
    | Error error -> failwith (Error.code error))
