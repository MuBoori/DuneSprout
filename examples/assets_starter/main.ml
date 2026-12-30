module A = Framework_view.Asset_manifest
module Bootstrap = Framework_http_bootstrap

let fail message = prerr_endline message; exit 2
let checked message = function Ok value -> value | Error _ -> fail message

let () =
  let root, mode = match Array.to_list Sys.argv with
    | [_; root; "development"] -> root, Some A.Development
    | [_; root; "production"] -> root, Some A.Production
    | [_; root; "static"] -> root, None
    | _ -> fail "Usage: assets-starter ASSET_DIR development|production|static" in
  Eio_main.run @@ fun env ->
  let listener = checked "Local listener unavailable"
    (Bootstrap.validate ~clock:(Eio.Stdenv.mono_clock env) ~port:0 ()) in
  let root = Eio.Path.(Eio.Stdenv.fs env / root) in
  let plain = "static/plain.css" in
  let setup, name = match mode with
    | Some mode -> Bootstrap.Assets.load ~root ~mode ~static:[plain] (), "src/main.js"
    | None -> Bootstrap.Assets.load_static ~root [plain], plain in
  let assets = match setup with
    | Ok assets -> assets
    | Error Missing_manifest -> fail "Missing asset manifest"
    | Error Invalid_manifest -> fail "Invalid asset manifest"
    | Error Stale_manifest -> fail "Stale asset manifest"
    | Error Missing_asset -> fail "Missing static asset"
    | Error Invalid_artifact -> fail "Invalid asset artifact"
    | Error Bundle_too_large -> fail "Asset bundle too large" in
  let entry = checked "Missing frontend entry"
    (A.entrypoint (Bootstrap.Assets.manifest assets) ~name) in
  let registry = checked "Invalid asset route registry"
    (Starter_routes.make ~entry ~static_routes:(Bootstrap.Assets.routes assets)) in
  Eio.Switch.run @@ fun sw ->
  checked "Local listener unavailable" (Bootstrap.run_validated ~sw ~net:(Eio.Stdenv.net env)
    ~on_listening:(fun port -> Printf.printf "LISTENING 127.0.0.1:%d\n%!" port) listener registry)
