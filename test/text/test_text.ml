module Text = Framework_text

let error_name = function
  | Text.Invalid_limits -> "invalid limits"
  | Text.Byte_limit -> "byte limit"
  | Text.Scalar_limit -> "scalar limit"
  | Text.Invalid_utf8 offset -> Printf.sprintf "invalid UTF-8 at %d" offset

let get = function
  | Ok value -> value
  | Error error -> Alcotest.fail (error_name error)

let check_error label expected = function
  | Error actual -> Alcotest.(check string) label (error_name expected) (error_name actual)
  | Ok _ -> Alcotest.fail (label ^ " admitted input")

let limits max_bytes max_scalars = get (Text.limits ~max_bytes ~max_scalars)
let generous = limits Text.maximum_bytes Text.maximum_scalars
let text value = get (Text.of_string generous value)

let check_content label bytes scalars actual =
  Alcotest.(check string) label bytes (Text.to_string actual);
  Alcotest.(check int) "byte length" (String.length bytes) (Text.length_bytes actual);
  Alcotest.(check int) "scalar length" scalars (Text.length_scalars actual)

let admits_exact_bytes () =
  check_content "empty" "" 0 (get (Text.of_string (limits 0 0) ""));
  check_content "different encoding widths" "a\u{00e9}\u{20ac}\u{1f642}" 4
    (get (Text.of_string (limits 10 4) "a\u{00e9}\u{20ac}\u{1f642}"));
  check_content "BOM, NUL, replacement character and highest scalar" "\u{feff}\000\u{fffd}\u{10ffff}" 4
    (text "\u{feff}\000\u{fffd}\u{10ffff}");
  check_content "validation preserves decomposition" "e\u{0301}" 2 (text "e\u{0301}");
  Alcotest.(check string) "qualified Unicode data version" "18.0.0" Text.unicode_version

let rejects_malformed () =
  List.iter (fun (bytes, offset) ->
    check_error "malformed input" (Text.Invalid_utf8 offset) (Text.of_string generous bytes))
    ["\x80", 0; "\xc0\xaf", 0; "\xed\xa0\x80", 0; "\xf4\x90\x80\x80", 0;
     "\xf5\x80\x80\x80", 0; "\xe2\x82", 0; "\xf0\x9f\x99", 0;
     "a\u{00e9}\xe2\x28\xa1", 3]

let input_and_output_bounds () =
  List.iter (fun (max_bytes, max_scalars) ->
    check_error "invalid limits" Text.Invalid_limits (Text.limits ~max_bytes ~max_scalars))
    [-1, 0; 0, -1; Text.maximum_bytes + 1, 1; 1, Text.maximum_scalars + 1; max_int, max_int];
  check_error "input bytes" Text.Byte_limit (Text.of_string (limits 2 2) "\u{20ac}");
  check_error "input scalars" Text.Scalar_limit (Text.of_string (limits 4 1) "ab");
  let exclusion = get (Text.of_string (limits 2 4) "\u{0344}") in
  check_error "canonical byte expansion" Text.Byte_limit (Text.normalize NFC exclusion);
  let ligature = get (Text.of_string (limits 3 2) "\u{fb03}") in
  check_content "NFC keeps the ligature" "\u{fb03}" 1 (get (Text.normalize NFC ligature));
  check_error "compatibility scalar expansion" Text.Scalar_limit (Text.normalize NFKC ligature);
  check_content "compatibility expansion fits exact bounds" "ffi" 3
    (get (Text.normalize NFKC (get (Text.of_string (limits 3 3) "\u{fb03}"))));
  let input = get (Text.of_string (limits 3 3) "e\u{0301}") in
  let normalized = get (Text.normalize NFC input) in
  check_content "canonical composition" "\u{00e9}" 1 normalized;
  check_content "original remains intact" "e\u{0301}" 2 input;
  check_content "empty normalization" "" 0
    (get (Text.normalize NFKC (get (Text.of_string (limits 0 0) ""))))

