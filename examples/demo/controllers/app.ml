open Framework_http
open Framework_core
open Framework_view

let ( let* ) = Result.bind
let home_page ~title ~description =
  Http.html View.(layout ~title ~header:[h1 [text title]] [p [text description]])

let home_copy =
  let open Translation in
  let ( let* ) = Option.bind in
  let* en = locale "en" in
  let* es = locale "es" in
  let* ar = locale "ar" in
  let* ar_eg = locale "ar-EG" in
  let arabic_forms = [
    Zero, "لا مبادئ."; One, "مبدأ واحد."; Two, "مبدآن.";
    Few, "{count,number} مبادئ: مدخلات محددة النوع، ووصول صريح، وEio.";
    Many, "{count,number} مبدأً."; Other, "{count,number} مبدأ.";
  ] in
  let* title = message ~key:"home.title" End in
  let* description = message ~key:"home.description" (Text ("runtime", End)) in
  let* principles = cardinal ~key:"home.principles" ~count:"count" End in
  let* catalog = catalog ~fallback:en [
    entry title [en, "OCaml framework"; es, "Framework OCaml"; ar, "إطار عمل OCaml"];
    entry description [
      en, "Typed inputs, explicit access, and {runtime}.";
      es, "Entradas tipadas, acceso explícito y {runtime}.";
    ];
    cardinal_entry principles [
      en, [One, "{count} principle."; Other, "{count} principles."];
      ar, arabic_forms; ar_eg, arabic_forms;
    ];
  ] in
  let explicit requested =
    let* locale = locale requested in
    let* title = render catalog ~locale title () in
    let* description =
      if language title = "ar" then render_cardinal catalog ~locale principles ~count:3 ()
      else render catalog ~locale description ("Eio", ()) in
    Some (text title, text description) in
  let preferred preferences = render_preferred catalog ~preferences title () in
  Some (explicit, preferred)

let routes ?(locale="en") () =
  let* explicit,preferred = Option.to_result ~none:Http.Invalid_declaration home_copy in
  let* title,description = Option.to_result ~none:Http.Invalid_declaration (explicit locale) in
  let declare name path reason handler =
    let* path = Result.map_error (fun _ -> Http.Invalid_declaration) (Safe_url.of_string path) in
    let* endpoint = Http.public_get ~name ~path ~reason in
    Ok (Http.route endpoint handler) in
  let* home = declare "home" "/" "Framework demonstration" (fun () () ->
    home_page ~title ~description) in
  let* health = declare "health" "/health" "Explicit liveness endpoint" (fun () () -> Http.text "ok") in
  let url raw = Result.map_error (fun _ -> Http.Invalid_declaration) (Safe_url.of_string raw) in
  let* prefix = url "/localized" in
  let* root = url "/" in
  let* group = Http.Route_group.make ~name:"localized" ~prefix () in
  let* endpoint = Http.Route_group.public_language_get group ~name:"title" ~path:root
    ~reason:"Localized framework title" in
  let localized = Http.route endpoint (fun () preferences ->
    match preferred preferences with
    | Some text -> Http.localized_text text
    | None -> Http.text ~status:500 "Internal server error") in
  Ok [home; health; localized]

let select_account_reply () (ticket : Http.response) = ticket
