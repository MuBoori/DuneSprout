type 'a fragment = { elt : 'a Tyxml.Html.elt; rich_part : bool }
type inline = Html_types.phrasing fragment
type block = [ `P | `H1 | `Div | `Ul ] fragment
type document = { html : Html_types.html Tyxml.Html.elt; allows_modules : bool; rich : bool }

let elements parts = List.map (fun part -> part.elt) parts
let rich_parts (parts : _ fragment list) = List.exists (fun part -> part.rich_part) parts
let wrapped parts elt : _ fragment = {elt; rich_part=rich_parts parts}

let text value : inline = {elt=Tyxml.Html.txt value; rich_part=false}
let a url ~label : inline =
  let elt = Tyxml.Html.a ~a:[Tyxml.Html.a_href (Framework_core.Safe_url.to_string url)] [Tyxml.Html.txt label] in
  {elt; rich_part=false}
let p values : block = wrapped values (Tyxml.Html.p (elements values))
let h1 values : block = wrapped values (Tyxml.Html.h1 (elements values))
let div values : block = wrapped values (Tyxml.Html.div (elements values))
let unordered_list ~item values : block =
  let items = List.map item values in
  let elt = Tyxml.Html.ul (List.map (fun item -> Tyxml.Html.li (elements item)) items) in
  {elt; rich_part=List.exists rich_parts items}

let document ~title:page_title ?assets ~rich values =
  let entry = Option.fold ~none:[] ~some:Asset_manifest.entry_assets assets in
  let modules = List.exists (fun asset -> Asset_manifest.kind asset = Asset_manifest.Javascript) entry in
  let tags = List.filter_map (fun asset ->
    let url = Framework_core.Safe_url.to_string (Asset_manifest.url asset) in
    Tyxml.Html.(match Asset_manifest.kind asset with
      | Stylesheet -> Some (link ~rel:[`Stylesheet] ~href:url ())
      | Javascript -> Some (script ~a:[a_script_type `Module; a_src url] (txt ""))
      | Png -> None)) entry in
  let html = Tyxml.Html.(html
    (head (title (txt page_title)) (meta ~a:[a_charset "utf-8"] () :: tags))
    (body values)) in
  {html; allows_modules=modules; rich}

let page ~title ?assets values = document ~title ?assets ~rich:(rich_parts values) (elements values)

let layout ~title ?assets ?(header = []) ?(footer = []) content =
  let tail = match footer with [] -> [] | blocks -> [Tyxml.Html.footer (elements blocks)] in
  let regions = Tyxml.Html.main (elements content) :: tail in
  let regions = match header with [] -> regions | blocks -> Tyxml.Html.header (elements blocks) :: regions in
  document ~title ?assets ~rich:(List.exists rich_parts [header; content; footer]) regions

let render document = Format.asprintf "%a" (Tyxml.Html.pp ()) document.html
let allows_modules document = document.allows_modules
let contains_rich_text document = document.rich

let render_bounded ~max_bytes document =
  if max_bytes < 0 then invalid_arg "negative HTML output limit";
  let output = Buffer.create (min max_bytes 4096) in
  let exception Output_limit in
  let append source offset length =
    if length > max_bytes - Buffer.length output then raise Output_limit;
    Buffer.add_substring output source offset length in
  let encode value =
    (* A source chunk cannot shrink under this encoder. Bound even a single
       non-rich sibling value before allocating its escaped form. *)
    if String.length value > max_bytes then raise Output_limit;
    Xml_print.encode_unsafe_char value in
  let formatter = Format.make_formatter append (fun () -> ()) in
  try
    Tyxml.Html.pp ~encode () formatter document.html;
    Format.pp_print_flush formatter ();
    Some (Buffer.contents output)
  with Output_limit -> None

