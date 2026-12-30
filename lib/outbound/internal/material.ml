type ready = { root : string; root_sha256 : string; crl : string option; crl_sha256 : string option }
type state = Ready of ready | Disabled of Error.disabled_reason

let u32 n = let b = Bytes.create 4 in Bytes.set_int32_be b 0 (Int32.of_int n); Bytes.to_string b
let frame r = let crl = Option.value r.crl ~default:"" in u32 (String.length r.root) ^ r.root ^ u32 (String.length crl) ^ crl
