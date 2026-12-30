module J = Framework_core.Structured_json
module Url = Framework_core.Safe_url
module Index = Map.Make (String)
module Names = Set.Make (String)

type mode = Development | Production
type error = Invalid_manifest | Missing_entry
type kind = Javascript | Stylesheet | Png
type asset = { path : string; url : Url.t; kind : kind }
type entry = asset list
type chunk = { file : asset; css : asset list; imports : string list; dynamic : string list; related : asset list; entry : bool }
type t = { chunks : chunk Index.t; files : asset Index.t }
let ( let* ) = Result.bind

let path (asset : asset) = asset.path
let url asset = asset.url
let kind asset = asset.kind
let media_type asset = match asset.kind with
  | Javascript -> "text/javascript; charset=utf-8"
  | Stylesheet -> "text/css; charset=utf-8"
  | Png -> "image/png"

let valid_key path = path <> "" && Url.is_static_path ("/" ^ path)
let extension path = match String.rindex_opt path '.' with
  | None -> ""
  | Some dot -> String.sub path dot (String.length path - dot)

let hashed path ext =
  let basename = Filename.basename path in
  let length = String.length basename - String.length ext in
  let unreserved = function 'a'..'z' | 'A'..'Z' | '0'..'9' | '_' | '-' -> true | _ -> false in
  let rec separator index =
    index <= length - 9 &&
    ((basename.[index] = '-' && String.for_all unreserved (String.sub basename (index + 1) (length - index - 1)))
     || separator (index + 1)) in
  separator (max 1 (length - 65))

let asset ~prefix ~require_hash path =
  let local = "/build/" ^ path in
  let ext = extension path in
  if not (String.starts_with ~prefix path && Url.is_static_path local &&
          (not require_hash || hashed path ext))
  then None
  else
    let kind = match ext with
      | ".js" | ".mjs" -> Some Javascript | ".css" -> Some Stylesheet | ".png" -> Some Png | _ -> None in
    Option.bind kind (fun kind ->
      Result.to_option (Url.of_string local) |> Option.map (fun url -> {path; url; kind}))

let manifest_schema mode =
  let asset = J.refine (asset ~prefix:"assets/" ~require_hash:(mode = Production))
    (J.string ~max_bytes:249 ()) in
  let css = J.refine (fun asset -> if asset.kind = Stylesheet then Some asset else None) asset in
  let list name item = J.map (Option.value ~default:[]) (J.optional name (J.list ~max_items:32 item)) in
  let key = J.refine (fun s -> if valid_key s then Some s else None) (J.string ~max_bytes:255 ()) in
  let links = J.map2 (fun imports dynamic -> imports,dynamic) (list "imports" key) (list "dynamicImports" key) in
  let outputs = J.map2 (fun css related -> css,related) (list "css" css) (list "assets" asset) in
  let info = J.map2 (fun file entry -> file,Option.value ~default:false entry)
    (J.required "file" asset) (J.optional "isEntry" J.boolean) in
  let chunk = J.map2
    (fun (file,entry) ((imports,dynamic),(css,related)) -> {file; css; imports; dynamic; related; entry})
    info (J.map2 (fun links outputs -> links,outputs) links outputs) in
  let ignore_field schema field = J.map2 (fun chunk _ -> chunk) schema field in
  let chunk = List.fold_left ignore_field chunk [
    J.map ignore (J.optional "src" key);
    J.map ignore (J.optional "name" (J.string ~max_bytes:256 ()));
    J.map ignore (J.optional "isDynamicEntry" J.boolean);
    J.map ignore (J.optional "isWorker" J.boolean);
    J.map ignore (J.optional "isWorkerEntry" J.boolean)] in
  J.dictionary ~min_items:1 ~max_items:96 (J.object_ chunk)

let add files asset = Index.add asset.path asset files

let add_static outputs paths =
  if List.compare_length_with paths 96 > 0 then Error Invalid_manifest else
  List.fold_left (fun files path ->
    let* files = files in
    match asset ~prefix:"static/" ~require_hash:false path with
    | Some asset when not (Index.mem path files) && Index.cardinal files < 96 -> Ok (add files asset)
    | Some _ | None -> Error Invalid_manifest) (Ok outputs) paths

let static paths =
  let* files = add_static Index.empty paths in
  if Index.is_empty files then Error Invalid_manifest else
  let chunks = Index.map (fun file -> {file; css=[]; imports=[]; dynamic=[]; related=[]; entry=true}) files in
  Ok {chunks; files}

let vite ~mode ?(static=[]) json =
  let* chunks = J.decode ~limits:(J.limits ~depth:3 ~nodes:4096 ~width:96 ~string_bytes:256 ())
    (manifest_schema mode) json |> Result.map_error (fun _ -> Invalid_manifest) in
  let index = Index.of_list chunks in
  let imported key = match Index.find_opt key index with
    | Some chunk -> chunk.file.kind = Javascript
    | None -> false in
  if List.exists (fun (key,chunk) ->
    not (valid_key key && List.for_all imported chunk.imports && List.for_all imported chunk.dynamic)) chunks
  then Error Invalid_manifest
  else
    let outputs = List.fold_left (fun files (_,chunk) ->
      List.fold_left add files (chunk.file :: chunk.css @ chunk.related)) Index.empty chunks in
    if Index.cardinal outputs > 96 then Error Invalid_manifest
    else Result.map (fun files -> {chunks=index; files}) (add_static outputs static)

let assets manifest = List.map snd (Index.bindings manifest.files)
let entry_assets entry = entry

let entrypoint manifest ~name =
  match Index.find_opt name manifest.chunks with
  | Some root when root.entry && root.file.kind <> Png ->
      let visited = ref Names.empty and styles = ref Names.empty and ordered = ref [] in
      let add_css asset =
        if not (Names.mem asset.path !styles) then (
          styles := Names.add asset.path !styles;
          ordered := asset :: !ordered) in
      let rec follow name =
        if not (Names.mem name !visited) then (
          visited := Names.add name !visited;
          let chunk = Index.find name manifest.chunks in
          List.iter add_css chunk.css;
          List.iter follow chunk.imports) in
      follow name;
      if root.file.kind = Stylesheet then (
        add_css root.file; Ok (List.rev !ordered))
      else Ok (List.rev (root.file :: !ordered))
  | Some _ | None -> Error Missing_entry
