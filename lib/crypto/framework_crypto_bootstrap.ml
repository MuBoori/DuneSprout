module Admission = Framework_crypto_internal.Worker.Admission

let with_runtime ~domain_mgr ?workers ?max_waiting f =
  Framework_crypto_internal.Runtime.with_runtime ~domain_mgr ?workers ?max_waiting f

let with_shared_runtime ~domain_mgr ~admission ?workers ?max_waiting f =
  Framework_crypto_internal.Runtime.with_runtime ~domain_mgr ~admission ?workers ?max_waiting f

module Provisioning = struct
  let token_to_wire runtime token = Framework_crypto_internal.Token.token_to_wire runtime token
  let kem_private_key_of_seed = Framework_crypto_internal.Kem.private_key_of_seed
  let kem_private_key_to_seed = Framework_crypto_internal.Kem.private_key_to_seed
  let signing_private_key_of_seed = Framework_crypto_internal.Signing.private_key_of_seed
  let encryption_key_of_master = Framework_crypto_internal.Encryption.encryption_key_of_master
  let encryption_key_to_master = Framework_crypto_internal.Encryption.encryption_key_to_master
  let signing_private_key_to_seed = Framework_crypto_internal.Signing.private_key_to_seed
end