module Rich_text = struct
  module V1 = struct
    type t = Html_types.phrasing Tyxml.Html.elt list
    type error = Byte_limit | Node_limit | Depth_limit | Invalid_markup | Unsafe_link

    let max_input_bytes = 4096
    let max_depth = 8
    let max_nodes = 128
    let entities = ["&amp;", '&'; "&lt;", '<'; "&gt;", '>'; "&quot;", '"'; "&apos;", '\'']

    let sanitize source =
      let length = String.length source in
      if length > max_input_bytes then Error Byte_limit
      else if not (String.is_valid_utf_8 source && String.for_all
        (fun c -> (c >= ' ' && c <> '\127') || c = '\n' || c = '\t') source)
      then Error Invalid_markup
      else
        let exception Rejected of error in
        let reject error = raise (Rejected error) in
        let position = ref 0 and nodes = ref 0 in
        let take token =
          let size = String.length token in
          if size <= length - !position && String.sub source !position size = token
          then (position := !position + size; true) else false in
        let text () =
          let value = Buffer.create 32 in
          while !position < length && source.[!position] <> '<' do
            let c = source.[!position] in
            if c = '&' then (
              match List.find_opt (fun (entity, _) -> take entity) entities with
              | Some (_, decoded) -> Buffer.add_char value decoded
              | None -> reject Invalid_markup)
            else (incr position; Buffer.add_char value c)
          done;
          Tyxml.Html.txt (Buffer.contents value) in
        let href () =
          let stop = match String.index_from_opt source !position '"' with
            | Some stop -> stop | None -> reject Invalid_markup in
          let value = String.sub source !position (stop - !position) in
          position := stop + 1;
          if not (take ">") then reject Invalid_markup;
          if not (Framework_core.Safe_url.is_static_path value) then reject Unsafe_link;
          match Framework_core.Safe_url.of_string value with
          | Ok url -> url
          | Error _ -> reject Unsafe_link in
        let rec sequence ~inside_link ~depth closing acc : t =
          if depth > max_depth then reject Depth_limit;
          let closed = Option.fold ~none:false ~some:take closing in
          if closed then List.rev acc
          else if !position = length then (
            match closing with None -> List.rev acc | Some _ -> reject Invalid_markup)
          else (
            incr nodes;
            if !nodes > max_nodes then reject Node_limit;
            let children stop = sequence ~inside_link ~depth:(depth + 1) (Some stop) [] in
            let node : Html_types.phrasing Tyxml.Html.elt =
              if source.[!position] <> '<' then text ()
              else if take "<em>" then Tyxml.Html.em (children "</em>")
              else if take "<strong>" then Tyxml.Html.strong (children "</strong>")
              else if take "<code>" then Tyxml.Html.code (children "</code>")
              else if take "<br>" then Tyxml.Html.br ()
              else if not inside_link && take "<a href=\"" then (
                let target = href () in
                let label = sequence ~inside_link:true ~depth:(depth + 1) (Some "</a>") [] in
                Tyxml.Html.a ~a:[Tyxml.Html.a_href (Framework_core.Safe_url.to_string target)]
                  [Tyxml.Html.span label])
              else reject Invalid_markup in
            sequence ~inside_link ~depth closing (node :: acc))
        in
        try Ok (sequence ~inside_link:false ~depth:0 None []) with Rejected error -> Error error

    let inline rich : inline = {elt=Tyxml.Html.span rich; rich_part=true}
  end
end

module Form = struct
  type control = { name : string; label : string; value : string; error : string option }
  type field = Text of control | Textarea of control | Hidden of { name : string; value : string }
  type checkbox = Checkbox of control * bool
  type file = File of { policy : Framework_core.Multipart.policy; label : string; error : string option }
  type t = { submit : string; fields : field list; checkboxes : checkbox list; file : file option }

  let valid_name name =
    String.length name > 0 && String.length name <= 32 && name <> "_token" &&
    String.for_all (function 'a'..'z' | '_' -> true | _ -> false) name

  let valid_text ~max_bytes ~multiline value =
    String.length value <= max_bytes && String.is_valid_utf_8 value &&
    String.for_all (fun c -> (c >= ' ' && c <> '\127') ||
      (multiline && (c = '\n' || c = '\t'))) value

  let valid_label value = value <> "" && valid_text ~max_bytes:160 ~multiline:false value

  let visible wrap ~multiline ~name ~label ?(value = "") ?error () =
    if valid_name name && valid_label label && Option.fold ~none:true ~some:valid_label error &&
       valid_text ~max_bytes:4096 ~multiline value
    then Some (wrap {name; label; value; error}) else None

  let text = visible ~multiline:false (fun control -> Text control)
  let textarea = visible ~multiline:true (fun control -> Textarea control)

  let hidden ~name ~value =
    if valid_name name && valid_text ~max_bytes:64 ~multiline:false value
    then Some (Hidden {name; value}) else None

  let name = function Text c | Textarea c -> c.name | Hidden c -> c.name

  let checkbox ~name ~label ?(checked=false) ?error () =
    visible ~multiline:false (fun control -> Checkbox (control, checked))
      ~name ~label ~value:"1" ?error ()

  let make_with_checkboxes ~submit ~checkboxes fields =
    if valid_label submit && List.compare_length_with fields 16 <= 0 &&
       List.compare_length_with checkboxes (16 - List.length fields) <= 0 then
      let names = List.map name fields @ List.map (fun (Checkbox (control, _)) -> control.name) checkboxes in
      if List.length (List.sort_uniq String.compare names) = List.length names
      then Some {submit; fields; checkboxes; file=None} else None
    else None

  let make ~submit fields = make_with_checkboxes ~submit ~checkboxes:[] fields
  let multipart ~policy ~label ?error ~submit () =
    if valid_label label && valid_label submit && Option.fold ~none:true ~some:valid_label error
    then Some {submit; fields=[]; checkboxes=[]; file=Some (File {policy;label;error})}
    else None

  let file form = form.file
  let checkboxes form = form.checkboxes

  let fields form = form.fields
  let submit form = form.submit
  let has_errors form = List.exists (function
    | Text control | Textarea control -> Option.is_some control.error
    | Hidden _ -> false) form.fields ||
    List.exists (fun (Checkbox (control, _)) -> Option.is_some control.error) form.checkboxes ||
    Option.exists (fun (File control) -> Option.is_some control.error) form.file
end
