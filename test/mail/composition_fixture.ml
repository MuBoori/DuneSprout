module M = Framework_mail
module V = Framework_view.View
let ok = Result.get_ok
let value = Option.get
let mailbox name = value (M.mailbox name)
let content = "Ligne une\nLigne deux λ"
let subject = String.concat " " (List.init 12 (fun _ -> "Résumé λ"))
let from = mailbox "sender@example.test"
let to_ = [mailbox "Owner@EXAMPLE.TEST"; mailbox "other@example.test"]
let at = value (M.date ~unix_seconds:1700000000L)
let attachment = value (M.attachment ~name:"evidence.bin" ~kind:M.Binary "binary\000\255")

let message = ok (M.compose ~from ~to_ ~date:at ~subject:(value (M.subject subject))
  ~reply_to:(mailbox "reply@example.test") ~text:content
  ~html:(M.html ~title:"Rapport" [V.p [V.text "<safe & λ>"]]) ~attachments:[attachment] ())

let () =
  assert (Option.is_some (M.mailbox "owner.+tag@example.test"));
  assert (Option.is_some (M.mailbox "owner._tag@example.test"));
  List.iter (fun input -> assert (M.mailbox input = None))
    ["-oi@example.test"; "sales..work@example.test"; "fake@site"; "x@y.test\r\nBcc: hidden@example.test"; "pipe|x@example.test"];
  assert (M.subject "Topic\nBcc: extra@example.test" = None);
  assert (M.attachment ~name:"../x" ~kind:M.Binary "x" = None);
  assert (M.attachment ~name:"a\"b" ~kind:M.Binary "x" = None);
  assert (M.attachment ~name:"a.bin" ~kind:M.Binary (String.make 131073 'x') = None);
  assert (M.attachment ~name:"a.bin" ~kind:M.Binary (String.make 131072 'x') <> None);
  assert (M.attachment ~name:"a.txt" ~kind:M.Plain_text "\255" = None);
  let compose ~to_ ~text = M.compose ~from ~to_ ~date:at ~subject:(value (M.subject "Valid text")) ~text () in
  assert (compose ~to_:[] ~text:"x" = Error M.Invalid_recipients);
  assert (compose ~to_:[mailbox "same@EXAMPLE.TEST";mailbox "same@example.test"] ~text:"x" = Error M.Invalid_recipients);
  assert (compose ~to_ ~text:(String.make 65537 'x') = Error M.Invalid_text);
  assert (Result.is_ok (compose ~to_ ~text:(String.make 65536 'x')));
  let sender, recorded = ok (Mail_testing.with_capture ~capacity:1 (fun sender ->
    assert (M.send sender message = Ok ());
    assert (M.send sender message = Error M.Full);
    sender)) in
  assert (M.send sender message = Error M.Closed);
  let escaped = ref None in
  (match Mail_testing.with_capture ~capacity:1 (fun sender -> escaped := Some sender; raise Exit) with
   | exception Exit -> ()
   | _ -> failwith "capture exception changed");
  assert (M.send (value !escaped) message = Error M.Closed);
  assert (Mail_testing.with_capture ~capacity:9 ignore = Error `Invalid_capacity);
  match recorded with [mime] -> print_string mime | _ -> failwith "wrong captured messages"
