module D = Framework_http_internal.Declaration
module R = Test_browser_reply
module B = R.Browser_output

let url s = Result.get_ok (Framework_core.Safe_url.of_string s)
let login = D.browser_destination ~role:D.Login_post ~name:"fixture.login" ~path:(url "/fixture/login")
let edit = D.browser_destination ~role:D.Edit_post ~name:"fixture.edit" ~path:(url "/fixture/edit")
let action = D.browser_destination ~role:D.Action_post ~name:"fixture.action" ~path:(url "/fixture/action")
let detail = D.browser_destination ~role:D.Redirect_get ~name:"fixture.detail" ~path:(url "/fixture/detail")

let check = Alcotest.(check bool)
let equal = Alcotest.(check string)

let destinations () =
  List.iter (fun (declaration, role, path) ->
    let d = Result.get_ok declaration in
    equal "canonical path" path (D.browser_path d);
    check "declared role" true (D.browser_role d = role);
    check "login role" (role = D.Login_post) (Option.is_some (B.login_action d));
    check "edit role" (role = D.Edit_post) (Option.is_some (B.edit_action d));
    check "action role" (role = D.Action_post) (Option.is_some (B.action_destination d));
    check "redirect role" (role = D.Redirect_get) (Option.is_some (B.clean_target d)))
    [login, D.Login_post, "/fixture/login"; edit, D.Edit_post, "/fixture/edit";
     action, D.Action_post, "/fixture/action"; detail, D.Redirect_get, "/fixture/detail"];
  List.iter (fun path ->
    match Framework_core.Safe_url.of_string path with
    | Error _ -> ()
    | Ok path -> check "canonical rejection" true (Result.is_error
        (D.browser_destination ~role:D.Redirect_get ~name:"fixture.detail" ~path)))
    ["/?"; "/?q=a"; "/#"; "/#part"; "/a/../b"; "/./"; "/."; "/a//b"; "/a/"; "/%62";
     "//example"; "/a\\b"; "relative"; "/" ^ String.make 256 'a'];
  List.iter (fun (name, path, expected) ->
    check "destination bounds" expected (Result.is_ok
        (D.browser_destination ~role:D.Login_post ~name ~path:(url path))))
    [String.make 64 'a', "/" ^ String.make 255 'b', true;
     String.make 65 'a', "/", false; "Bad", "/", false; "", "/", false]

let text_bounds () =
  let layout title intro = Option.is_some (B.layout ~title ~introduction:intro) in
  let projection s = Option.is_some (B.projection s) in
  let eacute n = String.concat "" (List.init n (fun _ -> "é")) in
  check "160 title bytes" true (layout (eacute 80) "");
  check "161 title bytes" false (layout (eacute 80 ^ "x") "");
  check "512 intro bytes" true (layout "" (eacute 256));
  check "513 intro bytes" false (layout "" (eacute 256 ^ "x"));
  check "65536 projection bytes" true (projection (eacute 32768));
  check "65537 projection bytes" false (projection (eacute 32768 ^ "x"));
  List.iter (fun byte ->
    let sample = "ok" ^ String.make 1 (Char.chr byte) in
    check "multiline projection" (byte = 9 || byte = 10) (projection sample);
    check "single-line title" false (layout sample "");
    check "single-line introduction" false (layout "" sample))
    (127 :: List.init 32 Fun.id);
  List.iter (fun bytes ->
    check "invalid projection encoding" false (projection bytes);
    check "invalid title encoding" false (layout bytes "");
    check "invalid introduction encoding" false (layout "" bytes))
    ["\x80"; "\xc0\xaf"; "\xe0\x9f\x80"; "\xed\xa0\x80"; "\xf4\x90\x80\x80";
     "\xc2"; "\xe2\x82"; "\xf0\x9f\x98"; "\xff"; "\xe2x\xa0"];
  check "UTF-8 scalar lengths" true (projection "ß文🙂")

