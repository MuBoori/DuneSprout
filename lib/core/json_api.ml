type scalar = Null | Bool of bool | Int of int64 | String of string
type linkage = Unrequested | Absent | Present of string
type 'a related = Not_loaded | Loaded_none | Loaded of 'a
type 'a to_many = Many_unrequested | Many of 'a list
type error = Invalid_declaration | Invalid_fieldset | Invalid_value | Output_limit
type links = (string * Safe_url.t) list
type 'a relationship_links = 'a -> links
type 'a projection =
  | Attribute : ('a -> scalar) -> 'a projection
  | Relationship : string * 'a relationship_links * ('a -> linkage) -> 'a projection
  | Relationship_to_many : string * 'a relationship_links * ('a -> string to_many) -> 'a projection
  | Include_to_one : 'b resource * 'a relationship_links * ('a -> 'b related) -> 'a projection
  | Include_to_many : 'b resource * 'a relationship_links * ('a -> 'b to_many) -> 'a projection
and 'a member = string * 'a projection
and 'a prepared = {
  attributes : (string * ('a -> scalar)) list;
  relationships : (string * string * 'a projection) list;
}
and 'a resource = {
  brand : unit ref;
  type_ : string;
  id : 'a -> string;
  self : 'a -> Safe_url.t option;
  members : 'a member list;
  prepared : 'a prepared;
  prefix : string;
  paths : (string * (string * string) list) list;
  fieldsets : (string * string list) list;
}
type 'a fieldset = { resource : 'a resource; selected : 'a member list; prepared : 'a prepared }
type 'a includes = { owner : 'a resource; names : string list; paths : string list list; targets : (string * string list) list }
type 'a query = { query_resource : 'a resource; fields : 'a fieldset option; include_ : 'a includes option }
type query_contract = { primary_type : string; fields_by_type : (string * string list) list; include_names : string list }
type included_state = {
  mutable requested : string list list;
  mutable extend : (string list list -> unit) option;
}
type included = Included : 'a resource * string * 'a * included_state -> included
type packed_resource = Resource : 'a resource -> packed_resource
type document = string

let body document = document
let attribute name project = name, Attribute project
let no_link _ = None
let relation_links ~self ~related record =
  let own = self record in
  let target = related record in
  List.filter_map (fun (name, link) -> Option.map (fun value -> name,value) link)
    ["self",own; "related",target]
let relationship name ~type_ ?(self=no_link) ?(related=no_link) project =
  name, Relationship (type_, relation_links ~self ~related, project)
let relationship_to_many name ~type_ ?(self=no_link) ?(related=no_link) project =
  name, Relationship_to_many (type_, relation_links ~self ~related, project)
let include_to_one name resource ?(self=no_link) ?(related=no_link) project =
  name, Include_to_one (resource, relation_links ~self ~related, project)
let include_to_many name resource ?(self=no_link) ?(related=no_link) project =
  name, Include_to_many (resource, relation_links ~self ~related, project)

let valid_name name =
  let length = String.length name in
  let letter = function 'a'..'z' -> true | _ -> false in
  let digit = function '0'..'9' -> true | _ -> false in
  length > 0 && length <= 64 && letter name.[0] &&
  (letter name.[length - 1] || digit name.[length - 1]) &&
  String.for_all (function '-' | '_' -> true | c -> letter c || digit c) name

let unique names = List.length names = List.length (List.sort_uniq String.compare names)

let target = function
  | Include_to_one (resource, _, _) -> Some (Resource resource)
  | Include_to_many (resource, _, _) -> Some (Resource resource)
  | _ -> None

let fields members = List.sort String.compare (List.map fst members)

(* Names are encoded only after declaration validation. No projector runs here. *)
let prepare members =
  List.fold_right (fun (name, projection) plan ->
    let key = "\"" ^ name ^ "\":" in
    match projection with
    | Attribute project -> {plan with attributes=(key, project) :: plan.attributes}
    | _ -> {plan with relationships=(name, key, projection) :: plan.relationships})
    members {attributes=[]; relationships=[]}