let bounded_combining_run () =
  let half = Text.maximum_scalars / 2 in
  let marks scalar = String.concat "" (List.init half (fun _ -> scalar)) in
  let high = marks "\u{0315}" and low = marks "\u{0300}" in
  check_content "reorders a combining run at the scalar cap" (low ^ high) Text.maximum_scalars
    (get (Text.normalize NFC (text (high ^ low))));
  check_error "one additional scalar" Text.Scalar_limit
    (Text.of_string generous (high ^ low ^ "\u{0300}"));
  check_error "over the absolute byte cap" Text.Byte_limit
    (Text.of_string generous (String.make (Text.maximum_bytes + 1) 'a'))

let utf8_scalars column =
  let bytes = Buffer.create 32 in
  String.split_on_char ' ' (String.trim column) |> List.iter (fun scalar ->
    Buffer.add_utf_8_uchar bytes (Uchar.of_int (int_of_string ("0x" ^ scalar))));
  Buffer.contents bytes

let check_vector line number =
  let content = String.split_on_char '#' line |> List.hd |> String.trim in
  if content = "" || String.starts_with ~prefix:"@" content then false
  else match String.split_on_char ';' content with
  | [source; nfc; nfd; nfkc; nfkd; ""] ->
    let source = utf8_scalars source and nfc = utf8_scalars nfc and nfd = utf8_scalars nfd
    and nfkc = utf8_scalars nfkc and nfkd = utf8_scalars nfkd in
    let check label form expected values =
      List.iter (fun value ->
        let output = get (Text.normalize form (text value)) in
        if Text.to_string output <> expected then Alcotest.failf "%s differs on vector line %d" label number)
        values in
    check "NFC" NFC nfc [source; nfc; nfd];
    check "NFC of compatibility forms" NFC nfkc [nfkc; nfkd];
    check "NFKC" NFKC nfkc [source; nfc; nfd; nfkc; nfkd];
    true
  | _ -> Alcotest.failf "invalid normalization vector at line %d" number

(* Selected code point rows from Unicode 18.0.0 NormalizationTest.txt.
   See UNICODE-LICENSE.txt and https://www.unicode.org/Public/18.0.0/ucd/NormalizationTest.txt. *)
let representative_vectors = [
  "1E0A 0323;1E0C 0307;0044 0323 0307;1E0C 0307;0044 0323 0307;";
  "00A0;00A0;00A0;0020;0020;";
  "0344;0308 0301;0308 0301;0308 0301;0308 0301;";
  "212B;00C5;0041 030A;00C5;0041 030A;";
  "AC00;AC00;1100 1161;AC00;1100 1161;";
  "F900;8C48;8C48;8C48;8C48;";
  "FB03;FB03;FB03;0066 0066 0069;0066 0066 0069;";
  "FF21;FF21;FF21;0041;0041;";
  "1D400;1D400;1D400;0041;0041;";
]

let normalization_vectors () =
  match Sys.getenv_opt "FRAMEWORK_UNICODE_VECTORS" with
  | None -> List.iteri (fun n line -> ignore (check_vector line (n + 1))) representative_vectors
  | Some path ->
    In_channel.with_open_text path (fun input ->
      let header = "# NormalizationTest-" ^ Text.unicode_version ^ ".txt" in
      Alcotest.(check (option string)) "Unicode data and test corpus agree"
        (Some header) (In_channel.input_line input);
      let _, count = In_channel.fold_lines (fun (line_number, count) line ->
        let count = if check_vector line line_number then count + 1 else count in
        line_number + 1, count) (2, 0) input in
      Alcotest.(check int) "complete Unicode 18 corpus rows" 20_171 count)

let () =
  Alcotest.run "bounded UTF-8 text" [
    "admission", [
      Alcotest.test_case "exact bytes and scalar lengths" `Quick admits_exact_bytes;
      Alcotest.test_case "malformed sequences" `Quick rejects_malformed;
      Alcotest.test_case "input and normalized output bounds" `Quick input_and_output_bounds;
      Alcotest.test_case "combining run at package cap" `Quick bounded_combining_run;
    ];
    "normalization", [Alcotest.test_case "Unicode normalization vectors" `Quick normalization_vectors];
  ]