let tokens () =
  let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_" in
  let token valid s =
    check "session encoding" valid (Option.is_some (B.session_value s));
    check "csrf encoding" valid (Option.is_some (B.csrf_value s)) in
  String.iteri (fun index last ->
    token (index mod 4 = 0) (String.make 42 '_' ^ String.make 1 last);
    token true (String.make 42 last ^ "A")) alphabet;
  List.iter (token false) [""; String.make 42 'A'; String.make 44 'A';
    String.make 42 'A' ^ "="; "+" ^ String.make 42 'A'; "/" ^ String.make 42 'A';
    String.make 41 'A' ^ "é"; "\000" ^ String.make 42 'A']

let session = String.make 42 'S' ^ "A"
let csrf = String.make 42 'C' ^ "Q"
let other_csrf = String.make 42 'T' ^ "w"
let layout = Option.get (B.layout ~title:"Title &" ~introduction:"Intro < >")
let value = Option.get (B.projection "\n\tPrivate ' \" & </textarea> é")
let projected = "\n\tPrivate &#39; &quot; &amp; &lt;/textarea&gt; é"
let login_form = B.login_form layout (Option.get (B.login_action (Result.get_ok login)))
let edit_form = B.edit_form layout (Option.get (B.edit_action (Result.get_ok edit))) value
let target = Option.get (B.clean_target (Result.get_ok detail))
let pair = B.pair (Option.get (B.session_value session)) (Option.get (B.csrf_value csrf))
let page content =
  "<!doctype html><html><head><meta charset=\"utf-8\"><title>Title &amp;</title></head>" ^
  "<body><p>Intro &lt; &gt;</p>" ^ content ^ "</body></html>"

let form ?(submit = "Submit") action token fields =
  "<form method=\"post\" action=\"" ^ action ^ "\"><input type=\"hidden\" name=\"_token\" value=\"" ^
  token ^ "\">" ^ fields ^ "<button type=\"submit\">" ^ submit ^ "</button></form>"
let login_fields = "<label>Email<input type=\"email\" name=\"email\"></label>" ^
                   "<label>Password<input type=\"password\" name=\"password\"></label>"
let edit_fields = "<label>Body<textarea name=\"body\">\n" ^ projected ^ "</textarea></label>"

(* Compare the entire head and body. An extra canary, form, cookie, credential
   value attribute, header or projection in any other context changes the wire. *)