let resource ~type_ ~id ?(self=no_link) ?(nested_includes=[]) members =
  let exception Invalid in
  try
    if not (valid_name type_) || List.compare_length_with members 32 > 0 ||
       List.compare_length_with nested_includes 32 > 0 ||
       not (List.for_all (fun (name, _) -> valid_name name && name <> "id" && name <> "type") members &&
            List.for_all (fun path -> String.length path <= 194) nested_includes &&
            unique (List.map fst members) && unique nested_includes)
    then raise Invalid;
    let brand = ref () in
    let declarations = Hashtbl.create 8 in
    Hashtbl.add declarations type_ (brand, fields members);
    let admit (Resource resource) =
      if resource.type_ = type_ then raise Invalid;
      match Hashtbl.find_opt declarations resource.type_ with
      | Some (other, _) when other != resource.brand -> raise Invalid
      | Some _ -> ()
      | None -> Hashtbl.add declarations resource.type_ (resource.brand, fields resource.members) in
    let direct = List.filter_map (fun (name, projection) ->
      match projection with
      | Attribute _ -> None
      | Relationship (type_, _, _) | Relationship_to_many (type_, _, _) ->
          if not (valid_name type_) then raise Invalid;
          None
      | projection ->
          Option.map (fun resource -> admit resource; name, [type_, name]) (target projection)) members in
    if List.length direct + List.length nested_includes > 32 then raise Invalid;
    let rec resolve : type record. string list -> string -> record member list ->
        string list -> (string * string) list = fun seen type_ members -> function
      | [] -> []
      | name :: rest ->
          match Option.bind (List.assoc_opt name members) target with
          | None -> raise Invalid
          | Some (Resource resource as packed) ->
              if List.mem resource.type_ seen then raise Invalid;
              admit packed;
              (type_, name) :: resolve (resource.type_ :: seen) resource.type_ resource.members rest in
    let nested = List.map (fun path ->
      let names = String.split_on_char '.' path in
      match names with
      | [_; _] | [_; _; _] -> path, resolve [type_] type_ members names
      | _ -> raise Invalid) nested_includes in
    let fieldsets = Hashtbl.fold (fun type_ (_, fields) acc -> (type_, fields) :: acc) declarations []
      |> List.sort (fun (a, _) (b, _) -> String.compare a b) in
    let paths = List.sort (fun (a, _) (b, _) -> String.compare a b) (direct @ nested) in
    Ok {brand; type_; id; self; members; prepared=prepare members;
      prefix="{\"type\":\"" ^ type_ ^ "\",\"id\":"; paths; fieldsets}
  with Invalid -> Error Invalid_declaration

let valid_selection declared names =
  List.compare_length_with names 32 <= 0 && List.for_all (fun name -> List.mem name declared) names && unique names

let fieldset resource names =
  if not (valid_selection (List.map fst resource.members) names) then Error Invalid_fieldset
  else
    let selected = List.filter (fun (name, _) -> List.mem name names) resource.members in
    Ok {resource; selected; prepared=prepare selected}

