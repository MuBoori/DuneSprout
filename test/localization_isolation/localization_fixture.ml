open Framework_db
module T = Framework_core.Translation
module V = Framework_view.View
module H = Framework_http.Http
module B = Queue_bootstrap
module D = Queue_declaration
module P = Queue_producer
module W = Queue_worker
module M = Framework_migrate.Migration

let get = function Ok value -> value | Error _ -> failwith "localization fixture operation refused"
let locale value = Option.get (T.locale value)
let english = locale "en"
let message = Option.get (T.message ~key:"fixture.greeting" T.(Text ("name", End)))
let catalog = Option.get (T.catalog ~fallback:english [T.entry message [
  english, "Hello {name}";
  locale "ar", "مرحبًا {name}";
  locale "fr", "Bonjour {name}";
]])
let render locale name =
  let value = Option.get (T.render catalog ~locale message (name, ())) in
  T.language value, T.text value

let job =
  let codec = get (D.Codec.enum ~equal:(=) [`Arabic,"ar-eg"; `Fallback,"de-at"]) in
  get (D.declare ~name:"fixture.localization" ~version:1 ~codec)

let registry callback = get (B.registry [B.Declare job] [B.bind job callback])

let migrate stdenv =
  let config = get (Postgres.Config.migration ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let manifest = M.manifest [
    M20261204020000_create_queue_storage.migration;
    M20261204020001_create_work_items.migration;
  ] in
  ignore (get (Framework_migrate.Migrator.up ~stdenv config manifest))

let using stdenv f =
  let config = get (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_LOCALIZATION_URI") ()) in
  get (Postgres.with_pool ~stdenv config (fun pool -> Ok (f pool)))

let submit stdenv =
  using stdenv @@ fun pool ->
  let producer = get (P.bind ~pool (registry (fun _ _ -> B.Reject)) job Work_item_repository.adapter) in
  List.iter (fun (number,payload) ->
    let operation_id = Printf.sprintf "%032x" number in
    match P.submit producer ~operation_id payload ~delay_ms:0L with
    | P.Committed {phase=Queue_lifecycle.Waiting; receipt_present=false} -> ()
    | _ -> failwith "localization fixture job did not commit") [1,`Arabic; 2,`Fallback]

let serve env stdenv =
  let open Eio in
  let clock = Stdenv.mono_clock env in
  using stdenv @@ fun pool ->
  Switch.run @@ fun sw ->
  let remaining = ref 4 in
  let all_entered, release = Promise.create () in
  let meet () =
    decr remaining;
    if !remaining = 0 then Promise.resolve release ();
    Time.Timeout.run_exn (Time.Timeout.seconds clock 8.) (fun () -> Promise.await all_entered) in
  let render_across_wait requested payload =
    let before = render requested payload in
    meet ();
    let after = render requested payload in
    if before <> after then failwith "localization changed while the handler was suspended";
    after in
  let route path requested =
    let url = get (Framework_core.Safe_url.of_string path) in
    let declaration = get (H.public_get ~name:("fixture." ^ requested) ~path:url
      ~reason:"Owned localization test") in
    H.route declaration (fun () () ->
      let requested = locale requested in
      let language, body = render_across_wait requested "<request>" in
      H.html (V.page ~title:"Localization" [V.p [V.text (language ^ ":" ^ body)]])) in
  let app = get (H.create [route "/fr" "fr-ca"; route "/fallback" "es-mx"]) in
  let handler context payload =
    let requested = match payload with `Arabic -> "ar-eg" | `Fallback -> "de-at" in
    let selected, body = render_across_wait (locale requested) "<job>" in
    if B.record_receipt context then (
      Printf.printf "JOB %s %s:%s\n%!" requested selected body;
      B.Done)
    else B.Retry in
  let worker = get (W.create ~pool (registry handler) [W.Register (job, Demo_work_effect.prepare)]) in
  let work () =
    match get (W.claim_one worker ~name:(D.name job) ~version:1) with
    | W.Acquired lease ->
        (match get (W.perform lease) with
         | W.Handled B.Done ->
             if get (W.settle lease `Succeeded) <> W.Current then failwith "job lost settlement"
         | _ -> failwith "localization handler did not complete")
    | _ -> failwith "localization job was unavailable" in
  let on_listening port =
    Printf.printf "READY %d\n%!" port;
    Fiber.fork ~sw (fun () ->
      Fiber.both work work;
      print_endline "SETTLED") in
  ignore (get (Framework_http_bootstrap.run ~sw ~net:(Stdenv.net env) ~clock ~port:0
    ~request_timeout:10. ~on_listening app))

let () = Eio_main.run @@ fun env ->
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then failwith "owned localization fixture only";
  let stdenv = (env :> Caqti_eio.stdenv) in
  match Array.to_list Sys.argv with
  | [_;"migrate"] -> migrate stdenv
  | [_;"submit"] -> submit stdenv
  | [_;"serve"] -> serve env stdenv
  | _ -> exit 2