let contexts profile =
  let module O = Framework_http_internal.Browser_origin in
  let s_name, c_name, attrs = match profile with
    | B.Loopback -> "fw-dev-session", "fw-dev-csrf", "; HttpOnly; Path=/; SameSite=Lax"
    | B.Protected -> "__Host-fw-session", "__Host-fw-csrf", "; Secure; HttpOnly; Path=/; SameSite=Lax" in
  let cookies s c suffix =
    "set-cookie: " ^ s_name ^ "=" ^ s ^ attrs ^ suffix ^ "\r\n" ^
    "set-cookie: " ^ c_name ^ "=" ^ c ^ attrs ^ suffix ^ "\r\n" in
  let other = match profile with B.Loopback -> B.Protected | Protected -> Loopback in
  check "session name recognized" true (O.cookie_kind profile s_name = O.Session);
  check "CSRF name recognized" true (O.cookie_kind profile c_name = O.Csrf);
  check "foreign session denied" true (O.cookie_kind other s_name = O.Wrong_profile);
  check "foreign CSRF denied" true (O.cookie_kind other c_name = O.Wrong_profile);
  check "unrelated cookie" true (O.cookie_kind profile "preferences" = O.Other);
  let issue = cookies session csrf "" and clear = cookies "" "" "; Max-Age=0" in
  let hidden = Option.get (B.csrf_value other_csrf) in
  let location = "location: /fixture/detail\r\n" in
  let html = "text/html" and plain = "text/plain" in
  let cases = [
    B.clean_form Ready (B.action_form layout (Option.get (B.action_destination (Result.get_ok action)))) hidden,
      "200 OK", html, true, "", page (form "/fixture/action" other_csrf "");
    B.private_read (B.private_detail layout value), "200 OK", html, false, "",
      page ("<p>" ^ projected ^ "</p>");
    B.clean_form Ready login_form hidden, "200 OK", html, true, "",
      page (form "/fixture/login" other_csrf login_fields);
    B.clean_form Validation_failed login_form hidden, "422 Unprocessable Entity (WebDAV) (RFC 4918)",
      html, true, "", page ("<p>Validation failed</p>" ^ form "/fixture/login" other_csrf login_fields);
    B.clean_form Revision_conflict edit_form hidden, "409 Conflict", html, true, "",
      page ("<p>Revision conflict</p>" ^ form "/fixture/edit" other_csrf edit_fields);
    B.new_session_form login_form pair, "200 OK", html, false, issue,
      page (form "/fixture/login" csrf login_fields);
    B.new_session_form edit_form pair, "200 OK", html, false, issue,
      page (form "/fixture/edit" csrf edit_fields);
    B.clean_redirect target, "303 See Other", plain, false, location, "";
    B.issued_redirect target pair, "303 See Other", plain, false, location ^ issue, "";
    B.cleared_redirect target, "303 See Other", plain, false, location ^ clear, ""] in
  List.iter (fun (output, status, content_type, same_origin, extra, body) ->
    let wire = Option.get (R._render_browser ~profile output) in
    let referrer = if same_origin then "same-origin" else "no-referrer" in
    let head = "HTTP/1.1 " ^ status ^ "\r\nconnection: close\r\n" ^
      "content-security-policy: default-src 'none'; base-uri 'none'; frame-ancestors 'none'; form-action 'self'; style-src 'self'\r\n" ^
      "x-content-type-options: nosniff\r\nx-frame-options: DENY\r\nreferrer-policy: " ^ referrer ^
      "\r\ncache-control: no-store\r\ncontent-type: " ^ content_type ^ "; charset=utf-8\r\n" ^
      "content-length: " ^ string_of_int (String.length body) ^ "\r\n" ^ extra ^ "\r\n" in
    equal "exact header fields" head wire.head;
    equal "exact body contexts" body wire.body) cases

let response_limit profile =
  let render raw =
    let doc = B.edit_form layout (Option.get (B.edit_action (Result.get_ok edit)))
        (Option.get (B.projection raw)) in
    R._render_browser ~profile (B.new_session_form doc pair) in
  let baseline = Option.get (render (String.make 60000 'x')) in
  (* The cap-sized wire has a six-digit Content-Length. This baseline has five. *)
  let overhead = String.length baseline.head + String.length baseline.body - 60000 + 1 in
  let payload = 262144 - overhead in
  let raw = String.make (payload / 6) '"' ^ String.make (payload mod 6) 'x' in
  let at_cap = Option.get (render raw) in
  Alcotest.(check int) "exact whole response" 262144
    (String.length at_cap.head + String.length at_cap.body);
  check "one byte over frame cap" true (Option.is_none (render (raw ^ "x")));
  check "raw-valid but expanded overflow" true (Option.is_none (render (String.make 65536 '"')))

let emergency_contexts () =
  let module Reply = Framework_http_internal.Reply in
  List.iter (fun (error, body) ->
    List.iter (fun head_only ->
      let wire = Reply.emergency ~head_only error in
      equal "fixed error body" (if head_only then "" else body) wire.body;
      let forbidden = [session; csrf; other_csrf; "Private"; "set-cookie:"; "location:"; "same-origin"] in
      let contains needle haystack =
        let n = String.length needle in
        let rec find i = i + n <= String.length haystack &&
          (String.sub haystack i n = needle || find (i + 1)) in
        find 0 in
      List.iter (fun needle -> check "error header excludes classified fields"
        false (contains needle wire.head)) forbidden) [false; true])
    [Reply.Bad_request, "Invalid HTTP request"; Reply.Internal_error, "Internal server error"]

