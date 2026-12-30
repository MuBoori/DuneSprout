module J = Framework_core.Json_api

type t = {name:string; type_name:string; fields:string list; filename:string}
let name plan = plan.name
let type_name plan = plan.type_name
let field_names plan = plan.fields
let path plan = "app/resources/" ^ plan.filename

let letter = function 'a'..'z' -> true | _ -> false
let digit = function '0'..'9' -> true | _ -> false
let identifier ~limit value =
  let length = String.length value in
  length > 0 && length <= limit && letter value.[0] &&
  String.for_all (fun c -> letter c || digit c || c = '_') value

let plan ~name ~resource_type ~fields =
  if not (identifier ~limit:48 name) || List.compare_length_with fields 32 > 0 ||
     not (List.for_all (identifier ~limit:64) fields) then Error ()
  else
    let members = List.map (fun field -> J.attribute field (fun () -> J.Null)) fields in
    match J.resource ~type_:resource_type ~id:(fun () -> "unused") members with
    | Error _ -> Error ()
    | Ok _ -> Ok {name; type_name=resource_type; fields; filename=name ^ "_resource.ml"}

let next_actions = [
  "Review the resource type, identity projection and explicitly exposed text attributes.";
  "Register the reviewed source and supply accessors for a separately authorized public projection.";
  "Bind a reviewed route explicitly and verify its selected fields and serialized response.";
]

let source plan =
  let getter name = "field_" ^ name in
  let declarations = String.concat "" (List.map (fun name ->
    Printf.sprintf "  val %s : t -> string\n" (getter name)) plan.fields) in
  let members = match plan.fields with
    | [] -> "[]"
    | fields -> "[\n" ^ String.concat "" (List.map (fun name ->
        Printf.sprintf "      J.attribute %S (fun record -> J.String (Projection.%s record));\n"
          name (getter name)) fields) ^ "    ]" in
  Printf.sprintf {|(* Review these public fields and supply an independently authorized projection.
   This declaration does not create a route or read application data. *)
module Make (Projection : sig
  type t
  val id : t -> string
%send) = struct
  module J = Framework_core.Json_api
  let resource =
    J.resource ~type_:%S ~id:Projection.id %s
end
|} declarations plan.type_name members

let write ~cwd plan =
  Workspace_file.write ~cwd ~parent:"app" ~directory:"resources" ~filename:plan.filename (source plan)
