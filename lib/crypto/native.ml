type context
type guard
type secret

external loaded_artifact : unit -> string option = "framework_crypto_loaded_artifact"
external loaded_argon2_artifact : unit -> string option = "framework_crypto_loaded_argon2_artifact"

external create_context_native : guard -> context option = "framework_crypto_context_create"
external close_context : context -> unit = "framework_crypto_context_close"
external create_guard : unit -> guard = "framework_crypto_guard_create"
external clear_guard : guard -> unit = "framework_crypto_guard_clear"
external destroy_secret : secret -> unit = "framework_crypto_secret_destroy"
external owns_secret : context -> secret -> bool = "framework_crypto_secret_owned"
external create : guard -> context -> secret option = "framework_crypto_token_create"
external parse : guard -> context -> string -> secret option = "framework_crypto_token_parse"
external digest : guard -> context -> secret -> string -> string option = "framework_crypto_token_digest"
external matches : guard -> context -> secret -> string -> string -> bool option = "framework_crypto_token_matches"
external to_wire : guard -> context -> secret -> string option = "framework_crypto_token_export"

let guarded operation =
  let guard = create_guard () in
  Fun.protect ~finally:(fun () -> clear_guard guard) (fun () -> operation guard)

let file_sha256 path =
  In_channel.with_open_bin path (fun input ->
    let buffer = Bytes.create 65536 in
    let rec read state =
      let length = In_channel.input input buffer 0 (Bytes.length buffer) in
      if length = 0 then Digestif.SHA256.(to_hex (get state))
      else read (Digestif.SHA256.feed_bytes state ~len:length buffer)
    in
    read Digestif.SHA256.empty)

let qualified_artifact ~path ~sha256 = function
  | None -> false
  | Some loaded ->
    try
      Unix.realpath loaded = path
      && (Unix.stat path).st_kind = Unix.S_REG
      && file_sha256 path = sha256
    with Sys_error _ | Unix.Unix_error _ -> false

let create_context () =
  if qualified_artifact ~path:Crypto_artifact.path ~sha256:Crypto_artifact.sha256 (loaded_artifact ())
    && qualified_artifact ~path:Crypto_artifact.argon2_path ~sha256:Crypto_artifact.argon2_sha256 (loaded_argon2_artifact ())
  then guarded create_context_native
  else None
let token_create context = guarded (fun guard -> create guard context)
let token_parse context wire = guarded (fun guard -> parse guard context wire)
let token_digest context token purpose = guarded (fun guard -> digest guard context token purpose)
let token_matches context token purpose expected = guarded (fun guard -> matches guard context token purpose expected)
let token_to_wire context token = guarded (fun guard -> to_wire guard context token)

type profile = Kem768 | Dsa65
type key
type shared
(* Native status codes are private to the binding. Unknown failures fail closed. *)
type 'a native_result = ('a, int) result

external key_destroy : key -> unit = "framework_crypto_key_destroy"
external shared_destroy : shared -> unit = "framework_crypto_secret_destroy"
external key_owned : context -> key -> bool = "framework_crypto_key_owned"
external shared_owned : context -> shared -> bool = "framework_crypto_secret_owned"
external keygen : guard -> context -> profile -> string option -> (key * key) native_result = "framework_crypto_pq_keygen"
external public_import : guard -> context -> profile -> string -> key native_result = "framework_crypto_pq_import"
external key_bytes : guard -> context -> key -> string native_result = "framework_crypto_pq_public"
external seed_bytes : guard -> context -> key -> bytes native_result = "framework_crypto_pq_seed"
external encap : guard -> context -> key -> (string * shared) native_result = "framework_crypto_pq_encap"
external decap : guard -> context -> key -> string -> shared native_result = "framework_crypto_pq_decap"
external equal : guard -> context -> shared -> shared -> bool native_result = "framework_crypto_pq_equal"
external sign : guard -> context -> key -> string -> string -> string native_result = "framework_crypto_pq_sign"
external verify : guard -> context -> key -> string -> string -> string -> bool native_result
  = "framework_crypto_pq_verify_bytecode" "framework_crypto_pq_verify"
external hash_password : guard -> context -> string -> (string * string) native_result
  = "framework_crypto_password_hash"
external verify_password : guard -> context -> string -> string -> string -> bool native_result
  = "framework_crypto_password_verify"

external hash_password_candidate : guard -> context -> string -> (string * string) native_result
  = "framework_crypto_password_candidate_hash"
external verify_password_candidate : guard -> context -> string -> string -> string -> bool native_result
  = "framework_crypto_password_candidate_verify"

let guarded_result operation =
  match guarded operation with
  | Ok _ as ok -> ok
  | Error 0 -> Error Error.Closed
  | Error 1 -> Error Error.Invalid_input
  | Error 3 -> Error Error.Authentication_failed
  | Error _ -> Error Error.Crypto_failure

let generate c profile seed = guarded_result (fun g -> keygen g c profile seed)
let import_public c profile raw = guarded_result (fun g -> public_import g c profile raw)
let export_public c key = guarded_result (fun g -> key_bytes g c key)
let export_seed c key = guarded_result (fun g -> seed_bytes g c key)
let encapsulate c key = guarded_result (fun g -> encap g c key)
let decapsulate c key ct = guarded_result (fun g -> decap g c key ct)
let equal_shared c a b = guarded_result (fun g -> equal g c a b)
let sign_message c key label msg = guarded_result (fun g -> sign g c key label msg)
let verify_message c key label msg signature = guarded_result (fun g -> verify g c key label msg signature)
let password_hash c input = guarded_result (fun g -> hash_password g c input)
let password_verify c input salt tag = guarded_result (fun g -> verify_password g c input salt tag)

let password_candidate_hash c input = guarded_result (fun g -> hash_password_candidate g c input)
let password_candidate_verify c input salt tag =
  guarded_result (fun g -> verify_password_candidate g c input salt tag)

type master
external make_master : guard -> context -> string option -> master native_result = "framework_crypto_master_create"
external master_destroy : master -> unit = "framework_crypto_secret_destroy"
external master_owned : context -> master -> bool = "framework_crypto_secret_owned"
external export_master : guard -> context -> master -> bytes native_result = "framework_crypto_master_export"
external seal : guard -> context -> master -> string * string * string -> string -> string native_result
  = "framework_crypto_envelope_seal"
external open_envelope : guard -> context -> master -> string * string * string -> string -> string native_result
  = "framework_crypto_envelope_open"

let master_create c snapshot = guarded_result (fun g -> make_master g c snapshot)
let master_export c key = guarded_result (fun g -> export_master g c key)
let envelope_seal c key meta plain = guarded_result (fun g -> seal g c key meta plain)
let envelope_open c key meta wire = guarded_result (fun g -> open_envelope g c key meta wire)
