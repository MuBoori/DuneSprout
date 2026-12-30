(* Privileged code that links the restricted library still cannot construct a
   verified single-use claim: the type is abstract, so the implementation's real
   record fields (claim_runtime, claim_purpose, claim_jti, claim_expires) are not
   reachable through the interface. *)
let forged : unit Framework_signed_url_internal.claim =
  { Framework_signed_url_internal.claim_runtime = Obj.magic 0;
    claim_purpose = Obj.magic 0; claim_jti = String.make 43 'A'; claim_expires = 0L }
