type t = Invalid_input | Closed | Busy | Provider_unavailable | Crypto_failure | Authentication_failed

let code = function
  | Invalid_input -> "invalid_input"
  | Closed -> "closed"
  | Busy -> "busy"
  | Provider_unavailable -> "provider_unavailable"
  | Crypto_failure -> "crypto_failure"
  | Authentication_failed -> "authentication_failed"

let message = function
  | Invalid_input -> "Invalid cryptographic input"
  | Closed -> "Cryptographic runtime or handle is unavailable"
  | Busy -> "Cryptographic runtime is at capacity"
  | Provider_unavailable -> "The qualified OpenSSL cryptographic provider is unavailable"
  | Crypto_failure -> "Cryptographic operation failed"
  | Authentication_failed -> "Cryptographic authentication failed"
