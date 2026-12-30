module M = Framework_mail
module V = Framework_view.View
module T = Mail_testing

let get = function Ok value -> value | Error _ -> failwith "mail assertion setup"
let mailbox value = Option.get (M.mailbox value)
let date = Option.get (M.date ~unix_seconds:1700000000L)
let link = get (Framework_core.Safe_url.of_string "/notes/7?signature=abc&expires=9")
(* A long UTF-8 subject folds into several encoded words. *)
let subject = "Résumé ready: " ^ String.concat " " (List.init 6 (fun i -> Printf.sprintf "élément-%d" i))

let compose ?html ?(attachments=[]) text =
  get (M.compose ~from:(mailbox "no-reply@example.test")
    ~to_:[mailbox "first@Example.TEST"; mailbox "Second.Person@example.test"]
    ~date ~subject:(Option.get (M.subject subject)) ~text ?html ~attachments ())

let capture message =
  match get (T.with_capture ~capacity:1 (fun sender -> assert (M.send sender message = Ok ()))) with
  | (), [captured] -> captured
  | _ -> failwith "mail capture count"

let plain = capture (compose "Visit https://user:secret@example.test/reset?token=abc#top today.\n")
let rich = capture (compose ~html:(M.html ~title:"Notes" [V.p [V.a link ~label:"Open"]])
    ~attachments:[Option.get (M.attachment ~name:"notes.txt" ~kind:M.Plain_text
                    "https://example.test/attached\n")]
    "See http://example.test\n")

let () =
  List.iter (fun message ->
    assert (T.expect_subject message subject = Ok ());
    assert (T.expect_subject message "Résumé ready" = Error T.Subject_mismatch);
    assert (T.expect_recipient message "first@example.test" = Ok ());
    assert (T.expect_recipient message "first@EXAMPLE.test" = Ok ());
    assert (T.expect_recipient message "Second.Person@example.test" = Ok ());
    assert (T.expect_recipient message "second.person@example.test" = Error T.Recipient_mismatch);
    assert (T.expect_recipient message "no-reply@example.test" = Error T.Recipient_mismatch);
    assert (T.expect_recipient message "not a mailbox" = Error T.Recipient_mismatch);
    assert (T.expect_link_path message "/missing" = Error T.Link_mismatch))
    [plain; rich];
  assert (T.expect_link_path plain "/reset" = Ok ());
  assert (T.expect_link_path plain "/reset?token=abc" = Error T.Link_mismatch);
  assert (T.expect_link_path plain "reset" = Error T.Link_mismatch);
  assert (T.expect_link_path rich "/notes/7" = Ok ());
  assert (T.expect_link_path rich "/" = Ok ());
  (* Attachment bodies are not message links. *)
  assert (T.expect_link_path rich "/attached" = Error T.Link_mismatch);
  (* Non-framework or damaged input is Malformed. *)
  let truncated = String.sub rich 0 (String.length rich / 2) in
  let unclosed = String.sub rich 0 (String.length rich - String.length "--fw-mixed-v1--\r\n") in
  let damaged = String.concat "=?UTF-8?X?" (String.split_on_char '?' plain |> function
    | first :: rest -> [first; String.concat "?" rest] | [] -> []) in
  List.iter (fun message ->
    assert (T.expect_subject message subject = Error T.Malformed);
    assert (T.expect_recipient message "first@example.test" = Error T.Malformed);
    assert (T.expect_link_path message "/reset" = Error T.Malformed))
    [""; "no headers"; "Subject: x\r\n"; "Subject x\r\n\r\nbody"; truncated; unclosed;
     "To: a@example.test\r\nTo: b@example.test\r\nSubject: =?UTF-8?B?eA==?=\r\n" ^
     "Content-Type: text/plain\r\nContent-Transfer-Encoding: base64\r\n\r\neA==\r\n"];
  assert (T.expect_subject damaged subject = Error T.Malformed);
  (* An entity-heavy href is unescaped in linear time and space. *)
  let entities = try int_of_string (Sys.getenv "MAIL_HREF_ENTITIES") with Not_found -> 40_000 in
  let html = "<a href=\"/deep?" ^ String.concat "&amp;" (List.init entities (fun _ -> "a=1")) ^
             "\">x</a>" in
  let heavy = "Content-Type: text/html; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n" ^
              Base64.encode_string html ^ "\r\n" in
  let before = Gc.allocated_bytes () and started = Unix.gettimeofday () in
  assert (T.expect_link_path heavy "/deep" = Ok ());
  assert (T.expect_link_path heavy "/deep?a=1" = Error T.Link_mismatch);
  let allocated = Gc.allocated_bytes () -. before and elapsed = Unix.gettimeofday () -. started in
  if allocated > 256. *. float_of_int (String.length html) || elapsed > 5. then
    failwith (Printf.sprintf "href unescape not linear: %.0f bytes, %.2f s for %d entities"
                allocated elapsed entities);
  print_endline "Mail assertions parsed framework MIME and returned fixed categories."
