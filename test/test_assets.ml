module A = Framework_view.Asset_manifest

let check = Alcotest.(check bool)
let base =
  {|{"src/main.js":{"file":"assets/main-A-b_384d.js","isEntry":true,"css":["assets/main-abcd1234.css"],"imports":["_shared.js"],"dynamicImports":["src/later.js"]},"_shared.js":{"file":"assets/shared-xyYz0789.js","css":["assets/shared-S445_001.css","assets/main-abcd1234.css"]},"src/later.js":{"file":"assets/later-Xxx12233.js","isDynamicEntry":true,"assets":["assets/logo-aaaa1234.png"]}}|}

let production () =
  let manifest = Result.get_ok (A.vite ~mode:A.Production ~static:["static/plain.css"] base) in
  let entry = Result.get_ok (A.entrypoint manifest ~name:"src/main.js") in
  let url asset = Framework_core.Safe_url.to_string (A.url asset) in
  Alcotest.(check (list string)) "entry and transitive stylesheets"
    ["/build/assets/main-abcd1234.css"; "/build/assets/shared-S445_001.css"; "/build/assets/main-A-b_384d.js"]
    (List.map url (A.entry_assets entry));
  check "static, lazy and shared dependencies present" true (List.length (A.assets manifest) = 7);
  check "nonentry cannot become a tag" true (A.entrypoint manifest ~name:"_shared.js" = Error A.Missing_entry);
  check "absent source key reported" true (A.entrypoint manifest ~name:"missing.js" = Error A.Missing_entry)

let invalid () =
  let parse mode file =
    let json = Printf.sprintf {|{"src/main.js":{"file":"%s","isEntry":true}}|} file in
    A.vite ~mode json in
  check "plain named development output" true (Result.is_ok (parse A.Development "assets/main.js"));
  check "production requires a hash suffix" true (Result.is_error (parse A.Production "assets/main.js"));
  List.iter (fun file -> check file true (Result.is_error (parse A.Development file)))
    ["//other.test/evil.js"; "assets/../../escape.js"; "assets/a%2f.js"; "assets/evil.js?query";
     "assets/evil.js#part"; "assets/unsupported.svg"; "dist/evil.js"; "assets//a.js"];
  List.iter (fun json -> check "reject malformed manifest" true (Result.is_error (A.vite ~mode:A.Development json)))
    ["[]"; "{}";
     {|{"src/main.js":{"file":"assets/main.js"},"src/main.js":{"file":"assets/other.js"}}|}; {|{"src/main.js":{"file":"assets/main.js","file":"assets/other.js"}}|};
     {|{"src/main.js":{"file":"assets/main.js","imports":["not-there"]}}|};
     {|{"src/main.js":{"file":"assets/main.js","css":["assets/no.js"]}}|};
     {|{"src/main.js":{"file":"assets/main.js","isEntry":"true"}}|}];
  check "static traversal" true
    (Result.is_error (A.vite ~mode:A.Production ~static:["static/../assets/a.js"] base))

let () = Alcotest.run "asset manifest" ["manifest", [
  Alcotest.test_case "production Vite graph and verified URLs" `Quick production;
  Alcotest.test_case "invalid or out-of-scope asset declarations" `Quick invalid]]
