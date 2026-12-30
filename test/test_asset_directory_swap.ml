module Path = Eio.Path
module Resource = Eio.Resource
open Path

let rec before_open swap (resource : [`Close | `Dir] Resource.t) : [`Close | `Dir] Resource.t =
  let Resource.T (value, bindings) = resource in
  let module Directory = (val Resource.get bindings Eio.Fs.Pi.Dir) in
  let module Wrapped = struct
    include Directory
    let open_subtree value ~sw path =
      swap path;
      before_open swap (Directory.open_subtree value ~sw path)
  end in
  Resource.T (value, Resource.handler [Resource.H (Eio.Fs.Pi.Dir, (module Wrapped))])

let () = Eio_main.run @@ fun env ->
  let root = Eio.Stdenv.fs env / Sys.argv.(1) in
  let nested = root / "assets" / "nested" in
  let shadow = root / "assets" / "shadow" in
  List.iter (Path.mkdir ~perm:0o700) [root / ".vite"; root / "assets"; nested; shadow];
  let save path data = Path.save ~create:(`Exclusive 0o600) path data in
  save (root / ".vite" / "manifest.json")
    {|{"src/main.js":{"file":"assets/nested/main.js","isEntry":true}}|};
  save (nested / "main.js") "original";
  save (shadow / "main.js") "replacement";
  let swapped = ref false in
  let swap path =
    if path = "nested" && not !swapped then (
      Path.rename nested (root / "assets" / "original");
      Path.symlink ~link_to:"shadow" nested;
      swapped := true) in
  Path.with_subtree root (fun (resource, path) ->
    let observed = before_open swap resource, path in
    match Framework_http_bootstrap.Assets.load ~root:observed ~mode:Framework_view.Asset_manifest.Development () with
    | Error Invalid_artifact when !swapped -> ()
    | Ok _ | Error _ -> failwith "asset preparation accepted or missed the directory replacement");
  Path.with_subtree (root / "assets") (fun assets ->
    Path.with_subtree (assets / "nested") (fun opened ->
      if Path.load (opened / "main.js") <> "replacement" then
        failwith "Eio did not follow the still-confined replacement symlink"));
  print_endline "Pinned asset read refused a substituted intermediate directory on real Eio."
