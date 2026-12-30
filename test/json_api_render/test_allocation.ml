module J = Framework_core.Json_api
let ok = Result.get_ok
type row = {id:string; name:string; value:int64}
let resource = ok (J.resource ~type_:"items" ~id:(fun r -> r.id) [
 J.attribute "name" (fun r -> J.String r.name);
 J.attribute "active" (fun _ -> J.Bool true);
 J.attribute "value" (fun r -> J.Int r.value)])
let rows = List.init 16 (fun i -> let n=i+1 in {id=string_of_int n;name="item " ^ string_of_int n;value=Int64.of_int n})
let render () = J.body (ok (J.collection resource rows))
let () =
 let expected = render () in
 assert (String.length expected = 1327 && Digest.to_hex (Digest.string expected) = "e7b73a4e6beb995ab944e5dfdb62c167");
 for _=1 to 100 do ignore (Sys.opaque_identity (render ())) done;
 Gc.full_major (); let before=Gc.allocated_bytes () in
 for _=1 to 1000 do ignore (Sys.opaque_identity (render ())) done;
 let bytes=(Gc.allocated_bytes () -. before) /. 1000. in
 Printf.printf "relationship-free16-row allocation %.1f B/render\n%!" bytes;
 (* Fixed fixture ceiling guards the measured reduction; no timing assertion. *)
 let maximum = match Sys.backend_type with Native -> 13500. | Bytecode -> 19000. | Other _ -> infinity in
 if Sys.word_size = 64 then assert (bytes <= maximum);
 assert (render () = expected)
