type limits = { bytes : int; scalars : int }
type t = { value : string; scalar_count : int; limits : limits }
type form = NFC | NFKC
type error = Invalid_limits | Byte_limit | Scalar_limit | Invalid_utf8 of int

let maximum_bytes = 16_384
let maximum_scalars = 4_096

let limits ~max_bytes ~max_scalars =
  if max_bytes < 0 || max_bytes > maximum_bytes
     || max_scalars < 0 || max_scalars > maximum_scalars
  then Error Invalid_limits
  else Ok { bytes = max_bytes; scalars = max_scalars }

let of_string limits value =
  let length = String.length value in
  let rec scan offset count =
    if offset = length then Ok { value; scalar_count = count; limits }
    else if count = limits.scalars then Error Scalar_limit
    else
      let decoded = String.get_utf_8_uchar value offset in
      if Uchar.utf_decode_is_valid decoded then
        scan (offset + Uchar.utf_decode_length decoded) (count + 1)
      else Error (Invalid_utf8 offset)
  in
  if length > limits.bytes then Error Byte_limit else scan 0 0

let to_string text = text.value
let length_bytes text = String.length text.value
let length_scalars text = text.scalar_count
let unicode_version = Uunf.unicode_version

let normalize form text =
  let normalizer = Uunf.create (match form with NFC -> `NFC | NFKC -> `NFKC) in
  let length = length_bytes text in
  let output = Buffer.create (min length 256) in
  let scalars = ref 0 in
  let rec drain input =
    match Uunf.add normalizer input with
    | `Await | `End -> Ok ()
    | `Uchar scalar ->
      if Uchar.utf_8_byte_length scalar > text.limits.bytes - Buffer.length output then
        Error Byte_limit
      else if !scalars = text.limits.scalars then Error Scalar_limit
      else (
        Buffer.add_utf_8_uchar output scalar;
        incr scalars;
        drain `Await)
  in
  let rec feed offset =
    if offset = length then
      Result.map (fun () ->
        { value = Buffer.contents output; scalar_count = !scalars; limits = text.limits })
        (drain `End)
    else
      let decoded = String.get_utf_8_uchar text.value offset in
      match drain (`Uchar (Uchar.utf_decode_uchar decoded)) with
      | Error _ as error -> error
      | Ok () -> feed (offset + Uchar.utf_decode_length decoded)
  in
  feed 0
