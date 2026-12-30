open Framework_http
open Framework_http_internal

let failure_handler = function
  | "out-of-memory" -> fun () () -> raise Out_of_memory
  | "stack-overflow" -> fun () () -> raise Stack_overflow
  | "nested" -> fun () () ->
      let bt = Printexc.get_callstack 0 in
      let ordinary = Failure "private fixture detail", bt in
      raise (Eio.Exn.Multiple [ordinary; Eio.Exn.Multiple [ordinary; Out_of_memory, bt], bt])
  | "ordinary" -> fun () () -> failwith "private fixture detail"
  | _ -> invalid_arg "unknown fixture"

let declaration meth name path =
  let path = Result.get_ok (Framework_core.Safe_url.of_string path) in
  Result.get_ok (Declaration.protected_read ~name ~meth ~path ~policy:"fixture")

let route ?(meth = Declaration.Get) name path prepare handler =
  Http.route (Contract.bind (declaration meth name path) ~prepare) handler

let browser_route scenario =
  let module F = Browser_writer_fixture in
  let with_frame scope run =
    prerr_endline "frame";
    Fun.protect (fun () -> F.Frame.with_frame scenario scope run)
      ~finally:(fun () -> prerr_endline "close") in
  let prepare scope _ =
    prerr_endline "prepare";
    let snapshot = F.Frame.snapshot scope in
    prerr_endline "charge";
    let deliver () =
      Reply.stage_browser scope (fun reservation ->
        prerr_endline "operation";
        match snapshot with
        | Issue -> Ok (F.issue reservation (fun () ->
            Scope.check_writing scope;
            prerr_endline "render";
            Ok (F.issued ())))
        | Missing -> Error Missing
        | Unavailable -> Error Unavailable) in
    Ok ((), deliver) in
  Http.route (Contract.bind_browser (declaration Get "browser" "/") ~with_frame ~prepare)
    (fun () deliver ->
      prerr_endline "handler";
      Result.value (deliver ()) ~default:(Http.text "ordinary-selector-canary"))

let numeric_routes () =
  let url s = Result.get_ok (Framework_core.Safe_url.of_string s) in
  let public = Result.get_ok (Http.public_numeric_get ~name:"items.show" ~prefix:(url "/items")
      ~parameter:"item_id" ~reason:"Public fixture") in
  let protected = Result.get_ok (Declaration.protected_numeric_get ~name:"private.show"
      ~prefix:(url "/private") ~parameter:"id" ~policy:"fixture.owner") in
  let protected = Contract.bind_protected_numeric_browser protected
      ~with_frame:(fun _ run -> run ())
      ~prepare:(fun _ input id ->
        match Ingress.cookie_field input with
        | One "fixture=owner" when Http.Numeric_id.to_int64 id = 9L -> Ok "owner"
        | Absent | One _ | Multiple -> Error Forbidden) in
  let root = Result.get_ok (Http.public_numeric_get ~name:"root_item" ~prefix:(url "/")
      ~parameter:"id" ~reason:"Public root fixture") in
  let body endpoint prefix id =
    Http.text (prefix ^ Framework_core.Safe_url.to_string (Http.numeric_link endpoint id)) in
  let redirect name path response =
    let endpoint = Result.get_ok (Http.public_get ~name ~path:(url path) ~reason:"Redirect fixture") in
    Http.route endpoint (fun () () -> response) in
  let target = Http.numeric_link protected (Option.get (Http.Numeric_id.of_int64 9L)) in
  let redirects = List.map (fun (label, status) ->
    redirect ("go." ^ label) ("/go/" ^ label)
      (Option.get (Http.Redirect.to_local ?status target)))
      ["default",None; "moved",Some Moved_permanently; "see",Some See_other;
       "temporary",Some Temporary_redirect; "permanent",Some Permanent_redirect] in
  let invalid = List.for_all (fun path ->
    match Framework_core.Safe_url.of_string path with
    | Error _ -> true
    | Ok local -> Option.is_none (Http.Redirect.to_local local))
    ["/private?ref=other"; "/private#section"; "/a/../b"; "/a//b"; "/a%20b";
     "//elsewhere.example"; "/a\r\nb"; "/" ^ String.make 256 'a'] in
  redirect "go.invalid" "/go/invalid" (Http.text (if invalid then "refused" else "unexpected"))
  :: redirects @
  [Http.route_numeric public (fun () -> body public "public ");
   Http.route_numeric protected (body protected);
   Http.route_numeric root (fun () -> body root "root ");
   route "exact" "/items/new" (fun _ _ -> Ok ((), ())) (fun () () -> Http.text "exact");
   route ~meth:Head "head" "/items/new" (fun _ _ -> Ok ((), ())) (fun () () -> Http.text "head")]