let named_form () =
  let module F = Framework_view.View.Form in
  let declared = List.map Result.get_ok [login;edit;action;detail] in
  let controls = List.map Option.get [
    F.text ~name:"headline" ~label:"Headline <title>" ~value:"\" onfocus=\"" ~error:"Reject </p><script>" ();
    F.textarea ~name:"body" ~label:"Body" ~value:"\n</textarea>" ();
    F.hidden ~name:"identity" ~value:"a&b" ] in
  let boxes = [Option.get (F.checkbox ~name:"terms" ~label:"Accept <terms>" ~error:"Required & missing" ());
              Option.get (F.checkbox ~name:"updates" ~label:"Updates" ~checked:true ())] in
  let fields = Option.get (F.make_with_checkboxes ~submit:"Save <item>" ~checkboxes:boxes controls) in
  let lookup name = B.named_action ~destinations:declared ~name fields in
  List.iter (fun name -> check "absent or wrong target" true (Option.is_none (lookup name)))
    ["fixture.absent"; "fixture.detail"; "fixture.login"; "fixture.edit"];
  check "ambiguous target" true (Option.is_none
    (B.named_action ~destinations:[Result.get_ok action; Result.get_ok action] ~name:"fixture.action" fields));
  let doc = Option.get (B.actions_form layout ~paragraphs:[] [Option.get (lookup "fixture.action")]) in
  check "document has a validation error" true (B.has_validation_errors doc);
  let hidden = Option.get (B.csrf_value other_csrf) in
  let wire = Option.get (R._render_browser ~profile:B.Loopback (B.clean_form Validation_failed doc hidden)) in
  let fields = "<label>Headline &lt;title&gt;<input type=\"text\" name=\"headline\"" ^
    " value=\"&quot; onfocus=&quot;\" aria-invalid=\"true\"></label>" ^
    "<p role=\"alert\">Reject &lt;/p&gt;&lt;script&gt;</p>" ^
    "<label>Body<textarea name=\"body\">\n\n&lt;/textarea&gt;</textarea></label>" ^
    "<input type=\"hidden\" name=\"identity\" value=\"a&amp;b\">" ^
    "<label>Accept &lt;terms&gt;<input type=\"checkbox\" name=\"terms\" value=\"1\" aria-invalid=\"true\"></label>" ^
    "<p role=\"alert\">Required &amp; missing</p>" ^
    "<label>Updates<input type=\"checkbox\" name=\"updates\" value=\"1\" checked></label>" in
  equal "named form renders escaped controls and just one token"
    (page ("<p>Validation failed</p>" ^ form ~submit:"Save &lt;item&gt;" "/fixture/action" other_csrf fields)) wire.body

let protected_actions () =
  let declared = Result.get_ok action in
  let destination = Option.get (B.action_destination declared) in
  let action = Option.get (B.action ~label:"Close" ~destination ~fields:["ticket_id", "42"]) in
  let document n = B.actions_form layout ~paragraphs:[] (List.init n (fun _ -> action)) in
  let token = Option.get (B.csrf_value other_csrf) in
  let expected = form ~submit:"Close" "/fixture/action" other_csrf
      "<input type=\"hidden\" name=\"ticket_id\" value=\"42\">" in
  List.iter (fun n ->
    let doc = document n in
    check "admit full protected page" true (Option.is_some doc);
    List.iter (fun profile ->
      let response = B.clean_form Ready (Option.get doc) token in
      let wire = Option.get (R._render_browser ~profile response) in
      equal "every action contains exactly one token and its target"
        (page (String.concat "" (List.init n (fun _ -> expected)))) wire.body)
      [B.Loopback; B.Protected]) [32; 64];
  check "one over action limit" true (Option.is_none (document 65));
  let module F = Framework_view.View.Form in
  let field = Option.get (F.text ~name:"title" ~label:"Title" ~value:(String.make 1024 '"') ()) in
  let form = Option.get (F.make ~submit:"Save" [field]) in
  let large = Option.get (B.named_action ~destinations:[declared] ~name:"fixture.action" form) in
  let doc = Option.get (B.actions_form layout ~paragraphs:[] (List.init 64 (fun _ -> large))) in
  check "escaped forms still obey the complete response cap" true
    (Option.is_none (R._render_browser ~profile:B.Protected (B.clean_form Ready doc token)));
  check "paragraph cap unchanged" true
    (Option.is_none (B.actions_form layout ~paragraphs:(List.init 17 (fun _ -> "a")) [action]))

