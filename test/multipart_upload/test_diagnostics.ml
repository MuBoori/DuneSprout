module M = Framework_core.Multipart

let policy = Option.get (M.policy ~field:"document" ~format:Utf8_text ~max_bytes:16)
let media = "multipart/form-data; boundary=owned-boundary"

let part name ?filename ?media content =
  "Content-Disposition: form-data; name=\"" ^ name ^ "\"" ^
  Option.fold ~none:"" ~some:(fun filename -> "; filename=\"" ^ filename ^ "\"") filename ^
  Option.fold ~none:"" ~some:(fun media -> "\r\nContent-Type: " ^ media) media ^
  "\r\n\r\n" ^ content

let encode parts =
  String.concat "" (List.map (fun data -> "--owned-boundary\r\n" ^ data ^ "\r\n") parts) ^
  "--owned-boundary--\r\n"

let token = part "_token" "dummy-secret-marker"
let file ?(name="document") ?(filename="notes.txt") ?(media="text/plain") content =
  part name ~filename ~media content

let fragmented ?(content_type=media) policy body =
  let expected = M.decode_detailed policy ~content_type body in
  let n = String.length body in
  for split = 0 to n do
    let decoder = M.Stream.create policy ~content_type in
    M.Stream.feed decoder (String.sub body 0 split);
    M.Stream.feed decoder (String.sub body split (n - split));
    assert (M.Stream.finish_detailed decoder = expected)
  done;
  let decoder = M.Stream.create policy ~content_type in
  String.iter (fun c -> M.Stream.feed decoder (String.make 1 c)) body;
  assert (M.Stream.finish_detailed decoder = expected)

let rejects ?(content_type=media) body location reason legacy =
  assert (match M.decode_detailed policy ~content_type body with
    | Error diagnostic -> diagnostic.location = location && diagnostic.reason = reason
    | Ok _ -> false);
  assert (M.decode policy ~content_type body = Error legacy);
  fragmented ~content_type policy body

let () =
  let good = file "valid résumé" in
  List.iter (fun parts ->
    fragmented policy (encode parts);
    let original = Result.get_ok (M.decode policy ~content_type:media (encode parts)) in
    let detailed = Result.get_ok (M.decode_detailed policy ~content_type:media (encode parts)) in
    assert (original = detailed);
    let submitted, upload = detailed in
    assert (submitted = "dummy-secret-marker" && M.filename upload = "notes.txt");
    assert (M.content upload = "valid résumé" && M.size upload = 14))
    [[token; good]; [good; token]];
  let field = M.File "document" in
  rejects ~content_type:"text/plain" (encode [token; good]) Request Unsupported_media Bad_media;
  rejects "unchecked framing" Request Invalid_framing Malformed;
  rejects (String.make 2065 'x') Request Body_limit Over_limit;
  rejects (encode [token; file ~name:"foreign-marker" "text"]) Request Unknown_part Malformed;
  rejects (encode [token; good; good]) Request Part_limit Malformed;
  rejects (encode [good]) Csrf Missing_token Invalid_token;
  rejects (encode [token; token]) Csrf Duplicate_token Invalid_token;
  rejects (encode [part "_token" ""; good]) Csrf Invalid_token_part Invalid_token;
  rejects (encode [part "_token" ~filename:"private-marker.txt" "text"; good]) Csrf
    Invalid_token_part Invalid_token;
  rejects (encode [token]) field Missing_file Malformed;
  rejects (encode [good; good]) field Duplicate_file Malformed;
  rejects (encode [token; part "document" "private-marker"]) field Invalid_file_part Malformed;
  rejects (encode [token; file ~filename:"" ~media:"application/octet-stream" ""])
    field Missing_file Malformed;
  rejects (encode [token; file ~filename:"../private-marker.txt" "text"])
    field Invalid_filename Malformed;
  rejects (encode [token; file ~media:"application/octet-stream" "private-marker"])
    field Invalid_file_media Malformed;
  rejects (encode [token; file ""]) field Empty_file Malformed;
  rejects (encode [token; file "private-marker\000"]) field Invalid_file_content Malformed;
  rejects (encode [token; file (String.make 17 'x')]) field File_limit Over_limit;
  let _, upload = Result.get_ok
    (M.decode_detailed policy ~content_type:media (encode [token; file (String.make 16 'x')])) in
  assert (M.size upload = 16);
  let alternate = Option.get (M.policy ~field:"selected" ~format:Utf8_text ~max_bytes:16) in
  assert (match M.decode_detailed alternate ~content_type:media (encode [token; good]) with
    | Error {location=Request; reason=Unknown_part} -> true | _ -> false);
  assert (match M.decode_detailed alternate ~content_type:media (encode [token]) with
    | Error {location=File "selected"; reason=Missing_file} -> true | _ -> false);
  let wider = Option.get (M.policy ~field:"document" ~format:Utf8_text ~max_bytes:128) in
  let false_boundaries = "α\r\n--owned-boundary-\r\n--owned-boundary--\r\r\nlast" in
  let encoded = encode [token; file false_boundaries] in
  let _, upload = Result.get_ok (M.decode_detailed wider ~content_type:media encoded) in
  assert (M.content upload = false_boundaries);
  fragmented wider encoded;
  rejects (encode [token; good] ^ "trailing") Request Invalid_framing Malformed;
  rejects ~content_type:"wrong/media" (String.make 2065 'x') Request Body_limit Over_limit;
  let large = Option.get (M.policy ~field:"document" ~format:Utf8_text ~max_bytes:65536) in
  let overhead = String.length (encode [file ""; token]) in
  let content = String.make (65536 - overhead) 'z' in
  let full = encode [file content; token] in
  assert (String.length full = 65536);
  let decoder = M.Stream.create large ~content_type:media in
  let bytes = Array.init 256 (fun n -> String.make 1 (Char.chr n)) in
  String.iter (fun byte -> M.Stream.feed decoder bytes.(Char.code byte)) full;
  let _, upload = Result.get_ok (M.Stream.finish_detailed decoder) in
  assert (M.content upload = content);
  assert (match M.Stream.feed decoder "" with
    | exception Invalid_argument _ -> true | () -> false);
  let decoder = M.Stream.create large ~content_type:media in
  M.Stream.feed decoder full;
  M.Stream.feed decoder "x";
  assert (M.Stream.finish decoder = Error M.Over_limit);
  print_endline "Multipart diagnostics identify declared fields and preserve coarse rejection outcomes."