let slug_routes () =
  let url s = Result.get_ok (Framework_core.Safe_url.of_string s) in
  let module Group = Http.Route_group in
  let group = Result.get_ok (Group.make ~name:"public" ~prefix:(url "/stories") ()) in
  let public = Result.get_ok (Group.public_slug_get group ~name:"show" ~prefix:(url "/")
      ~parameter:"story" ~reason:"Public fixture") in
  let owners = Result.get_ok (Group.make ~name:"private" ~prefix:(url "/private") ()) in
  let name,prefix = Result.get_ok (Group.target owners ~name:"show" ~path:(url "/")) in
  let protected = Result.get_ok (Declaration.protected_slug_get ~name ~prefix
      ~parameter:"story" ~policy:"fixture.owner") in
  let protected = Contract.bind_protected_slug_browser protected
      ~with_frame:(fun _ run -> run ())
      ~prepare:(fun _ input slug ->
        match Ingress.cookie_field input with
        | One "fixture=owner" when Http.Slug.to_string slug = "owned-one" -> Ok "owner"
        | Absent | One _ | Multiple -> Error Forbidden) in
  let root = Result.get_ok (Http.public_slug_get ~name:"root_story" ~prefix:(url "/")
      ~parameter:"story" ~reason:"Public root fixture") in
  let body endpoint prefix slug =
    Http.text (prefix ^ Framework_core.Safe_url.to_string (Http.slug_link endpoint slug)) in
  [Http.route_slug public (fun () -> body public "public ");
   Http.route_slug protected (body protected);
   Http.route_slug root (fun () -> body root "root ");
   route "exact" "/stories/UPPER" (fun _ _ -> Ok ((), ())) (fun () () -> Http.text "exact");
   route ~meth:Head "head" "/stories/UPPER" (fun _ _ -> Ok ((), ())) (fun () () -> Http.text "head")]

let translation_route () =
  let module T = Framework_core.Translation in
  let open Framework_view.View in
  let en = Option.get (T.locale "en") and ar = Option.get (T.locale "ar") in
  let message = Option.get (T.cardinal ~key:"notes.count" ~count:"count" T.(Text ("name", End))) in
  let catalog = Option.get (T.catalog ~fallback:en [T.cardinal_entry message [
    en, T.[One,"One note for {name}"; Other,"{count} notes for {name}"];
    ar, T.[Zero,"لا ملاحظات لـ {name}"; One,"ملاحظة واحدة لـ {name}";
           Two,"ملاحظتان لـ {name}"; Few,"{count} ملاحظات لـ {name}";
           Many,"{count} ملاحظةً لـ {name}"; Other,"{count} ملاحظة لـ {name}"];
  ]]) in
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/") in
  let declaration = Result.get_ok (Http.public_get ~name:"translation" ~path ~reason:"Arabic escaping fixture") in
  Http.route declaration (fun () () ->
    let customer = "<script>alert(1)</script> & {count}" in
    let rendered = Option.get (T.render_cardinal catalog ~locale:ar message ~count:3 (customer, ())) in
    Http.html (page ~title:"Fixture" [p [text (T.text rendered)]]))

