module H = Framework_http.Http
module View = Framework_view.View
module Rich = View.Rich_text.V1

let response ?(padding = "") source () () =
  match Rich.sanitize source with
  | Error Byte_limit -> H.text ~status:413 "Rich text input too large"
  | Error _ -> H.text ~status:422 "Invalid rich text"
  | Ok rich ->
      let doc = View.(layout ~title:"Rich text fixture"
        ~header:[h1 [text "Preview"]] [p [Rich.inline rich]; p [text padding]]) in
      H.html doc

let route name target handler =
  let path = Result.get_ok (Framework_core.Safe_url.of_string target) in
  let endpoint = Result.get_ok (H.public_get ~name ~path ~reason:"Owned rich text fixture") in
  H.route endpoint handler

let () =
  let sample = {|A &amp; B <strong>bold</strong> <em>emphasis</em><br><code>&lt;img&gt;</code> <a href="/docs"><strong>Guide</strong></a>|} in
  let within_size = if Array.length Sys.argv = 2 then int_of_string Sys.argv.(1) else 260_000 in
  let within = String.make within_size 'x' in
  let amplified = String.make 60_000 '&' in
  let registry = Result.get_ok (H.create [
    route "rich.preview" "/" (response sample);
    route "rich.docs" "/docs" (fun () () -> H.text "Safe destination");
    route "rich.attribute" "/unsafe-attribute" (response {|<strong onclick="blocked-marker">payload</strong>|});
    route "rich.url" "/unsafe-url" (response {|<a href="javascript:blocked-marker">payload</a>|});
    route "rich.malformed" "/malformed" (response "<em>not closed");
    route "rich.input_limit" "/input-limit" (response (String.make 4097 'x'));
    route "rich.within_limit" "/within-limit" (response ~padding:within "<em>ok</em>");
    route "rich.output_limit" "/output-limit" (response ~padding:amplified "<em>not delivered</em>");
    route "rich.large_plain" "/large-plain" (fun () () ->
      H.html View.(page ~title:"Ordinary fixture" [p [text (String.make 270_000 'x')]]));
  ]) in
  Eio_main.run @@ fun env ->
  Eio.Switch.run @@ fun sw ->
  match Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env)
    ~port:0 ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) registry with
  | Ok () -> ()
  | Error _ -> exit 2
