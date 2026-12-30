type t = Invalid_input | Closed | Busy | Provider_unavailable | Crypto_failure | Authentication_failed

val code : t -> string
val message : t -> string