let includes (owner : 'a resource) names =
  if not (valid_selection (List.map fst owner.paths) names) then Error Invalid_fieldset
  else Ok {owner; names; paths=List.map (String.split_on_char '.') names; targets=[]}

let query_max_bytes = 4096
let link_max_bytes = 2048
let query_contract resource =
  {primary_type=resource.type_; fields_by_type=resource.fieldsets; include_names=List.map fst resource.paths}

let linkage_selected fieldsets include_ =
  List.for_all (fun name ->
    List.for_all (fun (type_, field) ->
      match List.assoc_opt type_ fieldsets with None -> true | Some selected -> List.mem field selected)
      (List.assoc name include_.owner.paths))
    include_.names

let query_include_names query = Option.fold ~none:[] ~some:(fun include_ -> include_.names) query.include_

let decode_query ?paging resource =
  let contract = query_contract resource in
  let exception Invalid in
  let hex = function
    | '0'..'9' as c -> Char.code c - Char.code '0'
    | 'a'..'f' as c -> 10 + Char.code c - Char.code 'a'
    | 'A'..'F' as c -> 10 + Char.code c - Char.code 'A'
    | _ -> raise Invalid in
  let decode text =
    let length = String.length text in
    let decoded = Buffer.create length in
    let rec read index =
      if index < length then
        match text.[index] with
        | '%' when index + 2 < length ->
            Buffer.add_char decoded (Char.chr (16 * hex text.[index + 1] + hex text.[index + 2]));
            read (index + 3)
        | '%' -> raise Invalid
        | c -> Buffer.add_char decoded c; read (index + 1) in
    read 0; Buffer.contents decoded in
  let get = function Ok value -> value | Error _ -> raise Invalid in
  let positive_decimal maximum value =
    let digit = function '0'..'9' -> true | _ -> false in
    if value = "" || value.[0] = '0' || not (String.for_all digit value) then raise Invalid;
    match int_of_string_opt value with
    | Some number when number >= 1 && number <= maximum -> Some number
    | _ -> raise Invalid in
  fun raw -> try
    match raw with
    | None -> Ok ({query_resource=resource; fields=None; include_=None}, [], None, None)
    | Some raw ->
        if raw = "" || String.length raw > query_max_bytes then raise Invalid;
        let parameters = String.split_on_char '&' raw in
        let maximum_parameters = 1 + List.length contract.fields_by_type +
          (if Option.is_some paging then 2 else 0) in
        if List.compare_length_with parameters maximum_parameters > 0 then raise Invalid;
        let parse (fieldsets, include_, page, size) parameter =
          let key, value = match String.index_opt parameter '=' with
            | None -> raise Invalid
            | Some i -> decode (String.sub parameter 0 i),
                decode (String.sub parameter (i + 1) (String.length parameter - i - 1)) in
          let names () = if value = "" then [] else String.split_on_char ',' value in
          if key = "page[number]" && Option.is_none page then
            let maximum_page, _ = match paging with Some bounds -> bounds | None -> raise Invalid in
            fieldsets, include_, positive_decimal maximum_page value, size
          else if key = "page[size]" && Option.is_none size then
            let _, maximum_size = match paging with Some bounds -> bounds | None -> raise Invalid in
            fieldsets, include_, page, positive_decimal maximum_size value
          else if key = "include" && Option.is_none include_ then
            fieldsets, Some (get (includes resource (names ()))), page, size
          else if String.starts_with ~prefix:"fields[" key && String.ends_with ~suffix:"]" key then (
            let type_ = String.sub key 7 (String.length key - 8) in
            let names = names () in
            match List.assoc_opt type_ contract.fields_by_type with
            | Some allowed when not (List.mem_assoc type_ fieldsets) && valid_selection allowed names ->
                (type_, names) :: fieldsets, include_, page, size
            | _ -> raise Invalid)
          else raise Invalid in
        let fieldsets, include_, page, size = List.fold_left parse ([], None, None, None) parameters in
        let fields = List.assoc_opt resource.type_ fieldsets |> Option.map (fun names -> get (fieldset resource names)) in
        let include_ = Option.map (fun include_ ->
          if not (linkage_selected fieldsets include_) then raise Invalid;
          {include_ with targets=fieldsets}) include_ in
        Ok ({query_resource=resource; fields; include_}, fieldsets, page, size)
  with Invalid -> Error Invalid_fieldset

let query resource =
  let decode = decode_query resource in
  fun raw -> Result.map (fun (query, _, _, _) -> query) (decode raw)

module Paged = struct
  type bounds = { maximum_page : int; maximum_size : int; default_size : int }
  type 'record admission = {
    path : Safe_url.t;
    bounds : bounds;
    decode : string option ->
      ('record query * (string * string list) list * int option * int option, error) result;
  }

  type 'record t = {
    declaration : 'record admission;
    query : 'record query;
    selection_suffix : string;
    page : int;
    per_page : int;
  }

  let max_url_bytes = link_max_bytes

  let make ~path ~default_per_page ~max_per_page resource =
    if not (Safe_url.is_static_path (Safe_url.to_string path))
       || max_per_page < 1 || max_per_page > 100
       || default_per_page < 1 || default_per_page > max_per_page
    then Error Invalid_declaration
    else
      let bounds = {maximum_page=10_000;maximum_size=max_per_page;default_size=default_per_page} in
      let decode = decode_query ~paging:(bounds.maximum_page, bounds.maximum_size) resource in
      Ok {path; bounds; decode}

  let bounds admission = admission.bounds
  let selection request = request.query
  let page request = request.page
  let per_page request = request.per_page

  let render_link declaration ~page ~per_page ~selection_suffix =
    if page < 1 || page > declaration.bounds.maximum_page ||
       per_page < 1 || per_page > declaration.bounds.maximum_size then Error Invalid_fieldset
    else
      let query = Printf.sprintf "page%%5Bnumber%%5D=%d&page%%5Bsize%%5D=%d%s"
        page per_page selection_suffix in
      let target = Safe_url.to_string declaration.path ^ "?" ^ query in
      if String.length query > query_max_bytes || String.length target > max_url_bytes then
        Error Invalid_fieldset
      else Result.map_error (fun _ -> Invalid_fieldset) (Safe_url.of_string target)

  let initial_link declaration ~page ~per_page =
    render_link declaration ~page ~per_page ~selection_suffix:""

  let link request ~page =
    render_link request.declaration ~page ~per_page:request.per_page ~selection_suffix:request.selection_suffix

  let admit declaration raw =
    Result.bind (declaration.decode raw) (fun (query, fieldsets, page, per_page) ->
      let fields = List.sort (fun (a, _) (b, _) -> String.compare a b) fieldsets
        |> List.map (fun (type_, names) -> "&fields%5B" ^ type_ ^ "%5D=" ^ String.concat "%2C" names) in
      let includes = Option.fold ~none:""
        ~some:(fun include_ -> "&include=" ^ String.concat "%2C" include_.names) query.include_ in
      let request = {declaration; query; selection_suffix=String.concat "" fields ^ includes;
        page=Option.value ~default:1 page; per_page=Option.value ~default:declaration.bounds.default_size per_page} in
      (* Check the longest canonical URL before allowing the handler to load data. *)
      Result.map (fun _ -> request) (link request ~page:declaration.bounds.maximum_page))
