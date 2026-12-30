open Framework_db
module H = Framework_http.Http
module V = Framework_view.View
module Url = Framework_core.Safe_url
module K = Portable_keyset
module C = Framework_crypto
module B = Framework_crypto_bootstrap
let get = Result.get_ok
let db = function Ok v -> v | Error e -> failwith (Error.message e)

type selection = Select : ('p, int * int64, string) Query.Keyset.t * 'p -> selection

let layout mode =
  let table = Query.table "wire_reports" in
  let id = Query.column table "id" Sql_type.int64 in
  let label = Sql_type.text ~max_bytes:64 () in
  let title = Query.column table "title" label in
  let rank = Query.column table "rank" Sql_type.int in
  let select scalar predicate =
    Query.Keyset.select ~params:(Sql_type.scalar scalar) (Query.field title)
      ~where:predicate ~sort:rank ~tie:(Query.Key.identity id)
      ~direction:(if mode="descending" then Descending else Ascending)
      ~size:(if mode="size" then 3 else 2) in
  match mode with
  | "jsonb" | "jsonb-filter" | "jsonb-column" | "jsonb-path" ->
      let name = if mode = "jsonb-column" then "alternative" else "metadata" in
      let column = Query.column table name (Sql_type.jsonb ()) in
      let predicate = Query.Jsonb.has_key (Query.Jsonb.required column) (Query.param Sql_type.json_key) in
      let key = get (Jsonb.key_of_string (if mode = "jsonb-filter" then "archived" else "visible")) in
      Select (select Sql_type.json_key predicate, key)
  | _ ->
      let published = Query.column table "published" Sql_type.bool in
      Select (select Sql_type.bool (Query.equal published (Query.param Sql_type.bool)), mode <> "filter")

let install runtime keydir mode f =
  let key id =
    let material = Bytes.of_string (In_channel.with_open_bin (Filename.concat keydir id) In_channel.input_all) in
    Fun.protect ~finally:(fun () -> Bytes.fill material 0 (Bytes.length material) '\000') (fun () ->
      get (B.Provisioning.encryption_key_of_master runtime K.purpose ~id:(get (C.Key_id.make id)) material)) in
  let current, previous = match mode with
    | "rotation" -> key "new", [key "old"]
    | "retired" -> key "new", []
    | _ -> key "old", [] in
  Fun.protect ~finally:(fun () -> List.iter C.Encryption.destroy_key (current::previous)) (fun () ->
    f (get (C.Encryption.keyring ~current ~previous)))

let () = Eio_main.run @@ fun env -> Eio.Switch.run @@ fun sw ->
  let requested = Sys.argv.(1) and keydir = Sys.argv.(2) in
  let navigation = String.starts_with ~prefix:"nav-" requested in
  let mode = if navigation then String.sub requested 4 (String.length requested - 4) else requested in
  get (B.with_runtime ~domain_mgr:(Eio.Stdenv.domain_mgr env) (fun runtime ->
    install runtime keydir mode (fun keys ->
      let clock = Eio_mock.Clock.make () in
      Eio_mock.Clock.set_time clock (match mode with "expired" -> 160. | "early" -> 99. | _ -> 100.);
      let service = get (K.create ~runtime ~keys ~clock
        ~dataset:(if mode="dataset" then "reports.v2" else "reports.v1") ~ttl_seconds:60) in
      let cfg = db (Postgres.Config.runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_APP_URI") ()) in
      db (Postgres.with_pool ~stdenv:(env :> Caqti_eio.stdenv) cfg (fun pool ->
        let path = get (Url.of_string (if mode="path" || mode="jsonb-path" then "/archive" else "/reports")) in
        let endpoint = get (H.public_cursor_get ~name:"reports" ~path ~reason:"Published reports") in
        let Select (layout,params) = layout mode in
        let reader = get (K.public service ~pool ~route:path ~version:(if mode="version" then 2 else 1) layout) in
        let render () cursor =
          let result =
            if navigation then
              Result.map (fun (page : _ K.window) -> page.items, page.previous, page.next)
                (K.navigate reader params ?cursor ())
            else Result.map (fun (page : _ K.page) -> page.items, None, page.next)
              (K.page reader params ?after:cursor ()) in
          match result with
          | Error K.Invalid_cursor -> H.text ~status:422 "Invalid cursor"
          | Error _ -> H.text ~status:503 "Page unavailable"
          | Ok (items,previous,next) ->
              let link label edge = Option.to_list (Option.map (fun t -> V.a (H.cursor_link endpoint t) ~label) edge) in
              let navigation = link "Previous" previous @ link "Next" next in
              H.html (V.page ~title:"Reports" [V.unordered_list ~item:(fun s -> [V.p [V.text s]]) items; V.p navigation]) in
        let routes = get (H.create [H.route endpoint render]) in
        get (Framework_http_bootstrap.run ~sw ~net:(Eio.Stdenv.net env) ~clock:(Eio.Stdenv.mono_clock env)
          ~port:0 ~on_listening:(fun p -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" p) routes);
        Ok ()));
      Ok ())))
