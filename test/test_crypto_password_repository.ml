module Credential_repository = struct
  let decode_column = Framework_crypto_persistence.Password.record_of_string
  let encode_column = Framework_crypto_persistence.Password.record_to_string
end

let () =
  let fixture = String.concat "$" ["fw-argon2id-v1"; String.make 22 'A'; String.make 43 'A'] in
  match Credential_repository.decode_column fixture with
  | Ok record when Credential_repository.encode_column record = fixture -> ()
  | Ok _ | Error _ -> failwith "credential column did not round-trip"
