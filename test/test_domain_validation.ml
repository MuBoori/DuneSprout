module D = Framework_core.Domain_validation
module Form = Framework_core.Validation
module Json = Framework_core.Structured_json

type input = { topic : string; quantity : int }
type check_failure = Read_unavailable
type context = { lookup : string -> (int option, check_failure) result; capacity_checked : unit -> unit }

module Reservation : sig
  type t
  val reserve : input -> t
  val quantity : t -> int
end = struct
  type t = Reservation of input
  let reserve input = Reservation input
  let quantity (Reservation input) = input.quantity
end

let input topic quantity = {topic; quantity}
let unicode = Form.utf8_string ~min_scalars:1 ~max_scalars:2 ~max_bytes:6 ()
let quantities = Form.integer ~min:1 ~max:9
let form = Form.map2 input (Form.required "topic" unicode) (Form.required "quantity" quantities)
let form = Form.refine_field ~field:"quantity" ~message:"quantity incompatible with topic"
  (fun data -> if data.topic = "λ" && data.quantity = 9 then None else Some data) form
let json = Json.map2 (fun topic quantity -> input topic (Int64.to_int quantity))
  (Json.required "topic" (Json.utf8_string ~min_scalars:1 ~max_scalars:2 ~max_bytes:6 ()))
  (Json.required "quantity" (Json.int64 ~min:1L ~max:9L))
let json = Json.refine_field ~field:"quantity"
  (fun data -> if data.topic = "λ" && data.quantity = 9 then None else Some data) json

let topic = D.on_field ~field:"topic" ~code:D.Ineligible (fun ~context requested ->
  Result.map (Option.map (fun available -> requested,available)) (context.lookup requested.topic))
let capacity = D.on_field ~field:"quantity" ~code:D.Conflict (fun ~context (requested,available) ->
  context.capacity_checked ();
  Ok (if requested.quantity <= available then Some (Reservation.reserve requested) else None))
let checks = D.then_ topic capacity
let validate_form = D.for_form form checks
let validate_json = D.for_json ~limits:(Json.limits ~bytes:128 ()) json checks

let invalid_declaration fn = match fn () with
  | exception Invalid_argument _ -> ()
  | _ -> failwith "invalid domain declaration accepted"

let issue field code = function
  | Error (D.Invalid_domain error) when error.field = field && error.code = code -> error
  | _ -> failwith "wrong domain field or code"

let structural_first () =
  let lookups = ref 0 in
  let context = {lookup=(fun _ -> incr lookups; Ok (Some 2));
                 capacity_checked=(fun () -> failwith "capacity check ran after invalid input")} in
  let invalid_form fields = match validate_form ~context fields with
    | Error (D.Invalid_input _) -> ()
    | _ -> failwith "form shape accepted" in
  List.iter invalid_form [
    ["topic", ""; "quantity", "1"];
    ["topic", "λ"; "quantity", "9"];
    ["topic", "λ"; "quantity", "1"; "extra", "secret"];
    ["topic", "λ"; "topic", "λ"; "quantity", "1"];
    ["topic", "\xc0\xaf"; "quantity", "1"];
    ["topic", "λλλ"; "quantity", "1"];
  ];
  let invalid_json body field reason = match validate_json ~context body with
    | Error (D.Invalid_input {Json.path=[Json.Field actual];reason=observed})
      when field = actual && reason = observed -> ()
    | _ -> failwith "wrong JSON admission error" in
  invalid_json {|{"quantity":1}|} "topic" Json.Missing;
  invalid_json {|{"topic":null,"quantity":1}|} "topic" Json.Wrong_type;
  invalid_json {|{"topic":"","quantity":1}|} "topic" Json.Invalid_value;
  invalid_json {|{"topic":"λ","quantity":9}|} "quantity" Json.Invalid_value;
  invalid_json {|{"topic":"λ","quantity":1,"extra":"secret"}|} "extra" Json.Unknown_field;
  invalid_json {|{"topic":"λ","qu\u0061ntity":1,"quantity":1}|} "quantity" Json.Duplicate_field;
  (match validate_json ~context (String.make 129 ' ') with
   | Error (D.Invalid_input {Json.reason=Byte_limit;_}) -> ()
   | _ -> failwith "JSON budget was ignored");
  assert (!lookups = 0);
  let invalid_rule field = D.on_field ~field ~code:D.Conflict (fun ~context:() input -> Ok (Some input)) in
  invalid_declaration (fun () -> invalid_rule "raw/secret");
  invalid_declaration (fun () -> D.for_form form (invalid_rule "other"));
  invalid_declaration (fun () -> D.for_json json (invalid_rule "other"))

