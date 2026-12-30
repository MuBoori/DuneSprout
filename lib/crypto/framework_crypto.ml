module Internal = Framework_crypto_internal

type runtime = Internal.Runtime.t
type 'p purpose = 'p Internal.Purpose.t

module Error = struct
  type t = Internal.Error.t =
    Invalid_input | Closed | Busy | Provider_unavailable | Crypto_failure | Authentication_failed

  let code t = Internal.Error.code t
  let message t = Internal.Error.message t
end

module Purpose (Name : sig val name : string end) () = struct
  module Label = Internal.Purpose.Make (Name) ()
  type t = Label.t
  let value = Label.value
end

module Key_id = struct
  type t = Internal.Key_id.t
  let make string = Internal.Key_id.make string
  let to_string id = Internal.Key_id.to_string id
end

module Token = struct
  type 'p t = 'p Internal.Token.t
  type 'p digest = 'p Internal.Token.digest

  let create runtime purpose = Internal.Token.create runtime purpose
  let parse runtime purpose wire = Internal.Token.parse runtime purpose wire
  let digest runtime token = Internal.Token.digest runtime token
  let digest_to_string digest = Internal.Token.digest_to_string digest
  let digest_of_string purpose wire = Internal.Token.digest_of_string purpose wire
  let matches runtime token digest = Internal.Token.matches runtime token digest
end

module Kem = Internal.Kem
module Signing = Internal.Signing
module Password = Internal.Password
module Encryption = Internal.Encryption
