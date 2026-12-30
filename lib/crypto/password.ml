type input = string
type profile = Current | Candidate
type record = { profile : profile; salt : string; tag : string }

let ( let* ) = Result.bind

let input bytes =
  let length = String.length bytes in
  if length < 1 || length > 1024 then Error Error.Invalid_input
  else Ok bytes

let derive context profile input =
  let native = match profile with Current -> Native.password_hash | Candidate -> Native.password_candidate_hash in
  let* salt, tag = native context input in
  Ok { profile; salt; tag }

let check context input { profile; salt; tag } =
  let native = match profile with Current -> Native.password_verify | Candidate -> Native.password_candidate_verify in
  native context input salt tag

let hash runtime input = Runtime.run runtime (fun () -> derive (Runtime.context runtime) Current input)
let verify runtime input record = Runtime.run runtime (fun () -> check (Runtime.context runtime) input record)

let profile_name = function Current -> "fw-argon2id-v1" | Candidate -> "fw-argon2id-v2"
let encode = Base64.encode_exn ~alphabet:Base64.uri_safe_alphabet ~pad:false

let record_to_string { profile; salt; tag } =
  String.concat "$" [profile_name profile; encode salt; encode tag]

let decode ~length ~encoded_length wire =
  if String.length wire <> encoded_length then Error Error.Invalid_input
  else
    match Base64.decode ~alphabet:Base64.uri_safe_alphabet ~pad:false wire with
    | Ok bytes when String.length bytes = length && encode bytes = wire -> Ok bytes
    | Ok _ | Error _ -> Error Error.Invalid_input

let parse profile wire =
  if String.length wire > 128 then Error Error.Invalid_input
  else match String.split_on_char '$' wire with
    | [id; salt; tag] when id = profile_name profile ->
      let* salt = decode ~length:16 ~encoded_length:22 salt in
      let* tag = decode ~length:32 ~encoded_length:43 tag in
      Ok { profile; salt; tag }
    | _ -> Error Error.Invalid_input

let record_of_string = parse Current

module Candidate = struct
  type verification = Rejected | Accepted | Upgrade of record
  type dummies = { current : record; candidate : record }

  let record_of_string = parse Candidate

  let prepare_dummies runtime input =
    Runtime.run runtime (fun () ->
      let context = Runtime.context runtime in
      let* current = derive context Current input in
      let* candidate = derive context Candidate input in
      Ok { current; candidate })

  let verify_and_prepare runtime ~dummies ~promote input record =
    Runtime.run runtime (fun () ->
      let context = Runtime.context runtime in
      let verify = check context input in
      match record with
      | Some ({ profile = Current; _ } as current) ->
          let* matched = verify current in
          if matched && promote then
            let* upgraded = derive context Candidate input in
            Ok (Upgrade upgraded)
          else
            let* _ = verify dummies.candidate in
            Ok (if matched then Accepted else Rejected)
      | Some ({ profile = Candidate; _ } as candidate) ->
          let* _ = verify dummies.current in
          let* matched = verify candidate in
          Ok (if matched then Accepted else Rejected)
      | None ->
          let* _ = verify dummies.current in
          let* _ = verify dummies.candidate in
          Ok Rejected)
end