let projected_errors () =
  let lookup = ref 0 and capacity_checks = ref 0 and writes = ref 0 in
  let context = {
    lookup=(fun topic -> incr lookup;
      if topic = "λ😀" then Ok (Some 2)
      else if topic = "x" then Error Read_unavailable else Ok None);
    capacity_checked=(fun () -> incr capacity_checks)
  } in
  let commit result = Result.map (fun reservation -> incr writes; Reservation.quantity reservation) result in
  let unknown = commit (validate_form ~context ["topic","編";"quantity","1"]) in
  ignore (issue "topic" D.Ineligible unknown);
  assert (!lookup = 1 && !capacity_checks = 0 && !writes = 0);
  let stopped = commit (validate_json ~context {|{"topic":"x","quantity":1}|}) in
  assert (stopped = Error (D.Check_failed Read_unavailable));
  assert (!lookup = 2 && !capacity_checks = 0 && !writes = 0);
  let refused = commit (validate_json ~context {|{"topic":"λ\uD83D\uDE00","quantity":3}|}) in
  let field = issue "quantity" D.Conflict refused in
  assert (!lookup = 3 && !capacity_checks = 1 && !writes = 0);
  let local_message = match field.code with
    | D.Conflict -> "La quantité n’est plus disponible."
    | D.Ineligible -> "Ce sujet est indisponible."
    | D.Invalid -> "Valeur invalide." in
  let module View = Framework_view.View in
  let visible = Option.get (View.Form.text ~name:field.field ~label:"Quantité" ~error:local_message ()) in
  (match visible with
   | View.Form.Text control -> assert (control.name = "quantity" && control.error = Some local_message)
   | View.Form.Textarea _ | View.Form.Hidden _ -> assert false);
  let wire_error = Yojson.Basic.to_string
    (`Assoc ["field",`String field.field; "code",`String (D.code_name field.code)]) in
  assert (wire_error = {|{"field":"quantity","code":"conflict"}|});
  assert (commit (validate_json ~context {|{"topic":"λ😀","quantity":2}|}) = Ok 2);
  assert (!writes = 1);
  let first = D.on_field ~field:"quantity" ~code:D.Invalid (fun ~context:() _ -> Ok None) in
  let tied = D.on_field ~field:"quantity" ~code:D.Conflict
    (fun ~context:() _ -> failwith "second rule ran after rejection on the same field") in
  ignore (issue "quantity" D.Invalid (D.for_form form (D.then_ first tied)
    ~context:() ["topic", "λ"; "quantity", "1"]))

exception Probe

let bounded_composition () =
  let calls = ref 0 in
  let leaf = D.on_field ~field:"quantity" ~code:D.Conflict
    (fun ~context:() input -> incr calls; Ok (Some input)) in
  let rec shared n =
    if n = 1 then leaf
    else let half = shared (n / 2) in D.then_ half half in
  let exact = shared 256 in
  invalid_declaration (fun () -> D.then_ exact leaf);
  invalid_declaration (fun () -> D.then_ exact exact);
  assert (!calls = 0);
  let validate = D.for_form form exact in
  assert (validate ~context:() ["topic", "λ"; "quantity", "1"] = Ok (input "λ" 1));
  assert (!calls = 256)

let nested_field_errors () =
  let schema = Json.optional "request"
    (Json.nullable (Json.refine Option.some
      (Json.object_ (Json.required "quantity" (Json.int64 ~min:1L ~max:9L))))) in
  let calls = ref 0 in
  let deny ~context:() _ = incr calls; Ok None in
  let rule path = D.on_json_path ~path ~code:D.Conflict deny in
  let validate = D.for_json schema (rule ["request"; "quantity"]) in
  (match validate ~context:() {|{"request":{"quantity":"2"}}|} with
   | Error (D.Invalid_input {path=[Json.Field "request"; Json.Field "quantity"]; reason=Json.Wrong_type}) -> ()
   | _ -> failwith "nested structural error changed");
  assert (!calls = 0);
  let failure = issue "quantity" D.Conflict
    (validate ~context:() {|{"request":{"quantity":2}}|}) in
  assert (failure.path = [Json.Field "request"; Json.Field "quantity"]);
  let projected = Yojson.Safe.to_string (`Assoc [
    "path", `List (List.map (function Json.Field field -> `String field | Json.Index index -> `Int index) failure.path);
    "code", `String (D.code_name failure.code);
  ]) in
  assert (projected = {|{"path":["request","quantity"],"code":"conflict"}|});
  let module M = Framework_core.Validation_messages in
  let key = M.of_domain failure in
  let en = Option.get (M.locale "en")
  and fr = Option.get (M.locale "fr")
  and ca = Option.get (M.locale "fr-CA") in
  let catalog = Option.get (M.catalog ~fallback:en [
    en,[key,"No capacity"];
    fr,[key,"Quantité \"indisponible\" & à vérifier"];
    ca,[key,"Quantité hors limite"];
  ]) in
  let select header = M.select catalog ~accept_language:header in
  List.iter (fun (header, expected) ->
    assert (M.selected_language (select header) = expected)) [
    None,"en"; Some "de-DE","en"; Some "fr-FR,en;q=0.8,fr;q=0.1","en"; Some "fr-FR","fr"; Some "FR-CA","fr-ca";
    Some "fr;q=0.000,en;q=0.001","en"; Some "fr;q=0.8,en;q=0.8","fr";
    Some "en;q=0.4,fr;q=0.401","fr"; Some "fr;q=1.001","en";
    Some "fr;q=0.4444","en"; Some "fr;q=broken,*;q=0.9","en";
    Some (String.make 257 'f' ^ ",fr"),"en";
    Some (String.concat "," (List.init 17 (fun _ -> "fr"))),"en";
  ];
  let selected = select (Some "fr") in
  let document = Option.get (M.json selected [key]) in
  assert (M.language document = "fr");
  assert (Yojson.Safe.from_string (M.body document) =
    Yojson.Safe.from_string {|{"errors":[{"status":"422","code":"conflict","detail":"Quantité \"indisponible\" & à vérifier","source":{"pointer":"/request/quantity"}}]}|});
  assert (M.json selected [] = None && M.json selected (List.init 17 (fun _ -> key)) = None);
  let unknown = Option.get (M.key ~path:["other"] ~code:Invalid_choice) in
  assert (M.message selected unknown = None && M.json selected [unknown] = None);
  assert (M.key ~path:["bad/path"] ~code:Invalid_choice = None && M.locale "fr\r\n" = None);
  assert (M.catalog ~fallback:en [fr,[key,"Autre"]] = None);
  assert (M.catalog ~fallback:en [en,[key,"One";key,"Two"]] = None);
  assert (M.catalog ~fallback:en [en,[key,"One"];fr,[unknown,"Autre"]] = None);
  assert (M.catalog ~fallback:en [en,[key,"Two\nlines"]] = None);
  assert (!calls = 1);
  invalid_declaration (fun () -> rule []);
  invalid_declaration (fun () -> rule ["request"; "Quantity"]);
  invalid_declaration (fun () -> rule (List.init 17 (fun _ -> "quantity")));
  invalid_declaration (fun () -> D.for_json schema (rule ["request"; "unknown"]));
  invalid_declaration (fun () -> D.for_json schema (rule ["request"; "quantity"; "unknown"]));
  invalid_declaration (fun () -> D.for_form form (rule ["request"; "quantity"]));
  let dynamic = Json.required "request"
    (Json.dictionary ~max_items:3 (Json.int64 ~min:1L ~max:9L)) in
  invalid_declaration (fun () -> D.for_json dynamic (rule ["request"; "quantity"]));
  assert (!calls = 1)

