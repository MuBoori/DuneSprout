module J = Framework_core.Json_api
let ok = Result.get_ok
let legacy_one : ?max_bytes:int -> ?fields:int J.fieldset -> ?include_:int J.includes -> int J.resource -> int -> (J.document,J.error) result = J.one
let legacy_collection : ?max_bytes:int -> ?fields:int J.fieldset -> ?include_:int J.includes -> ?links:J.links -> int J.resource -> int list -> (J.document,J.error) result = J.collection
let legacy_query_one : ?max_bytes:int -> int J.query -> int -> (J.document,J.error) result = J.query_one
let legacy_query_collection : ?max_bytes:int -> ?links:J.links -> int J.query -> int list -> (J.document,J.error) result = J.query_collection
let calls = ref []
let resource = ok (J.resource ~type_:"items" ~id:(fun n -> calls := n :: !calls; string_of_int n)
 [J.attribute "name" (fun n -> J.String ("item " ^ string_of_int n));
  J.attribute "active" (fun _ -> J.Bool true); J.attribute "value" (fun n -> J.Int (Int64.of_int n))])
let rows = List.init 16 ((+) 1)
let queries = List.map (fun raw -> ok (J.query resource raw)) [None; Some "fields%5Bitems%5D=name"]
let observed f = calls := []; let result = f () in
 (Result.map J.body result, List.rev !calls)
let allocation f =
 for _ = 1 to 100 do ignore (Sys.opaque_identity (f ())) done;
 Gc.full_major (); let before = Gc.allocated_bytes () in
 for _ = 1 to 1000 do ignore (Sys.opaque_identity (f ())) done;
 (Gc.allocated_bytes () -. before) /. 1000.
let () =
 List.iter (fun size_hint ->
  List.iter (fun max_bytes ->
   let check a b = assert (observed a = observed b) in
   check (fun () -> legacy_one ~max_bytes resource 1)
     (fun () -> J.one_with_size_hint ~size_hint ~max_bytes resource 1);
   check (fun () -> legacy_collection ~max_bytes resource rows)
     (fun () -> J.collection_with_size_hint ~size_hint ~max_bytes resource rows);
   List.iter (fun query ->
   check (fun () -> legacy_query_one ~max_bytes query 1)
     (fun () -> J.query_one_with_size_hint ~size_hint ~max_bytes query 1);
   check (fun () -> legacy_query_collection ~max_bytes query rows)
     (fun () -> J.query_collection_with_size_hint ~size_hint ~max_bytes query rows)) queries)
   [1;10;88;89;1024;1326;1327;2048;262144])
 [min_int;-1;0;1;1024;2048;8192;max_int];
 List.iter (fun max_bytes ->
  let check f = match f () with _ -> assert false | exception Invalid_argument _ -> () in
  check (fun () -> J.collection_with_size_hint ~size_hint:max_int ~max_bytes resource rows)) [min_int;0;262145;max_int];
 let render n = J.collection_with_size_hint ~size_hint:n resource rows in
 let original = J.body (ok (render 2048)) in
 let saved = String.sub original 0 (String.length original) in
 let second = J.body (ok (J.collection_with_size_hint ~size_hint:2048 resource (List.rev rows))) in
 assert (second <> saved); assert (original = saved);
 let base = allocation (fun () -> legacy_collection resource rows) in
 let default = allocation (fun () -> render 1024) in
 let hinted = allocation (fun () -> render 2048) in
 assert (abs_float (base -. default) < 1.);
 assert (base -. hinted >= 1000.);
 assert (abs_float (allocation (fun () -> render max_int) -. allocation (fun () -> render 8192)) < 1.);
 Printf.printf "size hint parity and allocation: default=%.0f explicit-default=%.0f hinted=%.0f B/render\n" base default hinted
