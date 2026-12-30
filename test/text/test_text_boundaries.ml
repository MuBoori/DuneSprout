module Text = Framework_text

let get = function Ok value -> value | Error _ -> Alcotest.fail "unexpected text refusal"

let limits = get (Text.limits ~max_bytes:64 ~max_scalars:32)
let text value = get (Text.of_string limits value)
let nfkc value = Text.to_string (get (Text.normalize NFKC (text value)))

let local_path () =
  let original = "\u{ff0f}\u{ff0f}example.test" in
  Alcotest.(check string) "compatibility introduces slash" "//example.test" (nfkc original);
  Alcotest.(check bool) "checked path still rejects a different origin" true
    (Result.is_error (Framework_core.Safe_url.of_string (nfkc original)));
  Alcotest.(check bool) "checked path admits an ordinary local value" true
    (Result.is_ok (Framework_core.Safe_url.of_string "/notes"))

let sql () =
  let compat_spelling = "\u{ff41}\u{ff0f}\u{ff42}" in
  Alcotest.(check string) "compatibility introduces separator" "a/b" (nfkc compat_spelling);
  let rejects value =
    match Framework_db.Query.table value with
    | exception Invalid_argument _ -> true
    | _ -> false in
  Alcotest.(check bool) "checked identifier rejects original spelling" true (rejects compat_spelling);
  Alcotest.(check bool) "checked identifier rejects separator" true (rejects (nfkc compat_spelling));
  Alcotest.(check bool) "checked identifier accepts the ordinary control" false (rejects "ab");
  let scalar = Framework_db.Sql_type.text ~max_bytes:16 () in
  Alcotest.(check bool) "normalized SQL text still rejects NUL" false
    (Framework_db.Sql_type.Adapter.accepts scalar (nfkc "\u{ff21}\000"));
  Alcotest.(check bool) "SQL text accepts valid bytes within its bound" true
    (Framework_db.Sql_type.Adapter.accepts scalar (nfkc "\u{ff21}"))

let passwords () =
  let password_bytes = "\xff\000raw" in
  Alcotest.(check bool) "password policy accepts its original bytes" true
    (Result.is_ok (Framework_crypto.Password.input password_bytes));
  Alcotest.(check bool) "display text requires valid UTF-8" true
    (Result.is_error (Text.of_string limits password_bytes))

let () =
  Alcotest.run "existing policies with optional display text" [
    "boundaries", [
      Alcotest.test_case "local paths" `Quick local_path;
      Alcotest.test_case "SQL identifiers and text" `Quick sql;
      Alcotest.test_case "password bytes" `Quick passwords;
    ];
  ]