let multipart_form () =
  let module F = Framework_view.View.Form in
  let module M = Framework_core.Multipart in
  let policy = Option.get (M.policy ~field:"document_2" ~format:Utf8_text ~max_bytes:512) in
  let make ~label ?error () = F.multipart ~policy ~label ?error ~submit:"Upload <file>" () in
  check "empty file label refused" true (Option.is_none (make ~label:"" ()));
  check "invalid file message refused" true (Option.is_none (make ~label:"Report" ~error:"bad\nmessage" ()));
  let fields = Option.get (make ~label:"Text <document>" ~error:"File & required" ()) in
  check "file form has no other application controls" true
    (F.fields fields = [] && F.checkboxes fields = []);
  let declared = List.map Result.get_ok [action;login] in
  check "file form rejects a sign-in destination" true
    (Option.is_none (B.named_action ~destinations:declared ~name:"fixture.login" fields));
  let action = Option.get (B.named_action ~destinations:declared ~name:"fixture.action" fields) in
  let doc = Option.get (B.actions_form layout ~paragraphs:[] [action]) in
  check "file error joins form validation" true (B.has_validation_errors doc);
  let csrf = Option.get (B.csrf_value other_csrf) in
  let wire = Option.get (R._render_browser ~profile:B.Loopback (B.clean_form Validation_failed doc csrf)) in
  let expected = "<p>Validation failed</p>" ^
    "<form method=\"post\" action=\"/fixture/action\" enctype=\"multipart/form-data\">" ^
    "<input type=\"hidden\" name=\"_token\" value=\"" ^ other_csrf ^ "\">" ^
    "<label>Text &lt;document&gt;<input type=\"file\" name=\"document_2\"" ^
    " accept=\".txt,text/plain\" required aria-invalid=\"true\"></label>" ^
    "<p role=\"alert\">File &amp; required</p><button type=\"submit\">Upload &lt;file&gt;</button></form>" in
  equal "multipart renderer emits exactly the one authorized control and token" (page expected) wire.body

