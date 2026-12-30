type code = Invalid | Ineligible | Conflict
type issue = { field : string; code : code; path : Structured_json.segment list }

let code_name = function
  | Invalid -> "invalid"
  | Ineligible -> "ineligible"
  | Conflict -> "conflict"

type ('input_error, 'failure) error =
  | Invalid_input of 'input_error
  | Invalid_domain of issue
  | Check_failed of 'failure

type 'failure rejected = Rejected of issue | Failed of 'failure

type ('context, 'input, 'output, 'failure) t = {
  count : int;
  paths : string list list;
  check : context:'context -> 'input -> ('output, 'failure rejected) result;
}

let valid_field field =
  let lower = function 'a'..'z' -> true | _ -> false in
  field <> "" && String.length field <= 64 && lower field.[0] &&
  String.for_all (function '0'..'9' | '_' -> true | c -> lower c) field

let on_json_path ~path ~code run =
  if path = [] || List.compare_length_with path 16 > 0 || not (List.for_all valid_field path)
  then invalid_arg "invalid domain check path";
  let issue = {
    field=List.hd (List.rev path);
    code;
    path=List.map (fun field -> Structured_json.Field field) path;
  } in
  let check ~context input = match run ~context input with
    | Ok (Some output) -> Ok output
    | Ok None -> Error (Rejected issue)
    | Error failure -> Error (Failed failure) in
  {count=1; paths=[path]; check}

let on_field ~field ~code run = on_json_path ~path:[field] ~code run

let then_ first second =
  let count = first.count + second.count in
  if count > 256 then invalid_arg "too many domain checks";
  {count; paths=first.paths @ second.paths;
   check=(fun ~context input ->
      Result.bind (first.check ~context input) (second.check ~context))}

let bind_schema ~declares ~decode checks =
  if not (List.for_all declares checks.paths) then invalid_arg "undeclared domain check field";
  fun ~context wire ->
    match decode wire with
    | Error error -> Error (Invalid_input error)
    | Ok input -> match checks.check ~context input with
      | Ok output -> Ok output
      | Error (Rejected issue) -> Error (Invalid_domain issue)
      | Error (Failed failure) -> Error (Check_failed failure)

let for_form schema checks =
  let declares = function [field] -> Validation.declares_field schema field | _ -> false in
  bind_schema ~declares ~decode:(Validation.decode schema) checks

let for_json ?limits fields checks =
  bind_schema ~declares:(Structured_json.declares_path fields)
    ~decode:(Structured_json.decode ?limits (Structured_json.object_ fields)) checks

let for_json_array ?limits ?min_items ?distinct ~max_items fields checks =
  let item = Structured_json.object_ fields in
  let schema = match distinct with
    | None -> Structured_json.list ?min_items ~max_items item
    | Some compare -> Structured_json.distinct_list ?min_items ~max_items ~key:Fun.id ~compare item in
  if max_items * checks.count > 256 then invalid_arg "too many batch domain checks";
  let check ~context rows =
    let rec items index accepted = function
      | [] -> Ok (List.rev accepted)
      | row :: rest ->
          match checks.check ~context row with
          | Ok value -> items (index + 1) (value :: accepted) rest
          | Error (Rejected issue) ->
              Error (Rejected {issue with path=Structured_json.Index index :: issue.path})
          | Error (Failed error) -> Error (Failed error) in
    items 0 [] rows in
  bind_schema ~declares:(Structured_json.declares_path fields)
    ~decode:(Structured_json.decode ?limits schema) {checks with check}