end

let links ?self ?first ?last ?prev ?next () =
  List.filter_map (fun (name, link) -> Option.map (fun link -> name, link) link)
    ["self", self; "first", first; "last", last; "prev", prev; "next", next]

exception Encoding_error of error

let check_string ~limit value =
  if String.length value > limit || not (String.is_valid_utf_8 value)
  then raise (Encoding_error Invalid_value)

(* Private to this module's .mli. Every append checks remaining capacity before
   extending the request-local buffer; no mutable storage escapes. *)
module Writer = struct
  type t = { buffer : Buffer.t; maximum : int; digits : bytes }
  let create maximum size_hint = {buffer=Buffer.create (min maximum (max 1024 (min 8192 size_hint))); maximum; digits=Bytes.create 20}
  let reserve writer length =
    if length > writer.maximum - Buffer.length writer.buffer then
      raise (Encoding_error Output_limit)
  let write writer value =
    reserve writer (String.length value);
    Buffer.add_string writer.buffer value
  let char writer value =
    reserve writer 1;
    Buffer.add_char writer.buffer value
  let substring writer value offset length =
    reserve writer length;
    Buffer.add_substring writer.buffer value offset length
  (* Match the legacy Jsonm spelling: newline has a short escape, other
     controls use uppercase hex, including tab, backspace and carriage return. *)
  let escapes = Array.init 32 (fun code ->
    if code = 10 then "\\n" else Printf.sprintf "\\u%04X" code)
  external native_scan : string -> int -> int = "framework_json_first_escape" [@@noalloc]
  let rec scalar_scan value length index =
    if index = length then index else
    match value.[index] with
    | '"' | '\\' | '\000'..'\031' -> index
    | _ -> scalar_scan value length (index + 1)
  let scan value length index =
    if length - index >= 16 then native_scan value index
    else scalar_scan value length index
  let rec escaped writer value length start stop =
    substring writer value start (stop - start);
    if stop < length then (
      (match value.[stop] with
       | '"' -> write writer "\\\""
       | '\\' -> write writer "\\\\"
       | c -> write writer escapes.(Char.code c));
      let start = stop + 1 in
      escaped writer value length start (scan value length start))
  let quoted writer value =
    let length = String.length value in
    let stop = if length >= 16 then native_scan value 0 else scalar_scan value length 0 in
    if stop = length then (
      (* [value] has already passed its bounded UTF-8/identifier validation. *)
      reserve writer (length + 2);
      Buffer.add_char writer.buffer '"';
      Buffer.add_string writer.buffer value;
      Buffer.add_char writer.buffer '"'
    ) else (
      char writer '"';
      escaped writer value length 0 stop;
      char writer '"'
    )
  let minimum_int = Int64.of_int min_int
  let maximum_int = Int64.of_int max_int
  let rec digits storage index value =
    Bytes.set storage index (Char.chr (48 - (value mod 10)));
    let rest = value / 10 in
    if rest = 0 then index else digits storage (index - 1) rest
  let integer writer number =
    if number < minimum_int || number > maximum_int then write writer (Int64.to_string number)
    else (
      let number = Int64.to_int number in
      let negative = number < 0 in
      let first = digits writer.digits 19 (if negative then number else -number) in
      let first = if negative then (Bytes.set writer.digits (first - 1) '-'; first - 1) else first in
      reserve writer (20 - first);
      Buffer.add_subbytes writer.buffer writer.digits first (20 - first)
    )
  let contents writer = Buffer.contents writer.buffer