let array_rules () =
  let calls = ref [] in
  let check = D.on_field ~field:"quantity" ~code:D.Ineligible (fun ~context:() row ->
    calls := row.quantity :: !calls;
    Ok (if row.quantity = 3 then None else Some row.topic)) in
  let validate = D.for_json_array ~min_items:1 ~max_items:3 json check ~context:() in
  let item n = Printf.sprintf {|{"topic":"x","quantity":%d}|} n in
  let batch values = "[" ^ String.concat "," values ^ "]" in
  assert (validate (batch [item 2; item 1]) = Ok ["x";"x"] && List.rev !calls = [2;1]);
  calls := [];
  (match validate (batch [item 1; item 0]) with
   | Error (D.Invalid_input {Json.path=[Json.Index 1;Json.Field "quantity"];_}) -> ()
   | _ -> failwith "wrong structural batch error");
  let by_quantity a b = Int.compare a.quantity b.quantity in
  let unique = D.for_json_array ~distinct:by_quantity ~max_items:3 json check in
  (match unique ~context:() (batch [item 1;item 2;item 1]) with
   | Error (D.Invalid_input {Json.path=[Json.Index 2];reason=Json.Invalid_value}) -> ()
   | _ -> failwith "duplicate reached the domain phase");
  let unavailable = D.on_field ~field:"topic" ~code:D.Invalid (fun ~context:() _ ->
    Error Read_unavailable) in
  assert (D.for_json_array ~max_items:1 json unavailable ~context:() (batch [item 1])
    = Error (D.Check_failed Read_unavailable));
  assert (!calls = []);
  let denied = issue "quantity" D.Ineligible (validate (batch [item 2; item 3; item 1])) in
  assert (denied.path = [Json.Index 1;Json.Field "quantity"] && List.rev !calls = [2;3]);
  let module M = Framework_core.Validation_messages in
  let key = Option.get (M.key ~path:["quantity"] ~code:(M.Domain D.Ineligible)) in
  let en = Option.get (M.locale "en") in
  let catalog = Option.get (M.catalog ~fallback:en [en,[key,"Review the quantity"]]) in
  let selected = M.select catalog ~accept_language:None in
  let document = Option.get (M.json selected [M.of_domain denied]) in
  let body = Yojson.Safe.from_string (M.body document) in
  assert (body = Yojson.Safe.from_string {|{"errors":[{"status":"422","code":"ineligible","detail":"Review the quantity","source":{"pointer":"/1/quantity"}}]}|});
  invalid_declaration (fun () -> D.for_json_array ~max_items:129 json checks);
  let missing = D.on_field ~field:"absent" ~code:D.Invalid (fun ~context:() x -> Ok (Some x)) in
  invalid_declaration (fun () -> D.for_json_array ~max_items:1 json missing)

