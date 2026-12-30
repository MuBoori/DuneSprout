open Account_page

let () =
  List.iter (fun value -> assert (positive value = None))
    ["0"; "-1"; "+1"; "01"; "1_0"; "0x10"; "9223372036854775808"];
  assert (positive "12" = Some 12L);
  assert (label "  café　" = Some "café");
  assert (label " مرحبا & <> " = Some "مرحبا & <>");
  let full = String.make 64 'a' in
  assert (label full = Some full);
  List.iter (fun value -> assert (label value = None))
    [""; " 　"; "\ttext"; "text\n"; "a\000b"; "a\127"; "a\u{85}";
     "a\u{2028}b"; "a\u{2029}"; "\255"; full ^ " "]