end

let encode ~size_hint ~max_bytes data document_links =
  if max_bytes < 1 || max_bytes > 262144 then invalid_arg "invalid JSON:API output bound";
  let writer = Writer.create max_bytes size_hint in
  let write = Writer.write writer in
  let quoted = Writer.quoted writer in
  let quoted_literal value =
    Writer.char writer '"'; write value; Writer.char writer '"' in
  (* Keys below are static fragments or prepared, validated member names. *)
  let field_name = write in
  let field name emit = field_name name; emit () in
  let separated emit = function
    | [] -> ()
    | first :: rest -> emit first; List.iter (fun item -> write ","; emit item) rest in
  let object_ fields =
    write "{"; separated (fun (name, emit) -> field name emit) fields; write "}" in
  let string ~limit value () = check_string ~limit value; quoted value in
  let url value = string ~limit:link_max_bytes (Safe_url.to_string value) in
  let link_key = function
    | "self" -> "\"self\":" | "first" -> "\"first\":" | "last" -> "\"last\":"
    | "prev" -> "\"prev\":" | "next" -> "\"next\":" | "related" -> "\"related\":"
    | _ -> assert false in
  let link_value links () = object_ (List.map (fun (name, value) -> link_key name, url value) links) in
  let valid_id value =
    if value = "" || String.length value > 128 ||
       String.exists (fun c -> Char.code c < 32 || Char.code c = 127) value
    then raise (Encoding_error Invalid_value);
    check_string ~limit:128 value in
  let id value () = valid_id value; quoted value in
  let scalar value = match value with
    | Null -> write "null"
    | Bool b -> write (string_of_bool b)
    | Int n -> Writer.integer writer n
    | String value -> string ~limit:4096 value () in
  let include_ = match data with `One (_, _, include_, _) | `Collection (_, _, include_, _) -> include_ in
  let nested = Option.fold ~none:false ~some:(fun include_ -> List.exists (fun name -> String.contains name '.') include_.names) include_ in
  let tracking = match include_ with
    | None -> None
    | Some _ -> Some (Queue.create (), Hashtbl.create 16, ref 0) in
  let register target value identifier paths =
    let pending, seen, work = match tracking with
      | Some tracking -> tracking
      | None -> assert false in
    if nested then (
      incr work;
      if !work > 4096 then raise (Encoding_error Output_limit)
    );
    let key = target.type_, identifier in
    match Hashtbl.find_opt seen key with
    | Some (brand, state) when brand == target.brand ->
        if nested then (
          (* A later parent may reach this identity through a longer path.
             Extend the first record's linkage without projecting it again. *)
          let fresh = List.filter (fun path -> not (List.mem path state.requested)) paths in
          state.requested <- fresh @ state.requested;
          if fresh <> [] then Option.iter (fun extend -> extend fresh) state.extend
        )
    | Some _ -> raise (Encoding_error Invalid_value)
    | None ->
        if Hashtbl.length seen >= 100 then raise (Encoding_error Output_limit);
        let state = {requested=paths; extend=None} in
        Hashtbl.add seen key (target.brand, state);
        Queue.add (Included (target, identifier, value, state)) pending in
  let identifier_value target target_id =
    object_ ["\"type\":", (fun () -> quoted_literal target); "\"id\":", id target_id] in
  let relationship_value record links emit = Some (fun () ->
    let relation_links = match links record with
      | [] -> [] | links -> ["\"links\":", link_value links] in
    object_ (relation_links @ ["\"data\":", emit])) in
  let to_one_value record target links = function
    | Unrequested -> None
    | Absent -> relationship_value record links (fun () -> write "null")
    | Present target_id -> relationship_value record links (fun () -> identifier_value target target_id) in
  let to_many_value record target links identifiers =
    relationship_value record links (fun () ->
      write "["; separated (identifier_value target) identifiers; write "]") in
  let identify_many project related =
    if List.compare_length_with related 100 > 0 then raise (Encoding_error Output_limit);
    let identifiers = List.map project related in
    List.iter valid_id identifiers;
    if not (unique identifiers) then raise (Encoding_error Invalid_value);
    identifiers in
  let render resource {attributes; relationships} requested ?state identifier record =
    let relationships = match relationships with
      | [] -> []
      | relationships ->
        let edges = ref [] in
        let request name paths = List.filter_map (function
          | head :: rest when head = name -> Some rest
          | _ -> None) paths in
        let link name visit =
          let paths = request name requested in
          if paths <> [] then visit paths;
          if nested && Option.is_some state then edges := (name, visit) :: !edges in
        let relationships = List.fold_right (fun (name, key, projection) rels ->
          let add = function None -> rels | Some emit -> (key, emit) :: rels in
          match projection with
          | Attribute _ -> assert false
          | Relationship (target, links, project) ->
              add (to_one_value record target links (project record))
          | Relationship_to_many (target, links, project) ->
              (match project record with
               | Many_unrequested -> rels
               | Many values -> add (to_many_value record target links (identify_many Fun.id values)))
          | Include_to_one (target, links, project) ->
              let linkage = match project record with
                | Not_loaded -> Unrequested
                | Loaded_none -> Absent
                | Loaded value ->
                    let identifier = target.id value in
                    valid_id identifier;
                    link name (register target value identifier);
                    Present identifier in
              add (to_one_value record target.type_ links linkage)
          | Include_to_many (target, links, project) ->
              (match project record with
               | Many_unrequested -> rels
               | Many values ->
                   let identifiers = identify_many target.id values in
                   link name (fun paths ->
                     List.iter2 (fun value identifier -> register target value identifier paths) values identifiers);
                   add (to_many_value record target.type_ links identifiers))) relationships [] in
        Option.iter (fun state ->
          if nested then state.extend <- Some (fun paths ->
            List.iter (fun (name, visit) ->
              let paths = request name paths in
              if paths <> [] then visit paths) !edges)) state;
        relationships in
    (* Relationship preparation and self projection precede object output.
       Attribute projectors run only when their field starts emitting. *)
    let own_link = resource.self record in
    write resource.prefix;
    (* Primary IDs and queued included IDs were validated before [render]. *)
    quoted identifier;
    if attributes <> [] then (
      write ",\"attributes\":{";
      separated (fun (name, project) -> field_name name; scalar (project record)) attributes;
      write "}"
    );
    if relationships <> [] then (
      write ",\"relationships\":"; object_ relationships
    );
    Option.iter (fun link ->
      write ","; field "\"links\":" (link_value ["self", link])) own_link;
    write "}" in
  let with_resource resource fields include_ f =
    let selected, prepared = match fields with
      | None -> resource.members, resource.prepared
      | Some fields when fields.resource.brand == resource.brand -> fields.selected, fields.prepared
      | Some _ -> raise (Encoding_error Invalid_fieldset) in
    let requested = match include_ with
      | None -> []
      | Some include_ when include_.owner.brand == resource.brand &&
                           linkage_selected [resource.type_, List.map fst selected] include_ -> include_.paths
      | Some _ -> raise (Encoding_error Invalid_fieldset) in
    let primary_seen = Hashtbl.create 8 in
    f (fun record ->
      let identifier = resource.id record in
      valid_id identifier;
      if Hashtbl.mem primary_seen identifier then raise (Encoding_error Invalid_value);
      Hashtbl.add primary_seen identifier ();
      render resource prepared requested identifier record) in
  try
    let emit () = match data with
      | `One (resource, fields, include_, record) -> with_resource resource fields include_ (fun render -> render record)
      | `Collection (resource, fields, include_, records) ->
          if List.compare_length_with records 100 > 0 then raise (Encoding_error Output_limit);
          with_resource resource fields include_ (fun render ->
            write "["; separated render records; write "]") in
    let emit_included include_ () =
      let pending = match tracking with Some (pending, _, _) -> pending | None -> assert false in
      let resource (Included (target, identifier, record, state)) =
        let prepared = match List.assoc_opt target.type_ include_.targets with
          | None -> target.prepared
          | Some names -> prepare (List.filter (fun (name, _) -> List.mem name names) target.members) in
        render target prepared state.requested ~state identifier record in
      write "[";
      if not (Queue.is_empty pending) then resource (Queue.take pending);
      while not (Queue.is_empty pending) do
        write ",";
        resource (Queue.take pending)
      done;
      write "]" in
    write "{\"data\":"; emit ();
    Option.iter (fun include_ -> write ",\"included\":"; emit_included include_ ()) include_;
    if document_links <> [] then (write ",\"links\":"; link_value document_links ());
    write "}";
    Ok (Writer.contents writer)
  with Encoding_error error -> Error error

let one_with_size_hint ~size_hint ?(max_bytes=262144) ?fields ?include_ resource record =
  encode ~size_hint ~max_bytes (`One (resource, fields, include_, record)) []

let collection_with_size_hint ~size_hint ?(max_bytes=262144) ?fields ?include_ ?(links=[]) resource records =
  encode ~size_hint ~max_bytes (`Collection (resource, fields, include_, records)) links

let one ?max_bytes ?fields ?include_ resource record =
  one_with_size_hint ~size_hint:1024 ?max_bytes ?fields ?include_ resource record

let collection ?max_bytes ?fields ?include_ ?links resource records =
  collection_with_size_hint ~size_hint:1024 ?max_bytes ?fields ?include_ ?links resource records

let query_one_with_size_hint ~size_hint ?max_bytes query record =
  one_with_size_hint ~size_hint ?max_bytes ?fields:query.fields ?include_:query.include_ query.query_resource record

let query_collection_with_size_hint ~size_hint ?max_bytes ?links query records =
  collection_with_size_hint ~size_hint ?max_bytes ?fields:query.fields ?include_:query.include_ ?links query.query_resource records

let query_one ?max_bytes query record =
  one ?max_bytes ?fields:query.fields ?include_:query.include_ query.query_resource record

let query_collection ?max_bytes ?links query records =
  collection ?max_bytes ?fields:query.fields ?include_:query.include_ ?links query.query_resource records