let stock_route () =
  let module T = Framework_core.Translation in
  let en = Option.get (T.locale "en") and de = Option.get (T.locale "de") in
  let key = Option.get (T.message ~key:"stock" T.(Integer ("n", End))) in
  let catalog = Option.get (T.catalog ~fallback:en [T.entry key [en,"{n,number} items"; de,"{n,number} Artikel"]]) in
  let path = Result.get_ok (Framework_core.Safe_url.of_string "/stock") in
  let endpoint = Result.get_ok (Http.public_language_get ~name:"stock" ~path ~reason:"Localized stock count") in
  Http.route endpoint (fun () preferences ->
    Http.localized_text (Option.get (T.render_preferred catalog ~preferences key (1000, ()))))

let start clock =
  let unit _ _ = Ok ((), ()) in
  let saved = ref None in
  let holding, signal_holding = Eio.Promise.create () and release, signal_release = Eio.Promise.create () in
  let routes = match Sys.argv with
    | [|_; ("browser-missing" | "browser-unavailable" | "browser-issued" as scenario)|] ->
        let outcome : Browser_writer_fixture.Frame.scenario = match scenario with
          | "browser-issued" -> Issue | "browser-missing" -> Missing | _ -> Unavailable in
        [browser_route outcome;
         route "get" "/representation" unit (fun () () -> Http.text "healthy");
         route ~meth:Head "head" "/representation" unit (fun () () -> Http.text "head")]
    | [|_; "numeric"|] -> numeric_routes ()
    | [|_; "slug"|] -> slug_routes ()
    | [|_; "grouped"|] -> Route_group_fixture.routes ()
    | [|_; "translation"|] -> [translation_route (); stock_route ()]
    | [|_; scenario|] -> [route "error" "/" unit (failure_handler scenario)]
    | _ ->
      let fixed name path status = route name path unit (fun () () -> Http.text ~status "representation") in
      [fixed "empty" "/204" 204; fixed "reset" "/205" 205; fixed "cached" "/304" 304;
       fixed "get" "/representation" 200;
       route ~meth:Head "head" "/representation" unit (fun () () -> Http.text "HEAD body");
       route "form" "/form" (fun _ r -> match Ingress.form r with
         | Ok ["name", v] -> Ok ((), v) | _ -> Error Invalid_input) (fun () name -> Http.text name);
       route "peer" "/peer" (fun _ r -> Ok ((), Ingress.peer r)) (fun () peer ->
         match peer with `Tcp (ip, port) -> Http.text (Format.asprintf "%a:%d" Eio.Net.Ipaddr.pp ip port)
         | `Unix _ -> failwith "unexpected peer");
       route "slow" "/slow" unit (fun () () -> Eio.Time.Mono.sleep clock 0.45; Http.text "completed");
       route "large" "/large" unit (fun () () -> Http.text (String.make (12 * 1024 * 1024) 'x'));
       route "hold" "/hold" (fun s _ -> Ok (s, ())) (fun s () ->
         let reply = Reply.scope_response s (Http.text "owner response") in
         saved := Some reply; Eio.Promise.resolve signal_holding (); Eio.Promise.await release; reply);
       route "reuse" "/reuse" unit (fun () () ->
         Eio.Promise.await holding;
         Option.get !saved);
       route "release" "/release" unit (fun () () ->
         Eio.Promise.resolve signal_release (); Http.text "released")] in
  Result.get_ok (Http.create routes)

let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let clock = Eio.Stdenv.mono_clock env in
  try match Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock ~port:0 ~request_timeout:0.7
    ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) (start clock) with
  | Ok () -> ()
  | Error Production_listener_disabled -> prerr_endline "Production listener disabled"; exit 3
  | Error Invalid_environment -> prerr_endline "Invalid environment"; exit 2
  | Error Invalid_limits -> prerr_endline "Invalid limits"; exit 2
  with
  | Out_of_memory -> print_endline "supervisor received Out_of_memory"
  | Stack_overflow -> print_endline "supervisor received Stack_overflow"
