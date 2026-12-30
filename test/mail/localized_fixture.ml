module M = Framework_mail
module T = Framework_core.Translation

let value = Option.get
let locale name = value (T.locale name)
let en = locale "en"
let fr = locale "fr"
let ca = locale "fr-CA"
let subject = value (T.message ~key:"report.subject" (T.Integer ("count", T.End)))
let body = value (T.message ~key:"report.body" (T.Text ("name", T.End)))
let make_catalog subjects bodies =
  value (T.catalog ~fallback:en [T.entry subject subjects; T.entry body bodies])

let all_subjects = [en,"Report {count}"; fr,"Rapport {count}"; ca,"Bilan {count}"]
let parent_bodies = [en,"Hello {name}."; fr,"Bonjour {name}."]
let exact = make_catalog all_subjects ((ca,"Salut {name}.") :: parent_bodies)
let catalog = make_catalog all_subjects parent_bodies
let sparse = make_catalog [en,"Report {count}"; ca,"Bilan {count}"] parent_bodies
let from = value (M.mailbox "sender@example.test")
let to_ = [value (M.mailbox "owner@example.test")]
let date = value (M.date ~unix_seconds:1700000000L)
let name = "<private & λ>"
let compose ~catalog ~locale ~subject ~body =
  M.compose_localized ~catalog ~locale ~from ~to_ ~date ~subject ~body ()

let () =
  let catalog, requested = match Sys.argv.(1) with
    | "exact" -> exact, ca
    | "parent" -> catalog, ca
    | "common-fallback" -> sparse, ca
    | "unsupported" -> catalog, locale "de"
    | _ -> failwith "unknown fixture mode" in
  let forged = value (T.message ~key:"report.subject" (T.Integer ("count", T.End))) in
  let wide = value (T.message ~key:"report.wide" (T.Text ("prefix", T.End))) in
  let oversized = value (T.catalog ~fallback:en [
    T.entry wide [en,"X{prefix}"]; T.entry body [en,"Hello {name}."];
  ]) in
  let rejected = Mail_testing.with_capture ~capacity:1 (fun sender ->
    let try_deliver = function
      | Error M.Invalid_text -> ()
      | Ok message -> ignore (M.send sender message); failwith "invalid template composed"
      | Error _ -> failwith "unexpected composition failure" in
    try_deliver (compose ~catalog ~locale:requested ~subject:(forged,(1,())) ~body:(body,(name,())));
    try_deliver (compose ~catalog ~locale:requested ~subject:(subject,(1,())) ~body:(body,("bad\r\nBcc: x",())));
    try_deliver (compose ~catalog:oversized ~locale:en ~subject:(wide,(String.make 256 'x',())) ~body:(body,(name,())))) in
  assert (rejected = Ok ((),[]));
  let message = Result.get_ok (compose ~catalog ~locale:requested ~subject:(subject,(7,())) ~body:(body,(name,()))) in
  match Mail_testing.with_capture ~capacity:1 (fun sender -> assert (M.send sender message = Ok ())) with
  | Ok ((), [mime]) -> print_string mime
  | _ -> failwith "unexpected captured messages"