let contextual_field_error () =
  let module D = Framework_core.Domain_validation in
  let module V = Framework_core.Validation in
  let module F = Framework_view.View.Form in
  let schema = V.required "quantity" (V.integer ~min:1 ~max:9) in
  let check = D.on_field ~field:"quantity" ~code:D.Conflict (fun ~context:available quantity ->
    Ok (if quantity <= available then Some quantity else None)) in
  let issue = match D.for_form schema check ~context:2 ["quantity", "3"] with
    | Error (D.Invalid_domain issue) -> issue
    | Ok _ | Error _ -> Alcotest.fail "capacity rule did not return a field issue" in
  let module Messages = Framework_core.Validation_messages in
  let field_key = Messages.of_domain issue in
  let en = Option.get (Messages.locale "en") and fr = Option.get (Messages.locale "fr") in
  let catalog = Option.get (Messages.catalog ~fallback:en [
    en,[field_key,"Quantity unavailable"];
    fr,[field_key,"Quantité indisponible & à vérifier"];
  ]) in
  let chosen = Messages.select catalog ~accept_language:(Some "fr-CA, en;q=0.8") in
  let message = Option.get (Messages.message chosen field_key) in
  let field = Option.get (F.text ~name:issue.field ~label:"Quantité" ~error:message ()) in
  let fields = Option.get (F.make ~submit:"Submit" [field]) in
  let action = Option.get (B.named_action ~destinations:[Result.get_ok action] ~name:"fixture.action" fields) in
  let document = Option.get (B.actions_form layout ~paragraphs:[] [action]) in
  let token = Option.get (B.csrf_value other_csrf) in
  let wire = Option.get (R._render_browser ~profile:B.Loopback (B.clean_form Validation_failed document token)) in
  let expected = "<label>Quantité<input type=\"text\" name=\"quantity\" value=\"\" aria-invalid=\"true\"></label>" ^
    "<p role=\"alert\">Quantité indisponible &amp; à vérifier</p>" in
  equal "localized domain rejection is attached to its field"
    (page ("<p>Validation failed</p>" ^ form "/fixture/action" other_csrf expected)) wire.body

let form_feedback () =
  let feedback issues = B.private_form_feedback layout ~issues ~return_to:target ~return_label:"Back & retry" in
  check "missing issue" true (Option.is_none (feedback []));
  check "too many issues" true (Option.is_none (feedback (List.init 4 (fun _ -> "Title", "Try again"))));
  check "bounded message" true (Option.is_none (feedback ["Title", String.make 161 'a']));
  check "single-line label" true (Option.is_none (feedback ["Title\n", "Try again"]));
  let document = Option.get (feedback ["Title <", "Try again & retry"]) in
  let wire = Option.get (R._render_browser ~profile:B.Loopback (B.private_read document)) in
  equal "escaped correction with only a declared return link"
    (page ("<h1>Request needs correction</h1><ul><li><strong>Title &lt;</strong> Try again &amp; retry</li></ul>" ^
           "<p><a href=\"/fixture/detail\">Back &amp; retry</a></p>"))
    wire.body

let connection_framing () =
  let framed connection head_only status length =
    R.frame_head ~connection ~head_only ~status ~same_origin:false ~modules:false ~connect:false
      ~cache:R.no_store ~content_type:None ~length ~extra:"" in
  let assert_frame label requested head_only status length expected =
    let head, decision = framed requested head_only status length in
    let closes = List.mem "connection: close\r" (String.split_on_char '\n' head) in
    check (label ^ " decision") true (decision = expected);
    check (label ^ " committed close header") (expected = R.Close) closes in
  assert_frame "explicit close" Close false 200 (Some 3) Close;
  assert_frame "fixed length" Reuse false 200 (Some 3) Reuse;
  assert_frame "EOF delimiter" Reuse false 200 None Close;
  assert_frame "HEAD bodyless" Reuse true 200 None Reuse;
  assert_frame "204 bodyless" Reuse false 204 None Reuse;
  assert_frame "304 bodyless" Reuse false 304 None Reuse

let () = Alcotest.run "browser output" [
  "admission", List.map (fun (name, f) -> Alcotest.test_case name `Quick f)
    ["protected actions", protected_actions; "named form", named_form; "multipart form", multipart_form; "contextual field error", contextual_field_error; "form feedback", form_feedback; "destinations", destinations; "UTF-8, lengths and controls", text_bounds;
     "canonical token bits", tokens];
  "errors", [Alcotest.test_case "ordinary errors and HEAD" `Quick emergency_contexts];
  "wire", Alcotest.test_case "connection frame decision" `Quick connection_framing ::
    List.concat_map (fun (name, profile) ->
    [Alcotest.test_case (name ^ " exact contexts") `Quick (fun () -> contexts profile);
     Alcotest.test_case (name ^ " complete response cap") `Quick (fun () -> response_limit profile)])
    ["loopback", B.Loopback; "protected", B.Protected]]