let exception_and_cancellation _env =
  let later = ref 0 and writes = ref 0 and released = ref 0 in
  let context = {lookup=(fun _ -> raise Probe); capacity_checked=(fun () -> incr later)} in
  let process context =
    validate_form ~context ["topic","λ";"quantity","1"] |> Result.map (fun _ -> incr writes) in
  (match process context with exception Probe -> () | _ -> failwith "check exception was translated");
  assert (!later = 0 && !writes = 0);
  Eio.Switch.run (fun sw ->
    let captured, capture = Eio.Promise.create () in
    let entered, enter = Eio.Promise.create () in
    let paused, _ = Eio.Promise.create () in
    let context = {context with lookup=(fun _ ->
      Fun.protect ~finally:(fun () -> incr released) (fun () ->
        Eio.Promise.resolve enter ();
        Eio.Promise.await paused))} in
    let client = Eio.Fiber.fork_promise ~sw (fun () ->
      match Eio.Cancel.sub (fun cancel -> Eio.Promise.resolve capture cancel; process context) with
      | exception Eio.Cancel.Cancelled Exit -> true
      | _ -> false) in
    let cancel = Eio.Promise.await captured in
    Eio.Promise.await entered;
    Eio.Cancel.cancel cancel Exit;
    assert (Eio.Promise.await_exn client);
    assert (!released = 1 && !later = 0 && !writes = 0));
  let context = {context with lookup=(fun _ -> Eio.Fiber.yield (); Ok (Some 1))} in
  assert (process context = Ok ());
  assert (!later = 1 && !writes = 1)

let cancelled_batch () =
  let visited = ref [] in
  let suspended, signal = Eio.Promise.create () in
  let wait, _ = Eio.Promise.create () in
  let check = D.on_field ~field:"quantity" ~code:D.Invalid (fun ~context:() n ->
    visited := n :: !visited;
    if n = 2L then (Eio.Promise.resolve signal (); Eio.Promise.await wait);
    Ok (Some n)) in
  let fields = Json.required "quantity" (Json.int64 ~min:1L ~max:3L) in
  let validate = D.for_json_array ~max_items:3 fields check in
  let body = {|[{"quantity":1},{"quantity":2},{"quantity":3}]|} in
  Eio.Switch.run (fun sw ->
    let handle, offer = Eio.Promise.create () in
    let result = Eio.Fiber.fork_promise ~sw (fun () ->
      Eio.Cancel.sub (fun cancel ->
        Eio.Promise.resolve offer cancel;
        validate ~context:() body)) in
    Eio.Promise.await suspended;
    Eio.Cancel.cancel (Eio.Promise.await handle) Exit;
    match Eio.Promise.await result with
    | Error (Eio.Cancel.Cancelled Exit) -> assert (List.rev !visited = [1L;2L])
    | _ -> failwith "batch cancellation did not propagate")

let () =
  structural_first ();
  array_rules ();
  projected_errors ();
  bounded_composition ();
  nested_field_errors ();
  Eio_main.run (fun env -> exception_and_cancellation env; cancelled_batch ());
  print_endline "Verified structural-first domain rules, localized fields, JSON codes, exceptions and Eio cancellation."
